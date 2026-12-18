import 'dart:async';
import 'dart:convert';

import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';

/// Live MQTT leg: same public wss brokers and `<room>/messages`
/// topics as the PWA. QoS 1 publish; confirmation via the
/// `published` stream (PUBACK). Server publish/pull is the durable
/// leg — MQTT is the instant leg, exactly like the PWA's race.
abstract interface class MqttTransport {
  Stream<(String room, Map<String, dynamic> object)> get inbound;
  bool get connected;
  Future<void> connect(List<String> rooms);
  Future<void> subscribeRooms(List<String> rooms);
  Future<bool> publish(String room, Map<String, dynamic> object);
  Future<void> dispose();
}

class MqttClientTransport implements MqttTransport {
  MqttClientTransport({required this.clientId});

  final String clientId;

  /// PWA broker list (transports.json healthy set, 18 Dec 2026).
  static const brokers = [
    'wss://broker.emqx.io:8084/mqtt',
    'wss://mqtt.iotbhai.io',
  ];

  final _inbound = StreamController<(String, Map<String, dynamic>)>.broadcast();
  MqttServerClient? _client;
  final Set<String> _rooms = {};
  final Map<int, Completer<bool>> _pendingAcks = {};

  @override
  Stream<(String room, Map<String, dynamic> object)> get inbound =>
      _inbound.stream;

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
    for (final broker in brokers) {
      try {
        await _connectTo(broker);
        if (connected) return;
      } catch (_) {
        // Try the next broker; server leg still carries delivery.
      }
    }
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
  }

  void _handle(String topic, MqttMessage payload) {
    if (!topic.endsWith('/messages')) return;
    final room = topic.substring(0, topic.length - '/messages'.length);
    if (payload is! MqttPublishMessage) return;
    try {
      final text = MqttPublishPayload.bytesToStringAsString(
        payload.payload.message,
      );
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) _inbound.add((room, decoded));
    } catch (_) {
      // Junk on a public broker topic: drop.
    }
  }

  @override
  Future<void> subscribeRooms(List<String> rooms) async {
    _rooms.addAll(rooms);
    final client = _client;
    if (client == null || !connected) return;
    for (final room in rooms) {
      client.subscribe('$room/messages', MqttQos.atLeastOnce);
    }
  }

  @override
  Future<bool> publish(String room, Map<String, dynamic> object) async {
    final client = _client;
    if (client == null || !connected) return false;
    final builder = MqttClientPayloadBuilder()..addString(jsonEncode(object));
    final payload = builder.payload;
    if (payload == null) return false;
    final id = client.publishMessage(
      '$room/messages',
      MqttQos.atLeastOnce,
      payload,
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
