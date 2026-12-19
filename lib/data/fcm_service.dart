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

class FcmPushService implements PushService {
  FcmPushService({
    required this.api,
    required this.deviceId,
    required this.onWake,
    this.rooms,
    this.secret,
    this.pubkey,
  });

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

  bool get configured => _configured;

  @override
  String get transportName => _configured
      ? 'Firebase wake-up push (content-free; decrypts on this phone)'
      : 'Local only — add google-services.json (Firebase project) '
            'for closed-app push; see docs/FCM.md';

  /// Returns true when Firebase config is present and push is live.
  Future<bool> tryInit() async {
    try {
      await Firebase.initializeApp();
    } catch (e) {
      // No google-services.json / GoogleService-Info.plist yet.
      debugPrint('FCM not configured: $e');
      _configured = false;
      return false;
    }
    _configured = true;
    FirebaseMessaging.onBackgroundMessage(fcmBackgroundHandler);
    final messaging = FirebaseMessaging.instance;
    // Permission is asked once in the first-open flow; here we
    // only read status so FCM never double-prompts.
    await messaging.setForegroundNotificationPresentationOptions(
      alert: false,
      badge: false,
      sound: false,
    );
    FirebaseMessaging.onMessage.listen((message) {
      // Foreground: decrypt-on-device path, no FCM-displayed text.
      unawaited(onWake(message.data['room'] as String?));
    });
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      unawaited(onWake(message.data['room'] as String?));
    });
    // Modern registration API (firebase_messaging 17):
    // register() + onRegistered stream (fires on refresh too).
    messaging.onRegistered.listen((fresh) {
      token = fresh;
      _registeredKey = null; // force re-register with the new token
      unawaited(refreshRegistration());
    });
    await messaging.register();
    // Token may arrive via onRegistered; also try now and retry
    // with backoff so first-open registration cannot silently fail.
    unawaited(refreshRegistration());
    _scheduleRetry();
    return true;
  }

  @override
  Future<void> register() async {
    if (!_configured) await tryInit();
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
      unawaited(refreshRegistration());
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
    final sortedRooms = [...interest.rooms]..sort();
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
