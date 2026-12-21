import 'dart:convert';

import 'package:http/http.dart' as http;

import 'auth/auth_models.dart';
import 'auth/session_store.dart';
import 'device_first.dart';
import 'group_meta.dart';
import 'hardening.dart';
import 'models.dart';

class ApiException implements Exception {
  ApiException(
    this.message, {
    this.statusCode,
    this.code,
    this.retryAfterSec,
    this.suggestions = const [],
  });
  final String message;
  final int? statusCode;

  /// DB-checked username alternatives on username_taken /
  /// bad_username (Google first sign-in prefill).

  /// Server error code (e.g. 'locked') for friendly mapping.
  final String? code;

  /// Lockout / cooldown countdown when the server sends one.
  final int? retryAfterSec;
  final List<String> suggestions;
  @override
  String toString() => message;
}

class AuthResult {
  const AuthResult({
    required this.username,
    required this.token,
    this.bundle,
    this.hasRecoveryCode,
    this.hasRecoveryWrap,
    this.bundleUpdatedAt,
    this.refreshToken,
    this.email,
    this.emailVerified,
    this.needsUsername = false,
    this.googleWrapEnabled = false,
    this.bundlePasswordStale = false,
    this.accountStatus,
    this.deleteAfter,
    this.googleSecret,
    this.hasPassword,
    this.serverTime,
    this.accessExpiresInSec,
    this.verificationSent,
    this.suggestedUsername,
    this.usernameSuggestions = const [],
  });
  final String username;
  final String token;

  /// Encrypted identity backup (string); server cannot read it.
  final Object? bundle;
  final bool? hasRecoveryCode;
  final bool? hasRecoveryWrap;
  final int? bundleUpdatedAt;

  /// Phase 2: rotating refresh token (persist in secure storage
  /// only), verified-email state and lifecycle flags.
  final String? refreshToken;
  final String? email;
  final bool? emailVerified;
  final bool needsUsername;
  final bool googleWrapEnabled;

  /// True after an email password reset that could not rewrap the
  /// backup: bundle still stored, password wrap stale (docs/AUTH).
  final bool bundlePasswordStale;
  final String? accountStatus;
  final String? deleteAfter;

  /// Opt-in Google-wrap pepper, released only to the Google-
  /// authenticated session. Memory only; never persisted.
  final String? googleSecret;

  /// False for Google-only accounts (guidance: set a password +
  /// recovery code). [serverTime] drives clock-skew warnings.
  final bool? hasPassword;
  final int? serverTime;

  /// Access-token lifetime from the server (v2 sends
  /// accessExpiresInSec); drives proactive refresh.
  final int? accessExpiresInSec;

  /// True only when the server says a verification email was
  /// actually sent/queued for sending — never assumed.
  final bool? verificationSent;

  /// Google first sign-in (needsUsername): server-generated,
  /// DB-checked username from the Google name/email + numeric
  /// alternatives, prefilled editable by the UI.
  final String? suggestedUsername;
  final List<String> usernameSuggestions;

  factory AuthResult.fromJson(Map<String, dynamic> body, String fallback) =>
      AuthResult(
        username: (body['username'] as String?) ?? fallback,
        token: (body['token'] as String?) ?? '',
        bundle: body['bundle'],
        hasRecoveryCode: body['hasRecoveryCode'] as bool?,
        hasRecoveryWrap: body['hasRecoveryWrap'] as bool?,
        bundleUpdatedAt: (body['bundleUpdatedAt'] as num?)?.toInt(),
        refreshToken: body['refreshToken'] as String?,
        email: body['email'] as String?,
        emailVerified: body['emailVerified'] as bool?,
        needsUsername: body['needsUsername'] == true,
        googleWrapEnabled: body['googleWrapEnabled'] == true,
        bundlePasswordStale: body['bundlePasswordStale'] == true,
        accountStatus: body['accountStatus'] as String?,
        deleteAfter: body['deleteAfter'] as String?,
        googleSecret: body['googleSecret'] as String?,
        hasPassword: body['hasPassword'] as bool?,
        serverTime: (body['serverTime'] as num?)?.toInt(),
        accessExpiresInSec: (body['accessExpiresInSec'] as num?)?.toInt(),
        verificationSent: body['verificationSent'] as bool?,
        suggestedUsername: body['suggestedUsername'] as String?,
        usernameSuggestions: body['suggestions'] is List
            ? (body['suggestions'] as List).whereType<String>().toList()
            : const [],
      );
}

/// Client for the existing X Group backend (Hostinger PHP/MySQL).
/// Endpoints verified against tools/server-api/api.php.
class ApiClient {
  ApiClient({http.Client? client, this.baseUrl = defaultBaseUrl})
    : _client = client ?? http.Client();

  static const defaultBaseUrl =
      'https://spry-lightseagreen-eel-67.hostingersite.com/api';

  final http.Client _client;
  final String baseUrl;
  String? token;

  /// Server-clock offset (health `time`) + session expiry, so
  /// proofs/token refresh use server-adjusted time (clock skew).
  final ClockSkew clock = ClockSkew();
  int? tokenExpiresAtMs;
  bool _clockSeeded = false;

  /// Set by AppState: rotate the refresh token and install the
  /// new access token. Called once on a 401 (never for the
  /// auth-entry routes themselves), then the request retries.
  Future<bool> Function()? refreshHandler;
  bool _refreshing = false;

  int serverNowMs() => clock.adjustedNow(DateTime.now().millisecondsSinceEpoch);

  bool get sessionNeedsRefresh =>
      token != null &&
      tokenNeedsRefresh(
        expiresAtMs: tokenExpiresAtMs,
        localNowMs: DateTime.now().millisecondsSinceEpoch,
        offsetMs: clock.offsetMs,
        // Access tokens live ~1 h: refresh in the last 5 min,
        // not constantly (the 24 h default suits legacy tokens).
        marginMs: 5 * 60 * 1000,
      );

  void _observeServerTime(Map<String, dynamic> body) {
    final t = body['time'] ?? body['serverTime'];
    if (t is num) {
      clock.observe(
        t.toInt() * 1000,
        DateTime.now().millisecondsSinceEpoch,
        first: !_clockSeeded,
      );
      _clockSeeded = true;
    }
    final exp = body['tokenExpiresAt'] ?? body['expiresAt'];
    if (exp is num) {
      // Server may send seconds or ms; normalise.
      tokenExpiresAtMs = exp > 100000000000 ? exp.toInt() : exp.toInt() * 1000;
    }
    final ttl = body['accessExpiresInSec'];
    if (ttl is num && ttl > 0) {
      tokenExpiresAtMs =
          DateTime.now().millisecondsSinceEpoch + ttl.toInt() * 1000;
    }
  }

  static const _noRetryPaths = {
    '/auth/v2/login',
    '/auth/v2/register',
    '/auth/v2/google',
    '/auth/v2/refresh',
    '/auth/login',
    '/auth/register',
    '/auth/forgot',
    '/auth/forgot/bundle',
  };

  /// Run an authed request; on 401 refresh once and retry once.
  /// A second 401 (or no refresh handler) surfaces honestly.
  Future<Map<String, dynamic>> _authed(
    String path,
    Future<http.Response> Function() make,
  ) async {
    try {
      return await _json(make());
    } on ApiException catch (e) {
      final handler = refreshHandler;
      if (e.statusCode != 401 ||
          handler == null ||
          _refreshing ||
          _noRetryPaths.contains(path)) {
        rethrow;
      }
      _refreshing = true;
      bool ok;
      try {
        ok = await handler();
      } catch (_) {
        ok = false;
      } finally {
        _refreshing = false;
      }
      if (!ok) rethrow;
      return _json(make());
    }
  }

  /// Skew view for auth UI warnings (same underlying clock).
  ClockSkew? get clockSkew => _clockSeeded ? clock : null;

  Map<String, String> get _headers => {
    'Content-Type': 'application/json',
    if (token != null) 'Authorization': 'Bearer $token',
  };

  Future<Map<String, dynamic>> _json(Future<http.Response> future) async {
    final http.Response res;
    try {
      res = await future.timeout(const Duration(seconds: 20));
    } catch (_) {
      throw ApiException('No connection. Check your internet and try again.');
    }
    Map<String, dynamic> body = {};
    try {
      final decoded = jsonDecode(res.body);
      if (decoded is Map<String, dynamic>) body = decoded;
    } catch (_) {
      // Non-JSON body: fall through to status handling.
    }
    _observeServerTime(body);
    if (res.statusCode >= 200 && res.statusCode < 300) return body;
    final code = body['error'] as String?;
    final serverMessage = body['message'] as String?;
    final message = code != null
        ? FriendlyAuthErrors.message(code, serverMessage: serverMessage)
        : (serverMessage == null
                  ? null
                  : sanitizedLog(serverMessage, maxLen: 160)) ??
              switch (res.statusCode) {
                401 =>
                  'Incorrect username or password. Check both and try again.',
                409 => 'That username is already taken.',
                429 => 'Too many attempts. Wait a minute and try again.',
                _ => 'Something went wrong (${res.statusCode}). Try again.',
              };
    throw ApiException(
      message,
      statusCode: res.statusCode,
      code: code,
      retryAfterSec: (body['retryAfterSec'] as num?)?.toInt(),
      suggestions: body['suggestions'] is List
          ? (body['suggestions'] as List).whereType<String>().toList()
          : const [],
    );
  }

  Future<bool> health() async {
    try {
      final body = await _json(_client.get(Uri.parse('$baseUrl/health')));
      return body['ok'] == true;
    } on ApiException {
      return false;
    }
  }

  /// POST /api/auth/login — optional account recovery, app works without it.
  Future<AuthResult> login(
    String username,
    String password, {
    String? deviceId,
    String? pubkey,
  }) async {
    final body = await _json(
      _client.post(
        Uri.parse('$baseUrl/auth/login'),
        headers: _headers,
        body: jsonEncode({
          'username': username,
          'password': password,
          'deviceId': ?deviceId,
          'pubkey': ?pubkey,
        }),
      ),
    );
    final result = AuthResult.fromJson(body, username);
    token = result.token.isEmpty ? null : result.token;
    return result;
  }

  /// POST /api/auth/register
  Future<AuthResult> register(
    String username,
    String password, {
    String? bundle,
    String? recoveryCode,
    String? deviceId,
    String? pubkey,
  }) async {
    final body = await _json(
      _client.post(
        Uri.parse('$baseUrl/auth/register'),
        headers: _headers,
        body: jsonEncode({
          'username': username,
          'password': password,
          'bundle': ?bundle,
          'recoveryCode': ?recoveryCode,
          'deviceId': ?deviceId,
          'pubkey': ?pubkey,
        }),
      ),
    );
    final result = AuthResult.fromJson(body, username);
    token = result.token.isEmpty ? null : result.token;
    return result;
  }

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) =>
      _authed(
        path,
        () => _client.post(
          Uri.parse('$baseUrl$path'),
          headers: _headers,
          body: jsonEncode(body),
        ),
      );

  Future<Map<String, dynamic>> _get(String path) => _authed(
    path,
    () => _client.get(Uri.parse('$baseUrl$path'), headers: _headers),
  );

  /// POST /api/auth/bundle — replace encrypted backup (signed in).
  Future<void> uploadBundle(String bundle) async {
    await _post('/auth/bundle', {'bundle': bundle});
  }

  Future<void> changePassword({
    required String currentPassword,
    required String newPassword,
    String? bundle,
  }) async {
    await _post('/auth/change-password', {
      'currentPassword': currentPassword,
      'newPassword': newPassword,
      'bundle': bundle,
    });
  }

  Future<void> setRecoveryCode(String recoveryCode, {String? bundle}) async {
    await _post('/auth/recovery-code', {
      'recoveryCode': recoveryCode,
      'bundle': bundle,
    });
  }

  /// Forgot step 1: username + recovery code -> encrypted bundle.
  Future<AuthResult> forgotBundle(String username, String recoveryCode) async {
    final body = await _post('/auth/forgot/bundle', {
      'username': username,
      'recoveryCode': recoveryCode,
    });
    return AuthResult.fromJson(body, username);
  }

  /// Forgot step 2: reset password, revoke all sessions.
  Future<AuthResult> forgotReset({
    required String username,
    required String recoveryCode,
    required String newPassword,
    String? bundle,
    String? deviceId,
    String? pubkey,
  }) async {
    final body = await _post('/auth/forgot', {
      'username': username,
      'recoveryCode': recoveryCode,
      'newPassword': newPassword,
      'bundle': ?bundle,
      'deviceId': ?deviceId,
      'pubkey': ?pubkey,
    });
    final result = AuthResult.fromJson(body, username);
    token = result.token.isEmpty ? null : result.token;
    return result;
  }

  Future<void> logout() async {
    try {
      await _json(
        _client.post(
          Uri.parse('$baseUrl/auth/logout'),
          headers: _headers,
          body: '{}',
        ),
      );
    } finally {
      token = null;
    }
  }

  /// GET /api/people/search?q= — name/@username/code, public fields only.
  Future<List<Person>> searchPeople(String query) async {
    final q = query.trim();
    // Search-only discovery: minimum 3 chars (after @),
    // never a browsable list; server caps at 10 too.
    if (q.replaceFirst(RegExp(r'^@'), '').length < 3) {
      return const [];
    }
    final body = await _json(
      _client.get(
        Uri.parse('$baseUrl/people/search').replace(queryParameters: {'q': q}),
        headers: _headers,
      ),
    );
    final people = body['people'];
    if (people is! List) return const [];
    return people
        .whereType<Map<String, dynamic>>()
        .map(Person.fromJson)
        .where((p) => p.pubkey.isNotEmpty)
        .take(10)
        .toList();
  }

  /// GET /api/usernames/check?u= — availability. Null = unknown
  /// (offline/503): never shown as available (PWA rule).
  Future<bool?> usernameAvailable(String username) async {
    try {
      final body = await _json(
        _client.get(
          Uri.parse(
            '$baseUrl/usernames/check',
          ).replace(queryParameters: {'u': username}),
          headers: _headers,
        ),
      );
      return body['available'] as bool?;
    } on ApiException {
      return null;
    }
  }

  /// POST /api/usernames/claim|change with signed Nostr proof.
  Future<void> claimUsername({
    required String username,
    required Map<String, dynamic> proof,
    required bool change,
  }) async {
    await _post(change ? '/usernames/change' : '/usernames/claim', {
      'username': username,
      'proof': proof,
    });
  }

  /// POST /api/messages — publish one signed envelope to a room.
  /// Server verifies BIP340 signature + room binding, stores it,
  /// queues push. Idempotent per message id. Returns row id.
  Future<int> publishMessage({
    required String room,
    required Map<String, dynamic> event,
    String? deviceId,
    Map<String, dynamic>? pushPreview,
  }) async {
    final body = await _json(
      _client.post(
        Uri.parse('$baseUrl/messages'),
        headers: _headers,
        body: jsonEncode({
          'room': room,
          'event': event,
          'deviceId': ?deviceId,
          'pushPreview': ?pushPreview,
        }),
      ),
    );
    if (body['ok'] != true) throw ApiException('Publish was not accepted.');
    return (body['id'] as num?)?.toInt() ?? 0;
  }

  /// GET /api/messages?room=&since=&limit=&pub= — cursor pull.
  /// Returns (events, nextCursor). Events are raw signed envelopes.
  Future<(List<Map<String, dynamic>>, int)> pullMessages({
    required String room,
    required int since,
    int limit = 100,
    String? pubkey,
  }) async {
    final body = await _json(
      _client.get(
        Uri.parse('$baseUrl/messages').replace(
          queryParameters: {
            'room': room,
            'since': '$since',
            'limit': '${limit.clamp(1, 100)}',
            'pub': ?pubkey,
          },
        ),
        headers: _headers,
      ),
    );
    final messages = body['messages'];
    final events = messages is List
        ? messages.whereType<Map<String, dynamic>>().toList()
        : <Map<String, dynamic>>[];
    // Cursor only moves forward; duplicate envelopes in one page
    // (server+relay overlap) collapse before ingest.
    final next = advanceCursor(since, (body['next'] as num?)?.toInt());
    final deduped = dedupeById(
      events,
      (e) => '${e['id'] ?? ''}',
    ).where((e) => (e['id'] as String?)?.isNotEmpty ?? false).toList();
    return (deduped, next);
  }

  /// GET /api/groups/meta?room= — public invite preview
  /// (name/logo only). Null when the group never published one
  /// (404) — the join screen then relies on the retained MQTT
  /// meta, or says the group could not be found.
  Future<({String name, String logo, int? memberCount})?> groupPreview(
    String room,
  ) async {
    try {
      final body = await _json(
        _client.get(
          Uri.parse(
            '$baseUrl/groups/meta',
          ).replace(queryParameters: {'room': room}),
          headers: _headers,
        ),
      );
      if (body['ok'] != true) return null;
      final name = GroupMetaProtocol.cleanName(body['name']);
      final logo = GroupMetaProtocol.validLogo(body['logo']) ?? '';
      if (name.isEmpty) return null;
      final count = (body['memberCount'] as num?)?.toInt();
      return (name: name, logo: logo, memberCount: count?.clamp(0, 5000));
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// POST /api/groups/meta — publish the share-preview name/logo.
  /// [proof] is the signed groupmeta event binding room + name +
  /// sha256(logo); the server refuses unsigned writes. Best
  /// effort: callers ignore failures (preview falls back).
  Future<bool> publishGroupPreview({
    required String room,
    required String name,
    required String logo,
    required Map<String, dynamic> proof,
  }) async {
    try {
      final body = await _json(
        _client.post(
          Uri.parse('$baseUrl/groups/meta'),
          headers: _headers,
          body: jsonEncode({
            'room': room,
            'name': name,
            'logo': logo,
            'proof': proof,
          }),
        ),
      );
      return body['ok'] == true;
    } on ApiException {
      return false;
    }
  }

  // ---- auth phase 2 (/auth/v2/*, staged server module) ----
  // All bodies are JSON; bearer access token in the header.
  // Refresh tokens rotate: every refresh returns a NEW refresh
  // token and invalidates the old one (reuse revokes the family).

  Future<Map<String, dynamic>> postJson(
    String path,
    Map<String, dynamic> body,
  ) => _post(path, body);

  Future<Map<String, dynamic>> getJson(String path) => _get(path);

  AuthResult _authResult(Map<String, dynamic> body, String fallback) {
    final result = AuthResult.fromJson(body, fallback);
    if (result.token.isNotEmpty) token = result.token;
    return result;
  }

  /// Realtime availability. Username: explicit + suggestions.
  /// Email: format only — the server never confirms whether an
  /// email is registered (anti-enumeration, docs/AUTH.md).
  Future<
    ({
      bool? usernameAvailable,
      String? usernameReason,
      List<String> suggestions,
      bool? emailFormatValid,
    })
  >
  checkAvailability({String? username, String? email}) async {
    final body = await _post('/auth/v2/availability', {
      'username': ?username,
      'email': ?email,
    });
    final sugg = body['suggestions'];
    return (
      usernameAvailable: body['usernameAvailable'] as bool?,
      usernameReason: body['usernameReason'] as String?,
      suggestions: sugg is List
          ? sugg.whereType<String>().toList()
          : const <String>[],
      emailFormatValid: body['emailFormatValid'] as bool?,
    );
  }

  Future<AuthResult> registerV2({
    required String username,
    required String email,
    required String password,
    String? bundle,
    String? recoveryCode,
    String? deviceId,
    String? deviceLabel,
    String? pubkey,
  }) async => _authResult(
    await _post('/auth/v2/register', {
      'username': username,
      'email': email,
      'password': password,
      'bundle': ?bundle,
      'recoveryCode': ?recoveryCode,
      'deviceId': ?deviceId,
      'deviceLabel': ?deviceLabel,
      'platform': 'android',
      'pubkey': ?pubkey,
    }),
    username,
  );

  /// Identifier is a username OR an email.
  Future<AuthResult> loginV2(
    String identifier,
    String password, {
    String? deviceId,
    String? deviceLabel,
    String? pubkey,
  }) async => _authResult(
    await _post('/auth/v2/login', {
      'identifier': identifier,
      'password': password,
      'deviceId': ?deviceId,
      'deviceLabel': ?deviceLabel,
      'platform': 'android',
      'pubkey': ?pubkey,
    }),
    identifier,
  );

  /// Google ID token -> server JWKS verification. [username] is
  /// only needed the first time (server replies needsUsername).
  Future<AuthResult> googleLogin(
    String idToken, {
    String? username,
    String? bundle,
    String? deviceId,
    String? deviceLabel,
    String? pubkey,
  }) async => _authResult(
    await _post('/auth/v2/google', {
      'idToken': idToken,
      'username': ?username,
      'bundle': ?bundle,
      'deviceId': ?deviceId,
      'deviceLabel': ?deviceLabel,
      'platform': 'android',
      'pubkey': ?pubkey,
    }),
    username ?? '',
  );

  Future<AuthResult> refreshSession(String refreshToken) async => _authResult(
    await _post('/auth/v2/refresh', {'refreshToken': refreshToken}),
    '',
  );

  Future<List<AuthSession>> listSessions() async {
    final body = await getJson('/auth/v2/sessions');
    final list = body['sessions'];
    return list is List
        ? list
              .whereType<Map<String, dynamic>>()
              .map(AuthSession.fromJson)
              .toList()
        : const [];
  }

  Future<void> logoutOtherSessions() async {
    await _post('/auth/v2/sessions/logout-others', {});
  }

  Future<void> revokeSession(int id) async {
    await _post('/auth/v2/sessions/revoke', {'sessionId': id});
  }

  /// Verify email by 6-digit code (link token uses the same route
  /// with {'token': ...} from the web landing page).
  Future<void> verifyEmail({String? code, String? token}) async {
    await _post('/auth/v2/email/verify', {'code': ?code, 'token': ?token});
  }

  /// Generic response either way; 60 s server cooldown.
  Future<void> resendVerification(String email) async {
    await _post('/auth/v2/email/resend', {'email': email});
  }

  /// Generic response either way (anti-enumeration). Emails a
  /// 15-minute link + 6-digit code when the account exists.
  Future<void> forgotPasswordEmail(String identifier) async {
    await _post('/auth/v2/forgot-password', {'identifier': identifier});
  }

  Future<AuthResult> resetPasswordEmail({
    String? token,
    String? email,
    String? identifier,
    String? code,
    required String newPassword,
    String? deviceId,
    String? deviceLabel,
  }) async => _authResult(
    await _post('/auth/v2/reset-password', {
      'token': ?token,
      'email': ?email,
      'identifier': ?identifier,
      'code': ?code,
      'newPassword': newPassword,
      'deviceId': ?deviceId,
      'deviceLabel': ?deviceLabel,
      'platform': 'android',
    }),
    '',
  );

  /// Generic response either way; emails the username if found.
  Future<void> forgotUsername(String email) async {
    await _post('/auth/v2/forgot-username', {'email': email});
  }

  /// Returns the server message; throws on cooldown (429) so
  /// the UI never claims a code was sent when it was not.
  Future<String?> changeEmail(String newEmail, String currentPassword) async {
    final body = await _post('/auth/v2/change-email', {
      'newEmail': newEmail,
      'currentPassword': currentPassword,
    });
    return body['message'] as String?;
  }

  /// Returns the confirmed new email from the server.
  Future<String?> confirmEmailChange(String code) async {
    final body = await _post('/auth/v2/change-email/confirm', {'code': code});
    return body['email'] as String?;
  }

  Future<void> logoutV2() async {
    try {
      await _post('/auth/v2/logout', {});
    } finally {
      token = null;
      tokenExpiresAtMs = null;
    }
  }

  /// GET /auth/v2/bundle — fetch the opaque backup with the
  /// access token (no password re-login for sync pulls).
  Future<String?> fetchBundle() async {
    final body = await _get('/auth/v2/bundle');
    final bundle = body['bundle'];
    return bundle is String && bundle.isNotEmpty ? bundle : null;
  }

  /// POST /auth/v2/bundle — also activates a pending Google
  /// wrap server-side when the envelope carries one (two-phase).
  Future<void> uploadBundleV2(String bundle) async {
    await _post('/auth/v2/bundle', {'bundle': bundle});
  }

  Future<void> changePasswordV2({
    required String currentPassword,
    required String newPassword,
    String? bundle,
  }) async {
    await _post('/auth/v2/change-password', {
      'currentPassword': currentPassword,
      'newPassword': newPassword,
      'bundle': ?bundle,
    });
  }

  /// Directory publish (findable toggle). POST /directory with
  /// a signed proof when turning on, DELETE when turning off.
  /// Returns false when the server has no such route yet — the
  /// caller keeps an honest 'pending' state, never fake-live.
  Future<bool> publishDirectory({
    required bool findable,
    required Map<String, dynamic> proof,
    required Map<String, dynamic> profile,
  }) async {
    try {
      if (findable) {
        final body = await _post('/directory', {
          'proof': proof,
          'profile': profile,
          'findable': true,
        });
        return body['ok'] == true;
      }
      final body = await _authed(
        '/directory',
        () => _client.delete(
          Uri.parse('$baseUrl/directory'),
          headers: _headers,
          body: jsonEncode({'proof': proof}),
        ),
      );
      return body['ok'] == true;
    } on ApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) return false;
      rethrow;
    }
  }

  /// Opt-in Google recovery: server returns the pepper secret
  /// once, client wraps the bundle key under it locally and
  /// uploads the rewrapped envelope. See docs/AUTH.md.
  Future<String> enableGoogleWrap() async {
    final body = await _post('/auth/v2/google-wrap/enable', {});
    return (body['googleSecret'] as String?) ?? '';
  }

  Future<void> disableGoogleWrap() async {
    await _post('/auth/v2/google-wrap/disable', {});
  }

  Future<void> deactivateAccount(String currentPassword) async {
    await _post('/auth/v2/deactivate', {'currentPassword': currentPassword});
  }

  /// Starts the 7-day deletion grace period (sign-in cancels).
  Future<String?> scheduleDeletion(String currentPassword) async {
    final body = await _post('/auth/v2/delete', {
      'currentPassword': currentPassword,
    });
    return body['deleteAfter'] as String?;
  }

  /// Change @username: old handle aliases 30 days, 14-day
  /// cooldown (server-enforced, phase 5).
  Future<Map<String, dynamic>> changeUsername(String newUsername) =>
      _post('/auth/v2/username/change', {'newUsername': newUsername});

  /// Upload DP (square WebP data URL; 5/hour server limit).
  Future<void> uploadProfilePhoto(String? dataUrl) async {
    await _post('/auth/v2/profile/photo', {'photo': dataUrl});
  }

  Future<void> cancelDeletion() async {
    await _post('/auth/v2/delete/cancel', {});
  }

  /// Bug report -> ticket id; screenshot is base64 (<=2 MB,
  /// server sniffs the image type). Admin is emailed via queue.
  Future<String> submitBugReport({
    required String title,
    required String description,
    String? contactEmail,
    String? screenshotBase64,
    String? appVersion,
  }) async {
    final body = await _post('/support/bug-report', {
      'title': title,
      'description': description,
      'contactEmail': ?contactEmail,
      'screenshotBase64': ?screenshotBase64,
      'appVersion': ?appVersion,
      'platform': 'android',
    });
    final ticket = (body['ticketId'] as String?) ?? '';
    if (ticket.isEmpty) {
      throw ApiException(
        'The report was not accepted. Please try again later.',
      );
    }
    return ticket;
  }

  /// Register an FCM wake target for wake-up-only push.
  /// [targetKind] is `fid` (Firebase Installation ID from
  /// register()/onRegistered) or `token` (legacy registration
  /// token from getToken()/onTokenRefresh) — the server stores
  /// it and sends the wake with the matching HTTP v1 field.
  /// Sending an FID as a token was the closed-app wake bug.
  /// (POST /api/push/register-device). Carries the room
  /// interest + a signed proof binding pubkey/token/interest —
  /// never message content. Wake payloads are data-only {room}.
  /// The server result is surfaced whole: a registration whose
  /// proof was dropped (pubStored false) cannot wake for
  /// first-contact DMs, and diagnostics must say so instead of
  /// a bare "registered: yes".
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
    try {
      final body = await _json(
        _client.post(
          Uri.parse('$baseUrl/push/register-device'),
          headers: _headers,
          body: jsonEncode({
            'token': token,
            'targetKind': targetKind,
            'deviceId': deviceId,
            'platform': platform,
            'rooms': rooms,
            'muted': muted,
            'pub': ?pubkey,
            'proof': ?proof,
          }),
        ),
      );
      return PushRegistrationResult(
        ok: body['ok'] == true,
        rooms: (body['rooms'] as num?)?.toInt(),
        proofVerified: body['proofVerified'] == true,
        pubStored: body['pubStored'] == true,
        fcmConfigured: body['fcmConfigured'] == true,
        // Rooms refused at the 5,000 cap: server already
        // returns them; dropping them hid why a full group
        // never wakes this phone.
        fullRooms: body['fullRooms'] is List
            ? (body['fullRooms'] as List).whereType<String>().toList()
            : const [],
        targetKind: body['targetKind'] is String
            ? body['targetKind'] as String
            : null,
      );
    } catch (e) {
      return PushRegistrationResult(ok: false, error: '$e');
    }
  }

  /// POST /api/messages/batch — publish up to 50 envelopes in one
  /// request (staged server route, docs/server-hardening). Each
  /// item keeps its own idempotency key; per-item results mean a
  /// partial failure retries only the failed items. Falls back to
  /// sequential single publishes on an older server (404) — safe
  /// because publish is idempotent per (room, message id).
  Future<Map<String, bool>> publishBatch(
    List<
      ({
        String room,
        Map<String, dynamic> event,
        String messageId,
        String? deviceId,
        Map<String, dynamic>? pushPreview,
      })
    >
    items,
  ) async {
    final out = <String, bool>{};
    for (final chunk in chunked(items, 50)) {
      try {
        final body = await _json(
          _client.post(
            Uri.parse('$baseUrl/messages/batch'),
            headers: _headers,
            body: jsonEncode({
              'items': [
                for (final it in chunk)
                  {
                    'room': it.room,
                    'event': it.event,
                    'deviceId': ?it.deviceId,
                    'pushPreview': ?it.pushPreview,
                    'idempotencyKey': idempotencyKey(it.room, it.messageId),
                  },
              ],
            }),
          ),
        );
        final results = body['results'];
        if (results is List) {
          for (final r in results.whereType<Map<String, dynamic>>()) {
            final key = r['idempotencyKey'] as String?;
            if (key != null) out[key] = r['ok'] == true;
          }
        }
        for (final it in chunk) {
          out.putIfAbsent(idempotencyKey(it.room, it.messageId), () => false);
        }
      } on ApiException catch (e) {
        if (e.statusCode != 404 && e.statusCode != 405) rethrow;
        for (final it in chunk) {
          try {
            await publishMessage(
              room: it.room,
              event: it.event,
              deviceId: it.deviceId,
              pushPreview: it.pushPreview,
            );
            out[idempotencyKey(it.room, it.messageId)] = true;
          } catch (_) {
            out[idempotencyKey(it.room, it.messageId)] = false;
          }
        }
      }
    }
    return out;
  }

  /// POST /api/auth/refresh — rotate the session token before it
  /// expires (staged server route). Old token is revoked server
  /// side; on an older server this is a no-op (401 at expiry is
  /// then handled by re-login, never by extending locally).
  Future<bool> refreshAccessToken() async {
    if (token == null) return false;
    try {
      final body = await _post('/auth/refresh', const {});
      final next = body['token'] as String?;
      if (next == null || next.isEmpty) return false;
      token = next;
      return true;
    } on ApiException {
      return false;
    }
  }

  /// POST /api/messages/ack — delivery acknowledgement cursor
  /// (staged): lets the server trim push jobs / view-once rows
  /// for this device. Best-effort, idempotent, monotonic.
  Future<bool> ackMessages(String room, int upToCursor) async {
    try {
      final body = await _post('/messages/ack', {
        'room': room,
        'upTo': upToCursor,
      });
      return body['ok'] == true;
    } on ApiException {
      return false;
    }
  }

  /// Remove this device's FCM registration (notifications off /
  /// sign out). Token is the capability, like Web Push.
  Future<bool> unregisterPushToken(String token) async {
    try {
      await _json(
        _client.post(
          Uri.parse('$baseUrl/push/unregister-device'),
          headers: _headers,
          body: jsonEncode({'token': token}),
        ),
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  // ---- Device-first relay / explore / owner admin (phase 3) ----
  // Server is relay-only. ACK = "stored on my device, purge
  // your copy". Admin endpoints are owner-only and metadata
  // only: E2EE content is never readable server-side.

  Future<Map<String, dynamic>> _postWith(
    String path,
    Map<String, dynamic> body,
    Map<String, String> headers,
  ) => _json(
    _client.post(
      Uri.parse('$baseUrl$path'),
      headers: {..._headers, ...headers},
      body: jsonEncode(body),
    ),
  );

  /// POST /api/relay/ack — purge server copies now on device.
  Future<int> ackStored({
    required String room,
    required Iterable<String> messageIds,
    required String deviceId,
    String? pubkey,
    Map<String, dynamic>? proof,
  }) async {
    try {
      final body = await _post(
        '/relay/ack',
        ackPayload(
          room: room,
          messageIds: messageIds,
          deviceId: deviceId,
          pubkey: pubkey,
          proof: proof,
        ),
      );
      return (body['purged'] as num?)?.toInt() ?? 0;
    } on ApiException {
      return 0; // TTL backstop still purges; never block chat.
    }
  }

  /// POST /api/groups/ttl — group-admin relay TTL (24–72h).
  Future<bool> setGroupRelayTtl({
    required String room,
    required int hours,
    required Map<String, dynamic> proof,
  }) async {
    try {
      final body = await _post('/groups/ttl', {
        'room': room,
        'ttlHours': RelayTtl.clampGroupHours(hours),
        'proof': proof,
      });
      return body['ok'] == true;
    } on ApiException {
      return false;
    }
  }

  /// GET /api/explore?category=&q= — public groups only.
  /// Private groups are never listed. Monetization hooks come
  /// back OFF unless the owner enabled them server-side.
  Future<({List<ExploreGroup> groups, MonetizationHooks hooks})> exploreGroups({
    String category = 'all',
    String query = '',
  }) async {
    final body = await _json(
      _client.get(
        Uri.parse('$baseUrl/explore').replace(
          queryParameters: {
            if (category != 'all') 'category': category,
            if (query.trim().isNotEmpty) 'q': query.trim(),
          },
        ),
        headers: _headers,
      ),
    );
    final raw = body['groups'];
    final groups = raw is List
        ? raw
              .whereType<Map<String, dynamic>>()
              .map(ExploreGroup.fromJson)
              .where((g) => g.isPublic && g.room.isNotEmpty)
              .toList()
        : <ExploreGroup>[];
    return (
      groups: groups,
      hooks: MonetizationHooks.fromJson(
        body['monetization'] is Map<String, dynamic>
            ? body['monetization'] as Map<String, dynamic>
            : null,
      ),
    );
  }

  /// GET /api/invite/SLUG — preview before joining.
  Future<ExploreGroup?> invitePreview(String slug) async {
    if (!isValidInviteSlug(slug)) return null;
    try {
      final body = await _json(
        _client.get(Uri.parse('$baseUrl/invite/$slug'), headers: _headers),
      );
      if (body['ok'] != true || body['group'] is! Map<String, dynamic>) {
        return null;
      }
      return ExploreGroup.fromJson(body['group'] as Map<String, dynamic>);
    } on ApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// POST /api/reports — metadata-only report (room/pubkey/
  /// reason). Message content is never sent with a report.
  Future<bool> reportContent({
    required String room,
    String? reportedPubkey,
    required String reason,
    required String reporterPubkey,
  }) async {
    try {
      final body = await _post('/reports', {
        'room': room,
        'reportedPubkey': ?reportedPubkey,
        'reason': reason,
        'reporterPubkey': reporterPubkey,
      });
      return body['ok'] == true;
    } on ApiException {
      return false;
    }
  }

  // Owner (Super Admin) — token held in memory by the screen
  // only, never persisted. Password is checked server-side
  // against a hash in server config; no credential in the app.

  Future<String> ownerLogin(String password) async {
    final body = await _post('/admin/login', {'password': password});
    final token = (body['token'] as String?) ?? '';
    if (token.isEmpty) throw ApiException('Owner sign-in failed.');
    return token;
  }

  Future<OwnerAdminStats> ownerStats(String ownerToken) async {
    final body = await _json(
      _client.get(
        Uri.parse('$baseUrl/admin/stats'),
        headers: {..._headers, 'Authorization': 'Bearer $ownerToken'},
      ),
    );
    return OwnerAdminStats.fromJson(body);
  }

  /// Moderation / controls: verify|suspend|ban|unban group or
  /// pubkey, resolve report, set TTL, cleanup, broadcast.
  /// Metadata only — cannot read or decrypt E2EE content.
  Future<Map<String, dynamic>> ownerAction(
    String ownerToken,
    String action,
    Map<String, dynamic> payload,
  ) => _postWith(
    '/admin/action',
    {'action': action, ...payload},
    {'Authorization': 'Bearer $ownerToken'},
  );
}

/// Server answer to push/register-device (fcm.php xg_fcm_register).
class PushRegistrationResult {
  const PushRegistrationResult({
    required this.ok,
    this.rooms,
    this.proofVerified = false,
    this.pubStored = false,
    this.fcmConfigured = false,
    this.error,
    this.fullRooms = const [],
    this.targetKind,
  });
  final bool ok;
  final int? rooms;
  final bool proofVerified;
  final bool pubStored;
  final bool fcmConfigured;
  final String? error;
  final List<String> fullRooms;

  /// Kind the server stored (`fid`/`token`); null from an old
  /// server that does not echo it.
  final String? targetKind;
}
