import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/data/transport/nostr_event.dart';
import 'package:x_group_app/data/transport/nostr_transport.dart';
import 'package:x_group_app/data/transport/transports_config.dart';

Future<void> waitUntil(bool Function() condition, {int seconds = 10}) async {
  final deadline = DateTime.now().add(Duration(seconds: seconds));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not met in ${seconds}s');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  group('transports.json merge (PWA rules)', () {
    final now = DateTime.now().millisecondsSinceEpoch;
    Map<String, dynamic> body({
      int? checkedAt,
      List<dynamic>? relays,
      List<dynamic>? brokers,
    }) => {
      'version': 1,
      'checkedAt': checkedAt ?? now,
      'relays':
          relays ??
          [
            {'url': 'wss://relay.damus.io', 'status': 'down'},
            {'url': 'wss://new-relay.example', 'status': 'healthy'},
            {'url': 'wss://junk.example', 'status': 'weird'},
            {'url': 'http://not-wss.example', 'status': 'healthy'},
          ],
      'brokers':
          brokers ??
          [
            {'url': 'wss://broker.hivemq.com:8884/mqtt', 'status': 'down'},
          ],
    };

    test('down removed, healthy appended, junk ignored', () {
      final merged = TransportsConfig.merge(body(), nowMs: now)!;
      expect(merged.relays, isNot(contains('wss://relay.damus.io')));
      expect(merged.relays, contains('wss://new-relay.example'));
      expect(merged.relays, isNot(contains('wss://junk.example')));
      expect(merged.relays.length, 7);
      expect(
        merged.brokers,
        isNot(contains('wss://broker.hivemq.com:8884/mqtt')),
      );
      expect(merged.brokers, contains('wss://broker.emqx.io:8084/mqtt'));
    });

    test('stale, future, wrong version, empty result rejected', () {
      expect(
        TransportsConfig.merge(
          body(checkedAt: now - 25 * 3600 * 1000),
          nowMs: now,
        ),
        isNull,
      );
      expect(
        TransportsConfig.merge(body(checkedAt: now + 3600 * 1000), nowMs: now),
        isNull,
      );
      expect(
        TransportsConfig.merge({...body(), 'version': 2}, nowMs: now),
        isNull,
      );
      final allDown = body(
        relays: [
          for (final r in TransportsConfig.defaultRelays)
            {'url': r, 'status': 'down'},
        ],
      );
      expect(TransportsConfig.merge(allDown, nowMs: now), isNull);
      expect(TransportsConfig.merge('junk', nowMs: now), isNull);
    });
  });

  group('relay scoring', () {
    test('healthy > unknown > degraded > down, faster first', () {
      final healthy = RelayScore()..notePublishOk(400);
      final slow = RelayScore()
        ..notePublishOk(3000)
        ..notePublishOk(3200);
      final down = RelayScore()
        ..notePublishOk(100)
        ..connected = false;
      final scores = {
        'wss://healthy': healthy,
        'wss://slow': slow,
        'wss://down': down,
      };
      expect(slow.state, RelayState.degraded);
      expect(
        relayOrder([
          'wss://down',
          'wss://slow',
          'wss://unknown',
          'wss://healthy',
        ], scores),
        ['wss://healthy', 'wss://unknown', 'wss://slow', 'wss://down'],
      );
    });

    test('flaky after repeated fast drops; retry backoff paces', () {
      final score = RelayScore();
      for (var i = 0; i < 3; i++) {
        score.noteSubFailed(fast: true);
      }
      expect(score.state, RelayState.degraded);
      expect(relayRetryDelayMs(score, 0), 5000);
      expect(relayRetryDelayMs(score, 2), 20000);
      expect(relayRetryDelayMs(score, 9), 60000);
      expect(relayRetryDelayMs(RelayScore()..notePublishOk(100), 3), 5000);
    });
  });

  group('filters', () {
    test('dedicated DM filters + shared channel filters', () {
      final dm = 'dm-${'a' * 24}-${'b' * 24}';
      final filters = nostrFilters(['gc-abcdefghij', dm, 'saved', 'junk']);
      final dmMsg = filters.where(
        (f) =>
            (f['#g'] as List).length == 1 &&
            (f['#c'] as List).first == 'messages',
      );
      expect(dmMsg.length, 1);
      final shared = filters.where((f) => (f['#g'] as List).length == 2);
      expect(shared.length, greaterThanOrEqualTo(13));
      expect(
        filters.every((f) => !(f['#g'] as List).contains('saved')),
        isTrue,
      );
    });
  });

  group('relay leg against a local fake relay', () {
    late HttpServer server;
    late List<WebSocket> sockets;
    late List<dynamic> frames;
    final secret = List<int>.filled(32, 7);

    setUp(() async {
      sockets = [];
      frames = [];
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        socket.listen((data) {
          final frame = jsonDecode(data as String);
          frames.add(frame);
          if (frame is List && frame[0] == 'EVENT') {
            final event = frame[1] as Map;
            socket.add(jsonEncode(['OK', event['id'], true, '']));
            // Echo it back as a subscription delivery, twice
            // (dedupe must collapse the second copy).
            socket.add(jsonEncode(['EVENT', 'xg', event]));
            socket.add(jsonEncode(['EVENT', 'xg', event]));
          }
          if (frame is List && frame[0] == 'REQ') {
            socket.add(jsonEncode(['EOSE', 'xg']));
          }
        });
      });
    });

    tearDown(() async {
      for (final s in sockets) {
        await s.close();
      }
      await server.close(force: true);
    });

    test('connect, REQ, publish OK, inbound deduped + verified', () async {
      final transport = NostrRelayTransport(
        secret: () => secret,
        relays: ['ws://127.0.0.1:${server.port}'],
        fetchTransports: false,
      );
      addTearDown(transport.dispose);
      final inbound = <(String, String, Map<String, dynamic>, String)>[];
      final sub = transport.inbound.listen(inbound.add);
      addTearDown(sub.cancel);

      await transport.connect(['gc-abcdefghij']);
      await waitUntil(() => transport.connectedRelays == 1);
      await waitUntil(() => frames.where((f) => f[0] == 'REQ').isNotEmpty);
      expect(frames.where((f) => f[0] == 'REQ').length, 1);

      final ok = await transport.publishChannel('gc-abcdefghij', 'reactions', {
        'id': 'r1',
        'targetId': 'm1',
        'emoji': '👍',
      });
      expect(ok, isTrue);
      final eventFrame = frames.firstWhere((f) => f[0] == 'EVENT');
      final event = NostrEvent.tryParse(eventFrame[1])!;
      // PWA wire channel name, signed by our key.
      expect(event.tag('c'), 'reaction');
      expect(event.tag('g'), 'gc-abcdefghij');
      expect(await event.verify(), isTrue);

      await waitUntil(() => inbound.isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(inbound.length, 1); // duplicate echo collapsed
      expect(inbound.single.$2, 'reactions'); // mapped back
      expect(inbound.single.$3['emoji'], '👍');
    });

    test('forged + foreign-room events dropped', () async {
      final transport = NostrRelayTransport(
        secret: () => secret,
        relays: ['ws://127.0.0.1:${server.port}'],
        fetchTransports: false,
      );
      addTearDown(transport.dispose);
      final inbound = <dynamic>[];
      final sub = transport.inbound.listen(inbound.add);
      addTearDown(sub.cancel);
      await transport.connect(['gc-abcdefghij']);
      await waitUntil(() => transport.connectedRelays == 1);

      final forged = await NostrEvent.sign(
        secret: List<int>.filled(32, 9),
        kind: 1,
        tags: [
          ['g', 'gc-abcdefghij'],
          ['c', 'messages'],
        ],
        content: jsonEncode({'id': 'x', 'body': 'hi'}),
      );
      final tampered = forged.toJson()
        ..['content'] = '{"id":"x","body":"evil"}';
      final foreign = await NostrEvent.sign(
        secret: List<int>.filled(32, 9),
        kind: 1,
        tags: [
          ['g', 'gc-zzzzzzzzzz'],
          ['c', 'messages'],
        ],
        content: jsonEncode({'id': 'y', 'body': 'hi'}),
      );
      for (final socket in sockets) {
        socket.add(jsonEncode(['EVENT', 'xg', tampered]));
        socket.add(jsonEncode(['EVENT', 'xg', foreign.toJson()]));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(inbound, isEmpty);
    });

    test('oversize object never published to relays', () async {
      final transport = NostrRelayTransport(
        secret: () => secret,
        relays: ['ws://127.0.0.1:${server.port}'],
        fetchTransports: false,
      );
      addTearDown(transport.dispose);
      await transport.connect(['gc-abcdefghij']);
      await waitUntil(() => transport.connectedRelays == 1);
      final ok = await transport.publishChannel('gc-abcdefghij', 'messages', {
        'id': 'big',
        'body': 'x' * 100001,
      });
      expect(ok, isFalse);
      expect(frames.where((f) => f[0] == 'EVENT'), isEmpty);
    });
  });
}
