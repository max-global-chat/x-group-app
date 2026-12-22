import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/data/transport/mqtt_transport.dart';

void main() {
  group('mqttChannels', () {
    test('has no duplicate channel (status was listed twice)', () {
      expect(mqttChannels.toSet().length, mqttChannels.length);
      expect(mqttChannels.where((c) => c == 'status'), hasLength(1));
    });

    test('keeps every channel the PWA/sync legs publish on', () {
      for (final channel in const [
        'messages',
        'meta',
        'joinreq',
        'deletes',
        'presence',
        'typing',
        'profile',
        'reactions',
        'edits',
        'pins',
        'votes',
        'checklists',
        'receipts',
        'rsvps',
        'status',
        'keybundle',
        'keydist',
        'keyreq',
        'hello',
        'privacy',
        'reports',
      ]) {
        expect(mqttChannels, contains(channel), reason: channel);
      }
    });
  });

  group('subscribe dedupe (source contract, no broker)', () {
    // The dedupe lives behind a live MqttServerClient, so pin the
    // mechanism in source the way the PHP contract tests do:
    // a per-connection subscribed-topic set, cleared on a fresh
    // connect, consulted by both subscribe paths.
    final src = File(
      'lib/data/transport/mqtt_transport.dart',
    ).readAsStringSync();

    test('tracks subscribed topics per connection', () {
      expect(src, contains('final Set<String> _subscribedTopics'));
      expect(src, contains('_subscribedTopics.clear()'));
    });

    test('subscribeRooms dedupes input rooms and topics', () {
      expect(src, contains('for (final room in rooms.toSet())'));
      expect(src, contains("if (!_subscribedTopics.add(topic)) continue;"));
    });

    test('subscribeInbox dedupes and unsubscribes a replaced inbox', () {
      expect(src, contains('if (!_subscribedTopics.add(topic)) return;'));
      expect(src, contains('client.unsubscribe(previous)'));
    });

    test('a failed subscribe un-claims the topic for retry', () {
      expect(
        '_subscribedTopics.remove(topic)'.allMatches(src).length,
        greaterThanOrEqualTo(2),
      );
    });
  });
}
