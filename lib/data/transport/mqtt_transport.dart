import 'dart:async';
import 'dart:convert';

import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

/// Live MQTT leg: same public wss brokers and `<room>/<channel>`
/// topics as the PWA — messages, meta (retained QoS 0), joinreq,
/// deletes, presence, plus E2EE keybundle/keydist/keyreq.
/// QoS 1 publish; confirmation via PUBACK. Server publish/pull is
/// the durable leg for messages; Nostr relays are the third leg
/// (nostr_transport.dart). Bundle republish + keyreq heal missed
/// exchanges online.
abstract interface class MqttTransport {
  /// (room, channel, object).
  Stream<(String room, String channel, Map<String, dynamic> object)>
  get inbound;
  bool get connected;
  Future<void> connect(List<String> rooms);
  Future<void> subscribeRooms(List<String> rooms);
  Future<bool> publish(
    String room,
    Map<String, dynamic> object, {
    String channel = 'messages',
    bool retain = false,
  });
  Future<bool> publishChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  );

  /// DM-inbox hello (PWA first-contact discovery): subscribe to
  /// `dm-inbox/<myPub24>/hello`, publish to a peer's inbox topic.
  Future<void> subscribeInbox(String myPub24);
  Future<bool> publishTopic(String topic, Map<String, dynamic> object);

  /// Fired after (re)connect + resubscribe: bundle republish hook.
  set onConnected(void Function()? callback);
  Future<void> dispose();
}

const mqttChannels = [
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
  // Privacy (worker6): all E2EE side events. ('status' above is
  // the Status/Stories channel — listed once; a duplicate here
  // double-subscribed every room's status topic.)
  'privacy',
  'reports',
];

class MqttClientTransport implements MqttTransport {
  MqttClientTransport({required this.clientId});

  final String clientId;

  /// PWA broker list; replaced by the transports.json merge at
  /// boot when it loads (healthy set first). Fallback = the two
  /// brokers verified healthy 18 Dec 2026.
  List<String> brokers = [
    'wss://broker.emqx.io:8084/mqtt',
    'wss://mqtt.iotbhai.io',
  ];

  final _inbound =
      StreamController<(String, String, Map<String, dynamic>)>.broadcast();
  MqttServerClient? _client;
  final Set<String> _rooms = {};

  /// Topics already subscribed on the CURRENT connection.
  /// subscribeRooms/subscribeInbox are called on every sync
  /// pass, room join and reconnect; without this each call
  /// re-sent a SUBSCRIBE for every room x channel (and the
  /// duplicate 'status' channel doubled that one). Cleared
  /// when a fresh client connects (startClean: the broker
  /// holds no subscriptions for it). Auto-reconnect keeps it:
  /// resubscribeOnAutoReconnect replays the same set.
  final Set<String> _subscribedTopics = {};
  final Map<int, Completer<bool>> _pendingAcks = {};
  String? _inboxTopic;
  bool _connecting = false;
  void Function()? _onConnected;

  @override
  set onConnected(void Function()? callback) => _onConnected = callback;

  @override
  Stream<(String room, String channel, Map<String, dynamic> object)>
  get inbound => _inbound.stream;

  @override
  bool get connected =>
      _client?.connectionStatus?.state == MqttConnectionState.connected;

  @override
  Future<void> connect(List<String> rooms) async {
    _rooms.addAll(rooms);
    if (connected) {
      await subscribeRooms(rooms);
      return;
    }
    if (_connecting) return;
    _connecting = true;
    try {
      for (final broker in brokers) {
        try {
          await _connectTo(broker);
          if (connected) return;
        } catch (_) {
          // Try the next broker; server leg still carries delivery.
        }
      }
    } finally {
      _connecting = false;
    }
  }

  @override
  Future<void> subscribeInbox(String myPub24) async {
    final topic = 'dm-inbox/$myPub24/hello';
    final previous = _inboxTopic;
    _inboxTopic = topic;
    final client = _client;
    if (client == null || !connected) return;
    if (previous != null && previous != topic) {
      // Identity changed: stop listening on the old inbox.
      _subscribedTopics.remove(previous);
      try {
        client.unsubscribe(previous);
      } catch (_) {}
    }
    if (!_subscribedTopics.add(topic)) return;
    try {
      client.subscribe(topic, MqttQos.atLeastOnce);
    } catch (_) {
      _subscribedTopics.remove(topic);
    }
  }

  @override
  Future<bool> publishTopic(String topic, Map<String, dynamic> object) async {
    final client = _client;
    if (client == null || !connected) return false;
    final builder = MqttClientPayloadBuilder()..addString(jsonEncode(object));
    final payload = builder.payload;
    if (payload == null) return false;
    final id = client.publishMessage(topic, MqttQos.atLeastOnce, payload);
    final completer = Completer<bool>();
    _pendingAcks[id] = completer;
    return completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        _pendingAcks.remove(id);
        return false;
      },
    );
  }

  Future<void> _connectTo(String broker) async {
    final uri = Uri.parse(broker);
    final client = MqttServerClient.withPort(
      broker,
      'xgroup-$clientId',
      uri.hasPort ? uri.port : 443,
    );
    client.useWebSocket = true;
    client.websocketProtocols = MqttClientConstants.protocolsSingleDefault;
    client.keepAlivePeriod = 30;
    client.autoReconnect = true;
    client.resubscribeOnAutoReconnect = true;
    client.connectionMessage = MqttConnectMessage()
        .withClientIdentifier('xgroup-$clientId')
        .startClean()
        .withWillQos(MqttQos.atLeastOnce);
    client.onDisconnected = () {
      for (final completer in _pendingAcks.values) {
        if (!completer.isCompleted) completer.complete(false);
      }
      _pendingAcks.clear();
    };
    await client.connect().timeout(const Duration(seconds: 10));
    if (client.connectionStatus?.state != MqttConnectionState.connected) {
      throw StateError('mqtt connect failed');
    }
    _client = client;
    _subscribedTopics.clear();
    client.updates?.listen((messages) {
      for (final received in messages) {
        _handle(received.topic, received.payload);
      }
    });
    client.published?.listen((message) {
      final completer = _pendingAcks.remove(
        message.variableHeader?.messageIdentifier,
      );
      if (completer != null && !completer.isCompleted) {
        completer.complete(true);
      }
    });
    await subscribeRooms(_rooms.toList());
    final inbox = _inboxTopic;
    if (inbox != null && _subscribedTopics.add(inbox)) {
      try {
        client.subscribe(inbox, MqttQos.atLeastOnce);
      } catch (_) {
        _subscribedTopics.remove(inbox);
      }
    }
    _onConnected?.call();
  }

  void _handle(String topic, MqttMessage payload) {
    final slash = topic.lastIndexOf('/');
    if (slash <= 0) return;
    final room = topic.substring(0, slash);
    final channel = topic.substring(slash + 1);
    if (!mqttChannels.contains(channel)) return;
    if (payload is! MqttPublishMessage) return;
    try {
      final text = MqttPublishPayload.bytesToStringAsString(
        payload.payload.message,
      );
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) {
        _inbound.add((room, channel, decoded));
      }
    } catch (_) {
      // Junk on a public broker topic: drop.
    }
  }

  @override
  Future<void> subscribeRooms(List<String> rooms) async {
    _rooms.addAll(rooms);
    final client = _client;
    if (client == null || !connected) return;
    // Dedupe twice: repeated rooms in the input, and topics
    // already subscribed on this connection (the common case —
    // every sync pass re-asks for the full room list).
    for (final room in rooms.toSet()) {
      for (final channel in mqttChannels) {
        final topic = '$room/$channel';
        if (!_subscribedTopics.add(topic)) continue;
        try {
          client.subscribe(
            topic,
            const {'meta', 'presence', 'typing', 'profile'}.contains(channel)
                ? MqttQos.atMostOnce
                : MqttQos.atLeastOnce,
          );
        } catch (_) {
          _subscribedTopics.remove(topic);
        }
      }
    }
  }

  @override
  Future<bool> publishChannel(
    String room,
    String channel,
    Map<String, dynamic> object,
  ) => publish(room, object, channel: channel);

  @override
  Future<bool> publish(
    String room,
    Map<String, dynamic> object, {
    String channel = 'messages',
    bool retain = false,
  }) async {
    final client = _client;
    if (client == null || !connected) return false;
    final builder = MqttClientPayloadBuilder()..addString(jsonEncode(object));
    final payload = builder.payload;
    if (payload == null) return false;
    if (const {'meta', 'presence', 'typing', 'profile'}.contains(channel)) {
      // PWA publishes meta retained at QoS 0; no PUBACK to await.
      client.publishMessage(
        '$room/$channel',
        MqttQos.atMostOnce,
        payload,
        retain: retain,
      );
      return true;
    }
    final id = client.publishMessage(
      '$room/$channel',
      MqttQos.atLeastOnce,
      payload,
      retain: retain,
    );
    final completer = Completer<bool>();
    _pendingAcks[id] = completer;
    return completer.future.timeout(
      const Duration(seconds: 8),
      onTimeout: () {
        _pendingAcks.remove(id);
        return false;
      },
    );
  }

  @override
  Future<void> dispose() async {
    _client?.disconnect();
    await _inbound.close();
  }
}
