import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'nostr_event.dart';
import 'secp256k1.dart';
import 'transports_config.dart';

/// Native Nostr relay leg — the third transport beside server
/// publish/pull and MQTT, wire-compatible with the PWA:
///
/// - One WebSocket + one REQ subscription PER RELAY (relays do not
///   sync with each other; a shared subscription silently misses
///   events that exist on only one relay — PWA lesson, 29 Nov).
/// - Signed kind-1 events, tags [['g',room],['c',chan],…];
///   channel names on the wire are the PWA's (reaction/edit/
///   delete/vote/pin), mapped to/from native MQTT names here.
/// - Publish fans out to every relay in score order, resolves on
///   the FIRST relay OK, retries relays that missed it (cap 50,
///   3 attempts, score-paced backoff — same signed event, relays
///   dedupe by id).
/// - Inbound events are signature-verified once per event id
///   (LRU), room-tag checked against subscribed rooms, and
///   deduped across relays before reaching SyncEngine.
/// - Relay list comes from transports.json merged over the
///   hardcoded fallback (TransportsConfig); a 30s health check
///   re-subscribes only relays known closed, with jittered
///   backoff so clients never retry in lockstep.
abstract interface class NostrTransport {
  /// (room, nativeChannel, object, authorPubkey)
  Stream<(String, String, Map<String, dynamic>, String)> get inbound;
  int get connectedRelays;
  int get totalRelays;
  Future<void> connect(List<String> rooms);
  Future<void> subscribeRooms(List<String> rooms);

  /// Publish an already-signed event (message leg reuses the exact
  /// event the server leg stores — one identity everywhere).
  Future<bool> publishEvent(NostrEvent event);

  /// Sign + publish one channel object. False when too big for
  /// relays (>100KB, PWA NOSTR_MAX) or no relay ACKed.
  Future<bool> publishChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  );
  Future<void> dispose();
}

/// Native (MQTT) channel -> PWA Nostr channel and back.
const nostrChannelFor = {
  'messages': 'messages',
  'meta': 'meta',
  'joinreq': 'joinreq',
  'deletes': 'delete',
  'presence': 'presence',
  'profile': 'profile',
  'reactions': 'reaction',
  'edits': 'edit',
  'votes': 'vote',
  'checklists': 'checklist',
  'rsvps': 'rsvp',
  'pins': 'pin',
  'receipts': 'receipt',
  'status': 'status',
  'keybundle': 'keybundle',
  'keydist': 'keydist',
  'keyreq': 'keyreq',
  'dmhello': 'dmhello',
  'privacy': 'privacy',
  'reports': 'reports',
};
final nativeChannelFor = {
  for (final e in nostrChannelFor.entries) e.value: e.key,
};

/// REQ filters for [rooms]: shared per-channel filters plus
/// dedicated messages/keydist filters for the first 10 DMs (a DM
/// has no other discovery channel; shared limits must not crowd
/// it out — PWA nostrFilters). Limits mirror the PWA.
List<Map<String, dynamic>> nostrFilters(List<String> rooms, {String? myPub24}) {
  final valid = rooms.where(Rooms.isValid).toList();
  final filters = <Map<String, dynamic>>[];
  // DM inbox: first-contact hello discovery (PWA dmhello filter).
  if (myPub24 != null && myPub24.length == 24) {
    filters.add({
      'kinds': [1],
      '#g': ['dm-inbox-$myPub24'],
      '#c': ['dmhello'],
      'limit': 20,
    });
  }
  if (valid.isEmpty) return filters;
  final dms = valid.where(Rooms.isDm).take(10).toList();
  for (final dm in dms) {
    // Dedicated per-DM filters incl. keybundle/keyreq: shared
    // limits crowded out DM key material behind group bundles.
    for (final chan in ['messages', 'keydist', 'keybundle', 'keyreq']) {
      filters.add({
        'kinds': [1],
        '#g': [dm],
        '#c': [chan],
        'limit': 100,
      });
    }
  }
  const limits = {
    'messages': 200,
    'meta': 5,
    'keybundle': 20,
    'keydist': 100,
    'keyreq': 20,
    'joinreq': 50,
    'presence': 20,
    'profile': 100,
    'reaction': 100,
    'edit': 100,
    'delete': 100,
    'vote': 100,
    'rsvp': 100,
    'pin': 100,
    'receipt': 100,
    'status': 50,
  };
  limits.forEach((chan, limit) {
    filters.add({
      'kinds': [1],
      '#g': valid,
      '#c': [chan],
      'limit': limit,
    });
  });
  return filters;
}

class _Relay {
  _Relay(this.url);
  final String url;
  WebSocket? socket;
  StreamSubscription<dynamic>? sub;
  int subAtMs = 0;
  int reconnectStep = 0;
  Timer? reconnectTimer;
  final Map<String, Completer<bool>> pendingOk = {};
}

class NostrRelayTransport implements NostrTransport {
  NostrRelayTransport({
    required this.secret,
    List<String>? relays,
    this.onRelaysChanged,
    this.fetchTransports = true,
  }) : _relayUrls = relays ?? TransportsConfig.defaultRelays;

  /// transports.json refresh on connect (off in tests: no real
  /// network, no surprise extra relays).
  final bool fetchTransports;

  /// Device Nostr secret (keystore-held by IdentityService).
  final List<int> Function() secret;
  final void Function()? onRelaysChanged;

  static const maxEventBytes = 100000;
  static const _msgTtlMs = 30 * 24 * 60 * 60 * 1000;
  static const _healthMs = 30000;
  static const _retryCap = 50;
  static const _retryMax = 3;

  List<String> _relayUrls;
  final Map<String, _Relay> _relays = {};
  final Map<String, RelayScore> scores = {};
  final Set<String> _rooms = {};
  final _inbound =
      StreamController<
        (String, String, Map<String, dynamic>, String)
      >.broadcast();
  final Set<String> _seenEventIds = {};
  final List<({NostrEvent event, String url, int attempts, Timer? timer})>
  _retries = [];
  Timer? _healthTimer;
  bool _started = false;
  bool _disposed = false;
  final _random = Random();

  String get _myPub24 {
    try {
      return Secp256k1.publicKeyHex(secret()).substring(0, 24);
    } catch (_) {
      return '';
    }
  }

  @override
  Stream<(String, String, Map<String, dynamic>, String)> get inbound =>
      _inbound.stream;

  @override
  int get connectedRelays =>
      _relays.values.where((r) => r.socket != null).length;

  @override
  int get totalRelays => _relayUrls.length;

  RelayScore _score(String url) => scores.putIfAbsent(url, RelayScore.new);

  @override
  Future<void> connect(List<String> rooms) async {
    _rooms.addAll(rooms.where(Rooms.isValid));
    if (_started) {
      await subscribeRooms(rooms);
      return;
    }
    _started = true;
    // transports.json refresh in background: merged list replaces
    // the fallback, new relays connect, removed ones are left
    // alone while connected (local reality wins — PWA rule).
    if (fetchTransports) {
      unawaited(
        TransportsConfig.fetch().then((merged) {
          if (merged == null || _disposed) return;
          _relayUrls = merged.relays;
          for (final url in _relayUrls) {
            if (!_relays.containsKey(url)) unawaited(_connectRelay(url));
          }
          onRelaysChanged?.call();
        }),
      );
    }
    for (final url in _relayUrls) {
      unawaited(_connectRelay(url));
    }
    _healthTimer = Timer.periodic(
      const Duration(milliseconds: _healthMs),
      (_) => _healthCheck(),
    );
  }

  String _reqInbox24 = '';

  @override
  Future<void> subscribeRooms(List<String> rooms) async {
    final before = _rooms.length;
    _rooms.addAll(rooms.where(Rooms.isValid));
    // Identity replaced after connect (Google restore): the
    // DM-inbox filter in the live REQ still names the old
    // pubkey, so first-contact hellos for the current identity
    // never arrive. A changed inbox forces a fresh REQ even
    // when the room set is unchanged.
    final inboxChanged = _myPub24 != _reqInbox24;
    if (_rooms.length == before && before != 0 && !inboxChanged) return;
    for (final relay in _relays.values) {
      if (relay.socket != null) _sendReq(relay);
    }
  }

  Future<void> _connectRelay(String url) async {
    if (_disposed) return;
    final relay = _relays.putIfAbsent(url, () => _Relay(url));
    if (relay.socket != null) return;
    try {
      final socket = await WebSocket.connect(
        url,
      ).timeout(const Duration(seconds: 10));
      if (_disposed) {
        await socket.close();
        return;
      }
      relay.socket = socket;
      relay.reconnectStep = 0;
      _score(url).noteLive();
      relay.sub = socket.listen(
        (data) => _onFrame(relay, data),
        onDone: () => _onClosed(relay),
        onError: (_) => _onClosed(relay),
        cancelOnError: true,
      );
      _sendReq(relay);
      onRelaysChanged?.call();
    } catch (_) {
      _score(url).noteSubFailed(fast: true);
      _scheduleReconnect(relay);
    }
  }

  void _sendReq(_Relay relay) {
    final socket = relay.socket;
    if (socket == null) return;
    relay.subAtMs = DateTime.now().millisecondsSinceEpoch;
    _reqInbox24 = _myPub24;
    try {
      socket.add(
        jsonEncode([
          'REQ',
          'xg',
          ...nostrFilters(_rooms.toList(), myPub24: _myPub24),
        ]),
      );
    } catch (_) {
      _onClosed(relay);
    }
  }

  void _onClosed(_Relay relay) {
    final wasConnected = relay.socket != null;
    relay.socket = null;
    unawaited(relay.sub?.cancel());
    relay.sub = null;
    for (final c in relay.pendingOk.values) {
      if (!c.isCompleted) c.complete(false);
    }
    relay.pendingOk.clear();
    if (_disposed || !wasConnected) return;
    final fast = DateTime.now().millisecondsSinceEpoch - relay.subAtMs < 5000;
    _score(relay.url).noteSubFailed(fast: fast);
    onRelaysChanged?.call();
    _scheduleReconnect(relay);
  }

  void _scheduleReconnect(_Relay relay) {
    if (_disposed || relay.reconnectTimer != null) return;
    // 5s doubling to 60s + jitter (PWA scheduleNostrRetry).
    final step = relay.reconnectStep.clamp(0, 4);
    final delay = min(60000, 5000 << step) + _random.nextInt(2000);
    relay.reconnectStep++;
    relay.reconnectTimer = Timer(Duration(milliseconds: delay), () {
      relay.reconnectTimer = null;
      unawaited(_connectRelay(relay.url));
    });
  }

  void _healthCheck() {
    if (_disposed) return;
    for (final url in _relayUrls) {
      final relay = _relays[url];
      if (relay == null) {
        unawaited(_connectRelay(url));
      } else if (relay.socket == null && relay.reconnectTimer == null) {
        unawaited(_connectRelay(url));
      }
    }
  }

  void _onFrame(_Relay relay, dynamic data) {
    if (data is! String || data.length > 512 * 1024) return;
    Object? frame;
    try {
      frame = jsonDecode(data);
    } catch (_) {
      return;
    }
    if (frame is! List || frame.isEmpty) return;
    switch (frame[0]) {
      case 'EVENT':
        if (frame.length >= 3) unawaited(_onEvent(relay, frame[2]));
      case 'EOSE':
        final score = _score(relay.url);
        score.lastEoseAt = DateTime.now().millisecondsSinceEpoch;
        if (relay.subAtMs > 0) {
          score.lastEoseMs = score.lastEoseAt! - relay.subAtMs;
        }
        score.noteLive();
      case 'OK':
        if (frame.length >= 3 && frame[1] is String) {
          final completer = relay.pendingOk.remove(frame[1]);
          if (completer != null && !completer.isCompleted) {
            completer.complete(frame[2] == true);
          }
        }
      case 'CLOSED':
        _onClosed(relay);
    }
  }

  Future<void> _onEvent(_Relay relay, Object? raw) async {
    final event = NostrEvent.tryParse(raw);
    if (event == null || event.kind != 1) return;
    final room = event.tag('g');
    final chan = event.tag('c');
    if (room == null || chan == null) return;
    final nativeChan = nativeChannelFor[chan];
    if (nativeChan == null) return;
    final isInbox = chan == 'dmhello' && room == 'dm-inbox-$_myPub24';
    if (!isInbox && !_rooms.contains(room)) {
      // Unknown room: drop WITHOUT marking seen, so relay replay
      // after we join/subscribe can still deliver it.
      return;
    }
    // Presence history must not inflate the online count — and
    // relay replay of stored presence on subscribe must not pay
    // a signature verification per stale heartbeat either.
    if (chan == 'presence' &&
        DateTime.now().millisecondsSinceEpoch - event.createdAt * 1000 >
            150000) {
      return;
    }
    // Dedupe across relays before paying signature verification.
    if (!_seenEventIds.add(event.id)) return;
    if (_seenEventIds.length > 4000) {
      // Evict the oldest quarter (insertion order), not all:
      // clear-all re-verified every still-live duplicate.
      _seenEventIds.removeAll(_seenEventIds.take(1000).toList());
    }
    if (!await event.verify()) return; // forged author: drop all
    Object? content;
    try {
      content = jsonDecode(event.content);
    } catch (_) {
      return;
    }
    if (content is! Map<String, dynamic>) return;
    // Signer binding for envelopes/keydist (PWA handleNostrEvent).
    if ((chan == 'keydist' || (content['v'] == 2 && content['enc'] == 1)) &&
        content['from'] != event.pubkey) {
      return;
    }
    _score(relay.url).lastEventAt = DateTime.now().millisecondsSinceEpoch;
    _score(relay.url).noteLive();
    if (!_inbound.isClosed) {
      // keybundle/keyreq/joinreq ingest expects the WHOLE signed
      // event (same shape MQTT carries); other channels carry the
      // bare content object.
      final payload = const {'keybundle', 'keyreq', 'joinreq'}.contains(chan)
          ? event.toJson()
          : content;
      _inbound.add((room, nativeChan, payload, event.pubkey));
    }
  }

  @override
  Future<bool> publishChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) async {
    final chan = nostrChannelFor[channel];
    if (chan == null || !Rooms.isValid(room)) return false;
    // Signed-event channels: the object IS the event (MQTT shape);
    // publish it as-is instead of wrapping it in another event.
    if (const {'keybundle', 'keyreq', 'joinreq'}.contains(chan)) {
      final signed = NostrEvent.tryParse(object);
      if (signed != null &&
          signed.tag('g') == room &&
          signed.tag('c') == chan) {
        return publishEvent(signed);
      }
    }
    final content = jsonEncode(object);
    if (content.length > maxEventBytes) return false;
    final tags = <List<String>>[
      ['g', room],
      ['c', chan],
    ];
    if (chan == 'messages') {
      // Signed push flag + NIP-40 expiry, exactly as the PWA:
      // relay copies expire after one retention window even
      // though the on-device copy is kept indefinitely.
      final push = object['push'];
      if (push == 0 || push == 1) tags.add(['push', '$push']);
      if (object['type'] != 'notice') {
        final ts = object['ts'];
        final expiresAt = object['expiresAt'];
        int? expMs;
        if (expiresAt is num) expMs = expiresAt.toInt();
        if (ts is num) {
          final ttlExp = ts.toInt() + _msgTtlMs;
          expMs = expMs == null ? ttlExp : min(expMs, ttlExp);
        }
        if (expMs != null) tags.add(['expiration', '${expMs ~/ 1000}']);
      }
    }
    final event = await NostrEvent.sign(
      secret: secret(),
      kind: 1,
      tags: tags,
      content: content,
    );
    return publishEvent(event);
  }

  @override
  Future<bool> publishEvent(NostrEvent event) async {
    if (event.content.length > maxEventBytes) return false;
    final urls = relayOrder(_relayUrls, scores);
    if (urls.isEmpty) return false;
    final t0 = DateTime.now().millisecondsSinceEpoch;
    final completer = Completer<bool>();
    var remaining = urls.length;
    for (final url in urls) {
      unawaited(
        _publishTo(url, event).then((ok) {
          if (ok) {
            _score(
              url,
            ).notePublishOk(DateTime.now().millisecondsSinceEpoch - t0);
            if (!completer.isCompleted) completer.complete(true);
          } else {
            _score(url).notePublishFail();
            _queueRetry(event, url);
          }
          if (--remaining == 0 && !completer.isCompleted) {
            completer.complete(false);
          }
        }),
      );
    }
    return completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () => false,
    );
  }

  Future<bool> _publishTo(String url, NostrEvent event) async {
    final relay = _relays[url];
    final socket = relay?.socket;
    if (relay == null || socket == null) return false;
    final completer = Completer<bool>();
    relay.pendingOk[event.id] = completer;
    try {
      socket.add(jsonEncode(['EVENT', event.toJson()]));
    } catch (_) {
      relay.pendingOk.remove(event.id);
      return false;
    }
    return completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        relay.pendingOk.remove(event.id);
        return false;
      },
    );
  }

  void _queueRetry(NostrEvent event, String url) {
    if (_disposed) return;
    if (_retries.any((r) => r.event.id == event.id && r.url == url)) return;
    if (_retries.length >= _retryCap) {
      _retries.removeAt(0).timer?.cancel();
    }
    final record = (event: event, url: url, attempts: 0, timer: null as Timer?);
    _retries.add(record);
    _scheduleRetry(record);
  }

  void _scheduleRetry(
    ({NostrEvent event, String url, int attempts, Timer? timer}) record,
  ) {
    final delay = relayRetryDelayMs(_score(record.url), record.attempts);
    final timer = Timer(Duration(milliseconds: delay), () async {
      _retries.remove(record);
      if (_disposed) return;
      final ok = await _publishTo(record.url, record.event);
      if (ok) {
        _score(record.url).notePublishOk(delay);
      } else if (record.attempts + 1 < _retryMax) {
        final next = (
          event: record.event,
          url: record.url,
          attempts: record.attempts + 1,
          timer: null as Timer?,
        );
        _retries.add(next);
        _scheduleRetry(next);
      }
    });
    final idx = _retries.indexOf(record);
    if (idx >= 0) {
      _retries[idx] = (
        event: record.event,
        url: record.url,
        attempts: record.attempts,
        timer: timer,
      );
    }
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _healthTimer?.cancel();
    for (final r in _retries) {
      r.timer?.cancel();
    }
    _retries.clear();
    for (final relay in _relays.values) {
      relay.reconnectTimer?.cancel();
      await relay.sub?.cancel();
      try {
        await relay.socket?.close();
      } catch (_) {}
    }
    await _inbound.close();
  }
}
