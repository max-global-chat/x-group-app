import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Persistent session storage (phase 2).
///
/// Only the ROTATING REFRESH token is persisted, in platform
/// secure storage (Android Keystore / iOS Keychain). The access
/// token lives in memory. Refresh rotates on every use; the
/// server revokes the whole token family if an old refresh token
/// is replayed (reuse detection). Nothing here touches the E2EE
/// identity keys — signing out never deletes chats or identity.
class SessionStore {
  SessionStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  static const _refreshKey = 'auth_refresh_token_v2';
  static const _usernameKey = 'auth_username_v2';

  Future<void> save({required String refreshToken, String? username}) async {
    await _storage.write(key: _refreshKey, value: refreshToken);
    if (username != null) {
      await _storage.write(key: _usernameKey, value: username);
    }
  }

  Future<String?> refreshToken() => _storage.read(key: _refreshKey);
  Future<String?> username() => _storage.read(key: _usernameKey);

  Future<void> clear() async {
    await _storage.delete(key: _refreshKey);
    await _storage.delete(key: _usernameKey);
  }
}

class AuthSession {
  const AuthSession({
    required this.id,
    required this.deviceLabel,
    required this.platform,
    required this.createdAt,
    required this.lastSeenAt,
    required this.current,
  });
  final int id;
  final String deviceLabel;
  final String platform;
  final DateTime? createdAt;
  final DateTime? lastSeenAt;
  final bool current;

  factory AuthSession.fromJson(Map<String, dynamic> j) => AuthSession(
    id: (j['id'] as num?)?.toInt() ?? 0,
    deviceLabel: (j['deviceLabel'] as String?) ?? 'Device',
    platform: (j['platform'] as String?) ?? '',
    createdAt: DateTime.tryParse((j['createdAt'] as String?) ?? ''),
    lastSeenAt: DateTime.tryParse((j['lastSeenAt'] as String?) ?? ''),
    current: j['current'] == true,
  );
}
