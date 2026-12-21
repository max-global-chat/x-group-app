import 'dart:async';

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:x_group_app/data/api_client.dart';
import 'package:x_group_app/data/fcm_service.dart';

class _FakeApi extends ApiClient {
  List<String>? lastRooms;
  List<String>? lastMuted;
  String? lastToken;
  bool pubStored = true;
  int registerCalls = 0;
  @override
  Future<PushRegistrationResult> registerPushToken(
    String token,
    String deviceId, {
    List<String> rooms = const [],
    List<String> muted = const [],
    String? pubkey,
    Map<String, dynamic>? proof,
    String platform = 'android',
    String targetKind = 'token',
  }) async {
    lastToken = token;
    lastRooms = rooms;
    lastMuted = muted;
    registerCalls++;
    return PushRegistrationResult(
      ok: true,
      rooms: rooms.length,
      proofVerified: pubStored,
      pubStored: pubStored,
      fcmConfigured: true,
    );
  }

  final unregistered = <String>[];
  @override
  Future<bool> unregisterPushToken(String token) async {
    unregistered.add(token);
    return true;
  }
}

class _FakeGateway implements MessagingGateway {
  _FakeGateway({this.token, this.registerError, this.getTokenError});
  String? token;
  Object? registerError;
  Object? getTokenError;
  int registerCalls = 0;
  int getTokenCalls = 0;
  bool backgroundSet = false;

  @override
  Future<void> initialize() async {}
  @override
  void onBackground() => backgroundSet = true;
  @override
  Future<bool> isSupported() async => true;
  @override
  Future<String> authorizationStatus() async => 'authorized';
  @override
  Future<void> requestPermission() async {}
  @override
  Future<void> register() async {
    registerCalls++;
    if (registerError != null) throw registerError!;
    // Deliberately does NOT emit onRegistered (existing
    // registration is not replayed) — the v0.8 root cause.
  }

  @override
  Future<String?> getToken() async {
    getTokenCalls++;
    if (getTokenError != null) throw getTokenError!;
    return token;
  }

  @override
  Stream<String> get onRegistered => const Stream.empty();
  @override
  Stream<String> get onTokenRefresh => const Stream.empty();
  @override
  Stream<WakeEvent> get onWakeRoom => const Stream.empty();
  @override
  Future<WakeEvent?> initialWake() async => null;
}

FcmPushService _service(_FakeApi api, _FakeGateway gw) => FcmPushService(
  api: api,
  deviceId: () => 'dev1',
  onWake: (_) async {},
  rooms: () => (rooms: <String>[], muted: <String>[]),
  gateway: gw,
  tokenTimeout: const Duration(seconds: 2),
);

void main() {
  test('getToken fallback delivers token register() never emitted', () async {
    final api = _FakeApi();
    final gw = _FakeGateway(token: 'tok-1');
    final svc = _service(api, gw);
    expect(await svc.tryInit(), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(svc.tokenPresent, isTrue);
    expect(svc.lastTokenError, isNull);
    expect(gw.backgroundSet, isTrue);
    // Registers even with 0 chats (proof-bound pubkey is the
    // first-contact inbox interest; no fake 'saved' room —
    // it broke the signed proof server-side).
    expect(api.lastToken, 'tok-1');
    expect(api.lastRooms, isEmpty);
    expect(svc.lastRegistrationOk, isTrue);
  });

  test('register() failure does not abort; getToken still runs', () async {
    final api = _FakeApi();
    final gw = _FakeGateway(
      token: 'tok-2',
      registerError: FirebaseException(
        plugin: 'firebase_messaging',
        code: 'unknown',
        message: 'boom',
      ),
    );
    final svc = _service(api, gw);
    expect(await svc.tryInit(), isTrue);
    expect(svc.tokenPresent, isTrue);
    expect(gw.getTokenCalls, 1);
  });

  test('null token surfaces exact error in diagnostics state', () async {
    final api = _FakeApi();
    final gw = _FakeGateway(token: null);
    final svc = _service(api, gw);
    await svc.tryInit();
    expect(svc.tokenPresent, isFalse);
    expect(svc.lastTokenError, contains('getToken returned null'));
    expect(svc.lastTokenError, contains('supported=true'));
    expect(svc.supported, isTrue);
    expect(svc.authorizationStatus, 'authorized');
  });

  test('getToken exception code/message captured, no token leaked', () async {
    final api = _FakeApi();
    final gw = _FakeGateway(
      getTokenError: FirebaseException(
        plugin: 'firebase_messaging',
        code: 'token-subscribe-failed',
        message: 'SERVICE_NOT_AVAILABLE',
      ),
    );
    final svc = _service(api, gw);
    await svc.tryInit();
    expect(svc.lastTokenError, contains('token-subscribe-failed'));
    expect(svc.lastTokenError, contains('SERVICE_NOT_AVAILABLE'));
  });

  test('every register() refetches token', () async {
    final api = _FakeApi();
    final gw = _FakeGateway(token: 'tok-3');
    final svc = _service(api, gw);
    await svc.tryInit();
    await svc.register();
    expect(gw.getTokenCalls, 2);
    expect(svc.tokenAttempts, 2);
  });
}
