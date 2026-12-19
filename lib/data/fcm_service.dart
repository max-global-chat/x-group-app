import 'dart:async';
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import 'api_client.dart';
import 'notification_service.dart';
import 'transport/nostr_event.dart';

/// Firebase Cloud Messaging — ready for google-services.json.
///
/// Design (wake-up only, Signal/WhatsApp model):
/// - Server sends a DATA-ONLY message {room, kind:"wake"} — never
///   message text, never sender preview. FCM/Google see no content.
/// - On wake, the app pulls ciphertext from our server, decrypts
///   on-device (SyncEngine), and posts the local notification with
///   preview (recipient toggle) + badge — same path as live sync.
/// - Registration (POST /api/push/register-device, server slice 8)
///   carries token + room interest + muted rooms + a signed proof
///   binding the device pubkey, so first-contact DMs can wake this
///   phone and nobody can claim someone else's pubkey.
/// - Without google-services.json (no Firebase project yet),
///   [tryInit] fails soft: build and app run normally, local
///   notifications only, diagnostics say so honestly.
/// Setup steps: docs/FCM.md.
@pragma('vm:entry-point')
Future<void> fcmBackgroundHandler(RemoteMessage message) async {
  // Background isolate: no SyncEngine/crypto here yet, so show a
  // content-free wake notification; tapping opens the exact chat
  // and the foreground sync decrypts + previews. Never display
  // anything from the FCM payload beyond the room id. Badge is
  // unknown server-side (unread lives on this phone), so 0 =
  // leave the launcher badge as the last sync set it.
  try {
    await Firebase.initializeApp();
  } catch (_) {}
  final room = message.data['room'];
  final notifications = NotificationService();
  await notifications.showMessage(
    chatId: room is String && room.isNotEmpty ? room : 'home',
    title: 'X Group',
    body: 'New message',
    showPreview: false,
    badgeCount: 0,
  );
}

/// Injectable messaging surface so token logic is unit-testable
/// with a fake (19 Dec: token silently stayed null on the user's
/// phone — register() alone never delivered a token and any
/// failure was swallowed).
abstract class MessagingGateway {
  Future<void> initialize();
  void onBackground();
  Future<bool> isSupported();
  Future<String> authorizationStatus();
  Future<void> requestPermission();
  Future<void> register();
  Future<String?> getToken();
  Stream<String> get onRegistered;
  Stream<String> get onTokenRefresh;
  Stream<String?> get onWakeRoom;
}

class _FirebaseGateway implements MessagingGateway {
  FirebaseMessaging get _m => FirebaseMessaging.instance;
  @override
  Future<void> initialize() => Firebase.initializeApp();
  @override
  void onBackground() =>
      FirebaseMessaging.onBackgroundMessage(fcmBackgroundHandler);
  @override
  Future<bool> isSupported() => _m.isSupported();
  @override
  Future<String> authorizationStatus() async =>
      (await _m.getNotificationSettings()).authorizationStatus.name;
  @override
  Future<void> requestPermission() async {
    await _m.requestPermission(alert: true, badge: true, sound: true);
  }

  @override
  Future<void> register() => _m.register();
  @override
  // getToken is deprecated in favour of register/onRegistered,
  // but onRegistered does not replay an existing registration,
  // so getToken is the reliable every-open fetch (fallback).
  // ignore: deprecated_member_use
  Future<String?> getToken() => _m.getToken();
  @override
  Stream<String> get onRegistered => _m.onRegistered;
  @override
  // ignore: deprecated_member_use
  Stream<String> get onTokenRefresh => _m.onTokenRefresh;
  @override
  Stream<String?> get onWakeRoom {
    late StreamController<String?> c;
    StreamSubscription<String?>? a, b;
    c = StreamController<String?>(
      onListen: () {
        a = FirebaseMessaging.onMessage
            .map((m) => m.data['room'] as String?)
            .listen(c.add, onError: c.addError);
        b = FirebaseMessaging.onMessageOpenedApp
            .map((m) => m.data['room'] as String?)
            .listen(c.add, onError: c.addError);
      },
      onCancel: () async {
        await a?.cancel();
        await b?.cancel();
      },
    );
    return c.stream;
  }
}

class FcmPushService implements PushService {
  FcmPushService({
    required this.api,
    required this.deviceId,
    required this.onWake,
    this.rooms,
    this.secret,
    this.pubkey,
    MessagingGateway? gateway,
    this.tokenTimeout = const Duration(seconds: 15),
  }) : gateway = gateway ?? _FirebaseGateway();

  final MessagingGateway gateway;
  final Duration tokenTimeout;

  final ApiClient api;
  final String Function() deviceId;

  /// Wake callback: pull + decrypt + notify via SyncEngine.
  final Future<void> Function(String? room) onWake;

  /// Current (rooms, muted) interest, read at registration time.
  final ({List<String> rooms, List<String> muted}) Function()? rooms;

  /// Device identity for the signed registration proof.
  final List<int> Function()? secret;
  final String Function()? pubkey;

  bool _configured = false;
  String? token;
  String? _registeredKey;
  Timer? _retryTimer;
  int _retryAttempt = 0;

  /// Diagnostics (19 Dec: user got no closed-app notification and
  /// could not see why). Never exposes the token itself.
  bool get tokenPresent => token != null && token!.isNotEmpty;
  bool? lastRegistrationOk;
  DateTime? lastRegistrationAt;
  List<String> registeredRooms = const [];
  String? lastRegistrationError;

  /// Exact token-fetch failure (code/message, never the token).
  String? lastTokenError;
  String? authorizationStatus;
  bool? supported;
  DateTime? lastTokenAttemptAt;
  int tokenAttempts = 0;
  bool _listenersAttached = false;

  static String describeError(Object e) {
    if (e is FirebaseException) {
      return '${e.plugin}/${e.code}: ${e.message ?? ''}'.trim();
    }
    if (e is TimeoutException) return 'timeout: ${e.message ?? ''}'.trim();
    return '$e';
  }

  bool get configured => _configured;

  @override
  String get transportName => _configured
      ? 'Firebase wake-up push (content-free; decrypts on this phone)'
      : 'Local only — add google-services.json (Firebase project) '
            'for closed-app push; see docs/FCM.md';

  /// Returns true when Firebase config is present.
  /// Every open: initialize, background handler FIRST, read/request
  /// permission, register() AND getToken() with timeout —
  /// onRegistered alone does not replay an existing registration
  /// (root cause of token:no on v0.8), and an uncaught register()
  /// failure previously aborted init silently. Errors are captured
  /// for diagnostics and retried with backoff.
  Future<bool> tryInit() async {
    try {
      await gateway.initialize().timeout(tokenTimeout);
    } catch (e) {
      lastTokenError = 'initializeApp ${describeError(e)}';
      debugPrint('FCM not configured: $lastTokenError');
      _configured = false;
      return false;
    }
    _configured = true;
    try {
      gateway.onBackground();
    } catch (e) {
      lastTokenError = 'onBackgroundMessage ${describeError(e)}';
    }
    if (!_listenersAttached) {
      _listenersAttached = true;
      gateway.onRegistered.listen(_acceptToken, onError: _tokenStreamError);
      gateway.onTokenRefresh.listen(_acceptToken, onError: _tokenStreamError);
      gateway.onWakeRoom.listen((room) => unawaited(onWake(room)));
    }
    await fetchToken();
    return true;
  }

  void _tokenStreamError(Object e) {
    lastTokenError = 'token stream ${describeError(e)}';
    _scheduleRetry();
  }

  void _acceptToken(String fresh) {
    if (fresh.isEmpty) return;
    if (fresh != token) _registeredKey = null;
    token = fresh;
    lastTokenError = null;
    unawaited(refreshRegistration());
  }

  /// Fetch the token now (every open / diagnostics refresh).
  Future<void> fetchToken() async {
    if (!_configured) return;
    tokenAttempts++;
    lastTokenAttemptAt = DateTime.now();
    try {
      supported = await gateway.isSupported().timeout(tokenTimeout);
      authorizationStatus = await gateway
          .authorizationStatus()
          .timeout(tokenTimeout);
      if (authorizationStatus == 'notDetermined') {
        await gateway.requestPermission().timeout(tokenTimeout);
        authorizationStatus = await gateway
            .authorizationStatus()
            .timeout(tokenTimeout);
      }
    } catch (e) {
      lastTokenError = 'settings ${describeError(e)}';
    }
    try {
      await gateway.register().timeout(tokenTimeout);
    } catch (e) {
      lastTokenError = 'register ${describeError(e)}';
    }
    try {
      final fetched = await gateway.getToken().timeout(tokenTimeout);
      if (fetched != null && fetched.isNotEmpty) {
        _acceptToken(fetched);
        return;
      }
      lastTokenError ??=
          'getToken returned null (supported=$supported, '
          'permission=$authorizationStatus; check Google Play services)';
    } catch (e) {
      lastTokenError = 'getToken ${describeError(e)}';
    }
    if (!tokenPresent) _scheduleRetry();
  }

  @override
  Future<void> register() async {
    if (!_configured) {
      await tryInit();
    } else {
      await fetchToken();
    }
    await refreshRegistration();
  }

  /// (Re-)register token + room interest with the server.
  /// Deduped by a hash of token/rooms/muted: callers may invoke
  /// on every chat-list change; only real changes hit the API.
  void _scheduleRetry() {
    _retryTimer?.cancel();
    if (lastRegistrationOk == true) return;
    final delay = Duration(
      seconds: [10, 30, 90, 300][_retryAttempt.clamp(0, 3)],
    );
    _retryTimer = Timer(delay, () {
      _retryAttempt++;
      unawaited(() async {
        if (!tokenPresent) await fetchToken();
        await refreshRegistration();
      }());
      _scheduleRetry();
    });
  }

  Future<void> refreshRegistration() async {
    final current = token;
    if (!_configured || current == null || current.isEmpty) {
      if (_configured) _scheduleRetry();
      return;
    }
    final interest = rooms?.call() ?? (rooms: <String>[], muted: <String>[]);
    // Always register (even 0 chats): 'saved' interest + signed
    // pubkey proof lets first-contact DMs wake this phone.
    final sortedRooms = {...interest.rooms, 'saved'}.toList()..sort();
    final sortedMuted = [...interest.muted]..sort();
    final key = '$current|${sortedRooms.join(',')}|${sortedMuted.join(',')}';
    if (key == _registeredKey) return;
    final proof = await _registrationProof(current, sortedRooms, sortedMuted);
    bool ok;
    try {
      ok = await api.registerPushToken(
        current,
        deviceId(),
        rooms: sortedRooms,
        muted: sortedMuted,
        pubkey: pubkey?.call(),
        proof: proof,
      );
      lastRegistrationError = ok ? null : 'server did not confirm';
    } catch (e) {
      ok = false;
      lastRegistrationError = '$e';
    }
    lastRegistrationOk = ok;
    lastRegistrationAt = DateTime.now();
    if (ok) {
      _registeredKey = key;
      registeredRooms = sortedRooms;
      _retryAttempt = 0;
      _retryTimer?.cancel();
    } else {
      _scheduleRetry();
    }
  }

  /// Signed proof mirroring the server contract (fcm.php
  /// xg_fcm_register_proof): kind-1, tag c=fcmreg, content binds
  /// pub + sha256(token) + sha256(interest JSON). Null when the
  /// identity is not ready — registration then keeps room
  /// interest only, never a pubkey claim.
  Future<Map<String, dynamic>?> _registrationProof(
    String token,
    List<String> sortedRooms,
    List<String> sortedMuted,
  ) async {
    final secretFn = secret;
    final pub = pubkey?.call();
    if (secretFn == null || pub == null || pub.isEmpty) return null;
    try {
      final interest = jsonEncode({
        'rooms': sortedRooms,
        'muted': sortedMuted,
        'platform': 'android',
        'deviceId': deviceId(),
      });
      Future<String> sha256Hex(String text) async {
        final hash = await Sha256().hash(utf8.encode(text));
        return hash.bytes
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join();
      }

      final event = await NostrEvent.sign(
        secret: secretFn(),
        kind: 1,
        tags: [
          ['c', 'fcmreg'],
        ],
        content: jsonEncode({
          'type': 'fcm-register',
          'pub': pub,
          'tokenHash': await sha256Hex(token),
          'interestHash': await sha256Hex(interest),
        }),
      );
      return event.toJson();
    } catch (_) {
      return null;
    }
  }
}
