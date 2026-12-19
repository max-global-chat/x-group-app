import 'dart:async';
import 'dart:ui' show DartPluginRegistrant;
import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';

import 'package:flutter/widgets.dart';

import 'api_client.dart';
import 'database.dart';
import 'identity_service.dart';
import 'notification_service.dart';
import 'transport/nostr_event.dart';
import 'wake_service.dart';

/// One data-only FCM wake: room + message id, never content.
class WakeEvent {
  const WakeEvent({this.room, this.messageId});
  final String? room;
  final String? messageId;
  static WakeEvent fromData(Map<String, dynamic> data) => WakeEvent(
    room: data['room'] is String ? data['room'] as String : null,
    messageId: data['mid'] is String ? data['mid'] as String : null,
  );
}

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
  // Background isolate (app closed/killed): pull ciphertext,
  // decrypt on-device, alert with preview/badge/mute honoured
  // (wake_service). Plugins other than Firebase need explicit
  // registration in this isolate.
  WidgetsFlutterBinding.ensureInitialized();
  try {
    DartPluginRegistrant.ensureInitialized();
  } catch (_) {}
  try {
    await Firebase.initializeApp();
  } catch (_) {}
  final wake = WakeEvent.fromData(message.data);
  AppDatabase? db;
  try {
    db = await AppDatabase.open();
    await handlePushWake(
      db: db,
      api: ApiClient(),
      identity: IdentityService(),
      notifications: NotificationService()
        ..backgroundActionHandler = notificationActionBackgroundHandler,
      room: wake.room,
      messageId: wake.messageId,
    );
  } catch (_) {
    // handlePushWake already falls back to a generic alert;
    // reaching here means even the DB would not open.
    try {
      await NotificationService().showMessage(
        chatId: wake.room != null && Rooms.isValid(wake.room!)
            ? wake.room!
            : 'saved',
        title: 'X Group',
        body: 'New message',
        showPreview: false,
        badgeCount: 0,
      );
    } catch (_) {}
  }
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
  Stream<WakeEvent> get onWakeRoom;
  Future<WakeEvent?> initialWake();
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
  Stream<WakeEvent> get onWakeRoom {
    late StreamController<WakeEvent> c;
    StreamSubscription<WakeEvent>? a, b;
    c = StreamController<WakeEvent>(
      onListen: () {
        a = FirebaseMessaging.onMessage
            .map((m) => WakeEvent.fromData(m.data))
            .listen(c.add, onError: c.addError);
        b = FirebaseMessaging.onMessageOpenedApp
            .map((m) => WakeEvent.fromData(m.data))
            .listen(c.add, onError: c.addError);
      },
      onCancel: () async {
        await a?.cancel();
        await b?.cancel();
      },
    );
    return c.stream;
  }

  @override
  Future<WakeEvent?> initialWake() async {
    final m = await _m.getInitialMessage();
    return m == null ? null : WakeEvent.fromData(m.data);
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
  final Future<void> Function(WakeEvent wake) onWake;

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
  List<String> registeredMuted = const [];
  String? lastRegistrationError;

  /// Server-confirmed registration quality: proof/pubkey stored
  /// (first-contact DM wake) and Firebase configured server-side.
  bool? proofVerified;
  bool? pubStored;
  bool? serverFcmConfigured;
  int? serverRooms;

  /// Last wake seen by THIS process (background wakes persist
  /// theirs in the DB; diagnostics merge both).
  DateTime? lastWakeAt;
  String? lastWakeRoom;
  final Set<String> _seenWakeMids = {};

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
      gateway.onWakeRoom.listen((wake) => unawaited(_deliverWake(wake)));
      unawaited(
        gateway
            .initialWake()
            .then((wake) {
              if (wake != null) return _deliverWake(wake);
            })
            .catchError((_) {}),
      );
    }
    await fetchToken();
    return true;
  }

  /// Foreground wake dedupe: onMessage + onMessageOpenedApp +
  /// initial message can all report the same wake; the filing
  /// path dedupes messages, this dedupes the pull itself.
  Future<void> _deliverWake(WakeEvent wake) async {
    final mid = wake.messageId;
    if (mid != null && mid.isNotEmpty) {
      if (_seenWakeMids.contains(mid)) return;
      _seenWakeMids.add(mid);
      if (_seenWakeMids.length > 200) _seenWakeMids.clear();
    }
    lastWakeAt = DateTime.now();
    lastWakeRoom = wake.room;
    await onWake(wake);
  }

  void _tokenStreamError(Object e) {
    lastTokenError = 'token stream ${describeError(e)}';
    _scheduleRetry();
  }

  void _acceptToken(String fresh) {
    if (fresh.isEmpty) return;
    final old = token;
    if (fresh != token) {
      _registeredKey = null;
      // Retire the rotated token server-side so it cannot wake
      // (or be counted) alongside the new one.
      if (old != null && old.isNotEmpty) {
        unawaited(api.unregisterPushToken(old));
      }
    }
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
      authorizationStatus = await gateway.authorizationStatus().timeout(
        tokenTimeout,
      );
      if (authorizationStatus == 'notDetermined') {
        await gateway.requestPermission().timeout(tokenTimeout);
        authorizationStatus = await gateway.authorizationStatus().timeout(
          tokenTimeout,
        );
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

  /// Serialized: join-then-leave in quick succession must not
  /// let an older interest overwrite a newer one server-side
  /// (responses arriving out of order). Calls chain; each run
  /// re-reads the CURRENT interest.
  Future<void> _refreshChain = Future.value();
  Future<void> refreshRegistration() {
    final run = _refreshChain.then((_) => _refreshRegistrationNow());
    _refreshChain = run.catchError((_) {});
    return run;
  }

  Future<void> _refreshRegistrationNow() async {
    final current = token;
    if (!_configured || current == null || current.isEmpty) {
      if (_configured) _scheduleRetry();
      return;
    }
    final interest = rooms?.call() ?? (rooms: <String>[], muted: <String>[]);
    // Real rooms only. 'saved' is a local-only chat with no
    // sender — registering it did nothing server-side (invalid
    // room, filtered) AND broke the signed proof: the client
    // bound 'saved' into the interest hash while the server
    // verified against its filtered list, so every proof
    // failed and the pubkey (first-contact DM wake) was never
    // stored. The proof-bound pubkey IS the inbox interest.
    final sortedRooms = interest.rooms.where(Rooms.isValid).toSet().toList()
      ..sort();
    final sortedMuted = interest.muted.where(Rooms.isValid).toSet().toList()
      ..sort();
    final pub = pubkey?.call() ?? '';
    // Pubkey/device in the dedupe key: restoring a different
    // identity on this phone must re-register, or the server
    // keeps waking for the OLD identity's first-contact DMs.
    final key =
        '$current|$pub|${deviceId()}|'
        '${sortedRooms.join(',')}|${sortedMuted.join(',')}';
    if (key == _registeredKey) return;
    final proof = await _registrationProof(current, sortedRooms, sortedMuted);
    final result = await api.registerPushToken(
      current,
      deviceId(),
      rooms: sortedRooms,
      muted: sortedMuted,
      pubkey: pub.isEmpty ? null : pub,
      proof: proof,
    );
    proofVerified = result.proofVerified;
    pubStored = result.pubStored;
    serverFcmConfigured = result.fcmConfigured;
    serverRooms = result.rooms;
    // Registered-but-pubkey-less is a partial failure when we
    // have an identity: known rooms wake, first-contact DMs
    // do not. Keep retrying instead of caching it as done.
    final proofExpected = pub.isNotEmpty;
    final ok = result.ok && (!proofExpected || result.pubStored);
    lastRegistrationError = ok
        ? null
        : result.error ??
              (!result.ok
                  ? 'server did not confirm'
                  : 'server stored no pubkey proof — '
                        'first-contact DMs cannot wake this phone yet');
    lastRegistrationOk = ok;
    lastRegistrationAt = DateTime.now();
    if (ok) {
      _registeredKey = key;
      registeredRooms = sortedRooms;
      registeredMuted = sortedMuted;
      _retryAttempt = 0;
      _retryTimer?.cancel();
    } else {
      registeredRooms = sortedRooms;
      registeredMuted = sortedMuted;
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
