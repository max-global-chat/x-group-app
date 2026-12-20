import 'dart:convert';

import 'package:flutter/services.dart';

import '../account_service.dart';
import '../api_client.dart';
import '../auth/auth_models.dart';
import '../auth/session_store.dart';

/// Phase 6 account/settings domain logic. Pure + unit-tested;
/// the screen (features/account) is a thin shell over this and
/// the existing auth wiring in AppState. Free auth only: no
/// phone number, no SMS anywhere in this module.

enum AccountKind { personal, business, creator }

extension AccountKindX on AccountKind {
  String get label => switch (this) {
    AccountKind.personal => 'Personal',
    AccountKind.business => 'Business',
    AccountKind.creator => 'Creator',
  };
  String get description => switch (this) {
    AccountKind.personal => 'Everyday chats with people you know.',
    AccountKind.business =>
      'For a shop or team. Shows a Business label on your '
          'profile so people know who they are talking to.',
    AccountKind.creator =>
      'For a public creator profile. Shows a Creator label '
          'on your profile.',
  };
  static AccountKind parse(Object? raw) => switch (raw) {
    'business' => AccountKind.business,
    'creator' => AccountKind.creator,
    _ => AccountKind.personal,
  };
}

/// On-device account preferences. Saved locally FIRST (they work
/// signed-out and offline); server sync is best-effort and its
/// outcome is reported honestly — a 404/405 from the staged
/// server module means "pending", never fake-synced.
class AccountPrefs {
  const AccountPrefs({
    this.securityNotifications = true,
    this.scamAlerts = true,
    this.kind = AccountKind.personal,
    this.serverSyncPending = false,
  });

  /// Alert (in-app + email when verified) on new sign-in,
  /// password/email/username change, new linked device.
  final bool securityNotifications;

  /// Warn about likely scams: first-contact links, identity-key
  /// changes, requests for codes/passwords/money.
  final bool scamAlerts;

  final AccountKind kind;

  /// True when the last server sync could not complete (server
  /// module not deployed yet, or offline). Local value stands.
  final bool serverSyncPending;

  AccountPrefs copyWith({
    bool? securityNotifications,
    bool? scamAlerts,
    AccountKind? kind,
    bool? serverSyncPending,
  }) => AccountPrefs(
    securityNotifications: securityNotifications ?? this.securityNotifications,
    scamAlerts: scamAlerts ?? this.scamAlerts,
    kind: kind ?? this.kind,
    serverSyncPending: serverSyncPending ?? this.serverSyncPending,
  );

  /// Business/creator are one kind field, not two booleans that
  /// can contradict: turning one on replaces the other, turning
  /// the active one off returns to personal.
  AccountPrefs toggleKind(AccountKind target, bool on) {
    if (!on) {
      return kind == target ? copyWith(kind: AccountKind.personal) : this;
    }
    return copyWith(kind: target);
  }

  Map<String, dynamic> toJson() => {
    'securityNotifications': securityNotifications,
    'scamAlerts': scamAlerts,
    'kind': kind.name,
    'serverSyncPending': serverSyncPending,
  };

  /// Wire shape for the server (no local-only flags).
  Map<String, dynamic> toServerJson() => {
    'securityNotifications': securityNotifications,
    'scamAlerts': scamAlerts,
    'accountKind': kind.name,
  };

  static AccountPrefs fromJson(Object? raw) {
    if (raw is! Map) return const AccountPrefs();
    return AccountPrefs(
      securityNotifications: raw['securityNotifications'] != false,
      scamAlerts: raw['scamAlerts'] != false,
      kind: AccountKindX.parse(raw['kind'] ?? raw['accountKind']),
      serverSyncPending: raw['serverSyncPending'] == true,
    );
  }

  String encode() => jsonEncode(toJson());

  static AccountPrefs decode(String? raw) {
    if (raw == null || raw.isEmpty) return const AccountPrefs();
    try {
      return fromJson(jsonDecode(raw));
    } catch (_) {
      return const AccountPrefs();
    }
  }
}

typedef SettingGetter = Future<String?> Function(String key);
typedef SettingSetter = Future<void> Function(String key, String? value);

class AccountPrefsStore {
  AccountPrefsStore({required this.get, required this.set});
  final SettingGetter get;
  final SettingSetter set;
  static const key = 'p6_account_prefs_v1';

  Future<AccountPrefs> load() async => AccountPrefs.decode(await get(key));

  Future<void> save(AccountPrefs prefs) => set(key, prefs.encode());

  /// Persist locally, then try the server when signed in.
  /// Returns the prefs as stored (with the honest pending flag).
  Future<AccountPrefs> saveAndSync(
    AccountPrefs prefs, {
    required ApiClient api,
    required bool signedIn,
  }) async {
    if (!signedIn) {
      final local = prefs.copyWith(serverSyncPending: false);
      await save(local);
      return local;
    }
    var pending = false;
    try {
      await api.postJson('/auth/v2/preferences', prefs.toServerJson());
    } on ApiException catch (e) {
      // Staged server module not deployed (404/405) or offline:
      // keep the local value, mark sync pending, never claim
      // the server has it.
      pending = true;
      if (e.statusCode != null &&
          e.statusCode != 404 &&
          e.statusCode != 405 &&
          e.statusCode != 401) {
        // Still local-first: the toggle the user just flipped
        // must not silently revert.
      }
    } catch (_) {
      pending = true;
    }
    final stored = prefs.copyWith(serverSyncPending: pending);
    await save(stored);
    return stored;
  }
}

/// ---- Passkeys: platform capability, honestly reported ----
///
/// A passkey needs BOTH a platform credential manager AND a
/// WebAuthn relying-party server (challenge issue/verify,
/// credential storage). The X Group server module for that is
/// not deployed, so enrolment is never offered as working:
/// [canEnrol] is true only when the platform reports support
/// AND the server probe confirms the endpoints exist.
enum PasskeyState {
  /// Platform cannot do passkeys (old OS / no credential
  /// manager / no secure screen lock).
  unsupported,

  /// Platform could, but the server side is not deployed yet.
  serverPending,

  /// Both sides ready.
  ready,

  /// Capability could not be determined (channel missing).
  unknown,
}

class PasskeyCapability {
  const PasskeyCapability({
    required this.state,
    required this.platform,
    this.osVersion,
    this.credentialManager = false,
    this.secureLock = false,
    this.registeredCount,
  });

  final PasskeyState state;
  final String platform;
  final String? osVersion;
  final bool credentialManager;
  final bool secureLock;

  /// Server-reported registered passkeys; null = server did
  /// not answer (pending), never shown as 0-as-fact.
  final int? registeredCount;

  bool get canEnrol => state == PasskeyState.ready;

  String get headline => switch (state) {
    PasskeyState.ready => 'Passkeys available',
    PasskeyState.serverPending => 'This phone supports passkeys',
    PasskeyState.unsupported => 'Passkeys not available on this phone',
    PasskeyState.unknown => 'Passkey support unknown on this phone',
  };

  String get detail => switch (state) {
    PasskeyState.ready =>
      registeredCount == null
          ? 'Sign in with fingerprint, face or screen lock — '
                'no password to type or phish.'
          : '$registeredCount passkey(s) registered for this '
                'account.',
    PasskeyState.serverPending =>
      'Your phone can create passkeys, but X Group server '
          'support is not switched on yet, so there is nothing '
          'to enrol today. Password + recovery code and Google '
          'sign-in keep working; no SMS is ever needed.',
    PasskeyState.unsupported =>
      'Passkeys need a newer system credential manager and a '
          'secure screen lock. Password + recovery code and '
          'Google sign-in keep working; no SMS is ever needed.',
    PasskeyState.unknown =>
      'We could not check this phone\'s credential manager. '
          'Password + recovery code and Google sign-in keep '
          'working; no SMS is ever needed.',
  };

  /// Parse the platform-channel reply. [serverReady] comes from
  /// the server probe, never assumed.
  factory PasskeyCapability.fromPlatform(
    Map<dynamic, dynamic>? raw, {
    required bool serverReady,
    int? registeredCount,
  }) {
    if (raw == null) {
      return const PasskeyCapability(
        state: PasskeyState.unknown,
        platform: 'unknown',
      );
    }
    final platform = (raw['platform'] as String?) ?? 'unknown';
    final os = raw['osVersion']?.toString();
    final cm = raw['credentialManager'] == true;
    final lock = raw['secureLock'] == true;
    final state = (!cm || !lock)
        ? PasskeyState.unsupported
        : serverReady
        ? PasskeyState.ready
        : PasskeyState.serverPending;
    return PasskeyCapability(
      state: state,
      platform: platform,
      osVersion: os,
      credentialManager: cm,
      secureLock: lock,
      registeredCount: registeredCount,
    );
  }
}

class PasskeyProbe {
  PasskeyProbe({MethodChannel? channel, required this.api})
    : _channel = channel ?? const MethodChannel('dev.xgroup.app/passkeys');
  final MethodChannel _channel;
  final ApiClient api;

  /// Platform probe + server probe. Either failing degrades
  /// honestly (unknown / serverPending), never to fake-ready.
  Future<PasskeyCapability> probe({required bool signedIn}) async {
    Map<dynamic, dynamic>? raw;
    try {
      raw = await _channel.invokeMapMethod<dynamic, dynamic>('capability');
    } on MissingPluginException {
      raw = null;
    } on PlatformException {
      raw = null;
    }
    var serverReady = false;
    int? count;
    if (signedIn) {
      try {
        final body = await api.getJson('/auth/v2/passkeys');
        // Ready only when the server explicitly enables
        // enrolment — a list endpoint alone must not unlock an
        // enrol button this build cannot complete.
        serverReady = body['enrolmentEnabled'] == true;
        final list = body['passkeys'];
        if (list is List) count = list.length;
      } catch (_) {
        serverReady = false; // 404 = staged module not deployed
      }
    }
    return PasskeyCapability.fromPlatform(
      raw,
      serverReady: serverReady,
      registeredCount: count,
    );
  }
}

/// ---- Linked devices (sessions) presentation ----

enum LinkedDevicesState { ready, serverPending, signedOut, error }

class LinkedDevices {
  const LinkedDevices({
    required this.state,
    this.sessions = const [],
    this.message,
  });
  final LinkedDevicesState state;
  final List<AuthSession> sessions;
  final String? message;

  List<AuthSession> get others =>
      sessions.where((s) => !s.current).toList(growable: false);
  bool get hasOthers => others.isNotEmpty;

  /// Current device first, then most-recently-active.
  static List<AuthSession> sorted(List<AuthSession> input) {
    final out = [...input];
    out.sort((a, b) {
      if (a.current != b.current) return a.current ? -1 : 1;
      final at = a.lastSeenAt?.millisecondsSinceEpoch ?? 0;
      final bt = b.lastSeenAt?.millisecondsSinceEpoch ?? 0;
      return bt.compareTo(at);
    });
    return out;
  }

  /// Classify a list-sessions failure. 404/405 = the staged
  /// server module is not deployed: say so, show no invented
  /// device list, and keep "log out others" unavailable rather
  /// than pretending it worked.
  static LinkedDevices fromError(Object e) {
    if (e is ApiException && (e.statusCode == 404 || e.statusCode == 405)) {
      return const LinkedDevices(
        state: LinkedDevicesState.serverPending,
        message:
            'Linked devices will appear once the server update '
            'is deployed. Until then this list cannot be shown '
            'and other devices cannot be signed out from here — '
            'changing your password signs out other devices.',
      );
    }
    if (e is ApiException && e.statusCode == 401) {
      return const LinkedDevices(
        state: LinkedDevicesState.signedOut,
        message: 'Sign in to see linked devices.',
      );
    }
    return LinkedDevices(
      state: LinkedDevicesState.error,
      message: e is ApiException
          ? e.message
          : 'Could not load linked devices. Check your '
                'connection and try again.',
    );
  }
}

/// ---- Username reserve / edit state ----

enum UsernameReserveState { none, reserved, pending, taken, invalid }

extension UsernameReserveX on UsernameReserveState {
  String get label => switch (this) {
    UsernameReserveState.none => 'No @username yet',
    UsernameReserveState.reserved => 'Reserved for you',
    UsernameReserveState.pending =>
      'Saved on this phone — reserving when online',
    UsernameReserveState.taken => 'Taken — pick another name',
    UsernameReserveState.invalid => 'Saved as a draft — fix it to reserve it',
  };
}

/// Map AppState's usernameStatus (+ validity) to the reserve
/// state the profile screen shows. A pending name is NOT
/// claimed as reserved until the server confirms it.
UsernameReserveState usernameReserveState({
  required String status,
  required String? effectiveUsername,
}) {
  if (effectiveUsername == null || effectiveUsername.isEmpty) {
    return UsernameReserveState.none;
  }
  if (Usernames.validate(effectiveUsername) != null) {
    return UsernameReserveState.invalid;
  }
  return switch (status) {
    'saved' => UsernameReserveState.reserved,
    'taken' => UsernameReserveState.taken,
    'pending' => UsernameReserveState.pending,
    _ => UsernameReserveState.pending,
  };
}

/// ---- Change identifier (username or email; never phone) ----

enum IdentifierKind { username, email }

class IdentifierChange {
  const IdentifierChange({required this.kind, required this.value, this.error});
  final IdentifierKind kind;
  final String value;
  final String? error;
  bool get valid => error == null;

  String get warning => switch (kind) {
    IdentifierKind.username =>
      'Your old @username keeps working as an alias for 30 '
          'days, then anyone can claim it. You can change once '
          'every 14 days. Chats and encryption do not change.',
    IdentifierKind.email =>
      'We email a 6-digit code to the new address; your email '
          'changes only after you enter it. No phone number or '
          'SMS is involved.',
  };

  static IdentifierChange parse(String raw) {
    final text = raw.trim();
    if (text.contains('@') && !text.startsWith('@')) {
      final email = EmailAddress.normalize(text);
      return IdentifierChange(
        kind: IdentifierKind.email,
        value: email,
        error: EmailAddress.isValid(email)
            ? null
            : 'That email address does not look right.',
      );
    }
    final username = Usernames.normalize(text);
    final reason = Usernames.validate(username);
    return IdentifierChange(
      kind: IdentifierKind.username,
      value: username,
      error: switch (reason) {
        null => null,
        'reserved' => 'That username is reserved.',
        'too_short' => 'Username needs at least 3 characters.',
        'too_long' => 'Username can be at most 20 characters.',
        _ => 'Use lowercase letters, digits, dots and underscores.',
      },
    );
  }
}

/// ---- Scam-alert policy (pure; chat wiring is a later slice) ----

class ScamAlertPolicy {
  const ScamAlertPolicy({required this.enabled});
  final bool enabled;

  /// Warnings for an incoming DM context. Empty when alerts are
  /// off or nothing looks off. Never blocks the chat — it only
  /// warns, and always tells the user the one rule that stops
  /// most account theft: never share codes.
  List<String> warnings({
    required bool firstContact,
    required bool identityChanged,
    required String body,
  }) {
    if (!enabled) return const [];
    final out = <String>[];
    final text = body.toLowerCase();
    final asksForCode =
        RegExp(
          r'\b(otp|verification code|recovery code|password|pin)\b',
        ).hasMatch(text) &&
        RegExp(r'\b(send|share|give|tell|enter)\b').hasMatch(text);
    final asksForMoney = RegExp(
      r'\b(send money|pay now|gift card|upi|bank transfer|urgent payment)\b',
    ).hasMatch(text);
    final hasLink = RegExp(r'https?://|www\.').hasMatch(text);
    if (identityChanged) {
      out.add(
        'This contact\'s security key changed. It can happen '
        'with a new phone — verify through another channel '
        'before trusting requests.',
      );
    }
    if (asksForCode) {
      out.add(
        'Never share a verification code, recovery code or '
        'password. X Group staff will never ask for one.',
      );
    }
    if (asksForMoney) {
      out.add(
        'Money requests are a common scam. Verify the person '
        'through another channel before paying anything.',
      );
    }
    if (firstContact && hasLink) {
      out.add(
        'First message from this person contains a link. '
        'Check where it leads before opening it.',
      );
    }
    return out;
  }
}

/// ---- Request account info / export ----
///
/// The on-device export is built locally from data already on
/// the phone and NEVER contains secrets: no tokens, passwords,
/// recovery codes, private keys, or photo payloads. The
/// server-held copy (account record, session metadata) is
/// requested from the server; until that module deploys the
/// request reports pending instead of fabricating a file.
abstract final class AccountInfoExport {
  static const formatVersion = 1;

  static Map<String, dynamic> build({
    required DateTime generatedAt,
    required String displayName,
    String? username,
    String? code,
    String? bio,
    String? accountUsername,
    String? accountEmail,
    bool? emailVerified,
    bool? hasPassword,
    bool? hasRecoveryCode,
    required AccountPrefs prefs,
    required List<({String title, String kind, int unread, bool muted})> chats,
    required bool twoStepEnabled,
    required bool appLockEnabled,
    String? serverRequestStatus,
  }) {
    return {
      'format': 'x-group-account-info',
      'formatVersion': formatVersion,
      'generatedAt': generatedAt.toUtc().toIso8601String(),
      'note':
          'Built on your phone from data stored on it. Message '
          'contents are end-to-end encrypted and are not in '
          'this file; export a chat from inside that chat. '
          'No passwords, codes, tokens or keys are included.',
      'profile': {
        'displayName': displayName,
        'username': username,
        'code': code,
        'bio': bio,
        'accountKind': prefs.kind.name,
      },
      'account': {
        'signedIn': accountUsername != null,
        'username': accountUsername,
        'email': accountEmail,
        'emailVerified': emailVerified,
        'hasPassword': hasPassword,
        'hasRecoveryCode': hasRecoveryCode,
        'serverInfoRequest': serverRequestStatus ?? 'not-requested',
      },
      'security': {
        'twoStepVerification': twoStepEnabled,
        'appLock': appLockEnabled,
        'securityNotifications': prefs.securityNotifications,
        'scamAlerts': prefs.scamAlerts,
      },
      'chatsOnThisPhone': [
        for (final c in chats)
          {
            'title': c.title,
            'kind': c.kind,
            'unread': c.unread,
            'muted': c.muted,
          },
      ],
    };
  }

  static String encode(Map<String, dynamic> info) =>
      const JsonEncoder.withIndent('  ').convert(info);

  static String fileName(DateTime at) {
    final d = at.toUtc();
    String two(int v) => v.toString().padLeft(2, '0');
    return 'x-group-account-info-'
        '${d.year}${two(d.month)}${two(d.day)}.json';
  }

  /// Defence-in-depth for anything merged in later: strip keys
  /// that must never leave the phone, at any depth.
  static Object? redact(Object? value) {
    const banned = {
      'password',
      'token',
      'refreshtoken',
      'accesstoken',
      'recoverycode',
      'secret',
      'privatekey',
      'bundle',
      'photo',
    };
    if (value is Map) {
      return {
        for (final e in value.entries)
          if (!banned.contains('${e.key}'.toLowerCase().replaceAll('_', '')))
            '${e.key}': redact(e.value),
      };
    }
    if (value is List) return [for (final v in value) redact(v)];
    return value;
  }
}

/// Server-held info request outcome.
enum InfoRequestState { accepted, serverPending, signedOut, error }

class InfoRequestResult {
  const InfoRequestResult(this.state, this.message);
  final InfoRequestState state;
  final String message;
}

Future<InfoRequestResult> requestServerAccountInfo(
  ApiClient api, {
  required bool signedIn,
}) async {
  if (!signedIn) {
    return const InfoRequestResult(
      InfoRequestState.signedOut,
      'Sign in to request the server-held copy of your account '
      'info. The on-phone export below works without an account.',
    );
  }
  try {
    final body = await api.postJson('/auth/v2/account/info-export', {});
    final msg = body['message'] as String?;
    return InfoRequestResult(
      InfoRequestState.accepted,
      msg ??
          'Request accepted. We will email your account info '
              'to your verified email.',
    );
  } on ApiException catch (e) {
    if (e.statusCode == 404 || e.statusCode == 405) {
      return const InfoRequestResult(
        InfoRequestState.serverPending,
        'The server copy request is not switched on yet. '
        'Nothing was requested — use the on-phone export below, '
        'which contains your profile, account and chat list.',
      );
    }
    return InfoRequestResult(InfoRequestState.error, e.message);
  } catch (_) {
    return const InfoRequestResult(
      InfoRequestState.error,
      'Could not send the request. Check your connection and '
      'try again — nothing was requested.',
    );
  }
}
