import '../account_service.dart';

/// Pure, unit-tested auth helpers (phase 2). No I/O, no secrets:
/// validation, strength, suggestions, friendly errors, cooldown /
/// lockout maths, invite links, FAQ + bug-report validation.

abstract final class EmailAddress {
  static String normalize(String raw) => raw.trim().toLowerCase();

  /// Pragmatic format check (server is authoritative). Deliberately
  /// not RFC-complete; rejects spaces, missing/extra @, dotless or
  /// dot-edge domains and over-long input.
  static bool isValid(String raw) {
    final e = normalize(raw);
    if (e.length < 5 || e.length > 254) return false;
    final parts = e.split('@');
    if (parts.length != 2) return false;
    final local = parts[0], domain = parts[1];
    if (local.isEmpty || local.length > 64) return false;
    if (!RegExp(r"^[a-z0-9.!#$%&'*+/=?^_`{|}~-]+$").hasMatch(local)) {
      return false;
    }
    if (local.startsWith('.') || local.endsWith('.') || local.contains('..')) {
      return false;
    }
    if (!domain.contains('.') ||
        domain.startsWith('.') ||
        domain.endsWith('.') ||
        domain.contains('..')) {
      return false;
    }
    final labels = domain.split('.');
    if (labels.any(
      (l) =>
          l.isEmpty ||
          l.length > 63 ||
          !RegExp(r'^[a-z0-9-]+$').hasMatch(l) ||
          l.startsWith('-') ||
          l.endsWith('-'),
    )) {
      return false;
    }
    return labels.last.length >= 2;
  }

  static bool looksLikeEmail(String raw) => raw.contains('@');
}

enum PasswordStrength { empty, weak, fair, good, strong }

class PasswordAssessment {
  const PasswordAssessment(this.strength, this.score, this.hints);
  final PasswordStrength strength;

  /// 0..4 for the meter.
  final int score;
  final List<String> hints;
  String get label => switch (strength) {
    PasswordStrength.empty => '',
    PasswordStrength.weak => 'Weak',
    PasswordStrength.fair => 'Fair',
    PasswordStrength.good => 'Good',
    PasswordStrength.strong => 'Strong',
  };

  /// Minimum accepted by client + server.
  bool get acceptable => score >= 2;
}

abstract final class Passwords {
  static const minLength = 8;
  static const _common = {
    'password',
    'password1',
    '12345678',
    'qwerty123',
    'letmein1',
    'xgroup123',
    'iloveyou',
    'admin123',
  };

  static PasswordAssessment assess(String password, {String? username}) {
    if (password.isEmpty) {
      return const PasswordAssessment(PasswordStrength.empty, 0, []);
    }
    final hints = <String>[];
    var score = 0;
    if (password.length >= minLength) {
      score++;
    } else {
      hints.add('Use at least $minLength characters.');
    }
    if (password.length >= 12) score++;
    final classes = [
      RegExp(r'[a-z]').hasMatch(password),
      RegExp(r'[A-Z]').hasMatch(password),
      RegExp(r'[0-9]').hasMatch(password),
      RegExp(r'[^A-Za-z0-9]').hasMatch(password),
    ].where((c) => c).length;
    if (classes >= 3) {
      score++;
    } else {
      hints.add('Mix letters, numbers and a symbol.');
    }
    if (classes == 4 && password.length >= 10) score++;
    if (_common.contains(password.toLowerCase()) ||
        (username != null &&
            username.isNotEmpty &&
            password.toLowerCase().contains(username.toLowerCase()))) {
      score = score > 1 ? 1 : score;
      hints.add('Avoid common passwords and your username.');
    }
    if (RegExp(r'(.)\1{3,}').hasMatch(password)) {
      score = score > 1 ? score - 1 : score;
      hints.add('Avoid repeating the same character.');
    }
    score = score.clamp(0, 4);
    final strength = switch (score) {
      0 || 1 => PasswordStrength.weak,
      2 => PasswordStrength.fair,
      3 => PasswordStrength.good,
      _ => PasswordStrength.strong,
    };
    return PasswordAssessment(strength, score, hints);
  }
}

abstract final class UsernameSuggestions {
  /// Deterministic, valid, non-reserved suggestions for a taken /
  /// invalid name. Server re-checks availability of each chip.
  static List<String> forName(String raw, {int count = 4}) {
    var base = Usernames.normalize(raw).replaceAll(RegExp(r'[^a-z0-9._]'), '');
    base = base.replaceAll(RegExp(r'^\.+|\.+$'), '').replaceAll('..', '.');
    if (base.length < 3) base = '${base}xg'.padRight(3, 'x');
    if (base.length > 14) base = base.substring(0, 14);
    final candidates = <String>[
      '${base}_xg',
      '$base.chat',
      'its.$base',
      '${base}1',
      '$base.in',
      'real.$base',
      '${base}_official_xg',
      '$base.groups',
    ];
    final out = <String>[];
    for (final c in candidates) {
      final u = c.length > 20 ? c.substring(0, 20) : c;
      if (Usernames.validate(u) == null && !out.contains(u)) out.add(u);
      if (out.length >= count) break;
    }
    return out;
  }
}

/// Maps server error codes to plain-language copy. Unknown codes
/// fall back to the server message, then a generic line — raw
/// codes / stack text are never shown to the user.
abstract final class FriendlyAuthErrors {
  static String message(String? code, {String? serverMessage}) {
    return switch (code) {
      'invalid_credentials' || 'bad_credentials' =>
        'That username/email or password is not right. Check both and try again.',
      'username_taken' => 'That username is taken. Try one of the suggestions.',
      'email_taken' =>
        'An account already uses that email. Try signing in instead.',
      'weak_password' =>
        'That password is too weak. Use 8+ characters with a mix of letters and numbers.',
      'bad_username' =>
        'Usernames are 3–20 characters: letters, numbers, dots and underscores.',
      'bad_email' => 'That email address does not look right.',
      'email_unverified' =>
        'Please verify your email first — we sent you a 6-digit code.',
      'otp_invalid' => 'That code is not right. Check it and try again.',
      'otp_expired' => 'That code has expired. Tap Resend for a new one.',
      'token_expired' ||
      'reset_expired' => 'That link has expired. Request a fresh one.',
      'locked' || 'account_locked' =>
        'Too many tries. Please wait for the countdown, then try again.',
      'rate_limited' => 'Too many requests. Wait a minute and try again.',
      'google_not_configured' =>
        'Google sign-in is not set up yet. Use username/email below.',
      'google_invalid' =>
        'Google could not confirm that sign-in. Try again, or use username/email.',
      'account_deactivated' =>
        'This account is deactivated. Sign in to reactivate it.',
      'deletion_pending' =>
        'This account is scheduled for deletion. Sign in within 7 days to cancel.',
      'session_expired' => 'Your session expired. Please sign in again.',
      'csrf_failed' => 'Please refresh and try again.',
      'not_found' || 'unknown_endpoint' =>
        'Sign-in is temporarily unavailable. Please try again in a few minutes.',
      'username_cooldown' =>
        'You changed your username recently. You can change again after the 14-day cooldown.',
      'bad_photo' => 'That photo could not be used. Pick a square JPG or WebP.',
      _ =>
        (serverMessage != null &&
                serverMessage.isNotEmpty &&
                !serverMessage.toLowerCase().contains('unknown endpoint'))
            ? serverMessage
            : 'Something went wrong. Please try again.',
    };
  }
}

/// Resend-code cooldown (60 s) + spam-folder guidance.
class ResendCooldown {
  ResendCooldown({this.seconds = 60});
  final int seconds;
  DateTime? _sentAt;

  void markSent([DateTime? now]) => _sentAt = now ?? DateTime.now();

  int remaining([DateTime? now]) {
    if (_sentAt == null) return 0;
    final left =
        seconds - (now ?? DateTime.now()).difference(_sentAt!).inSeconds;
    return left < 0 ? 0 : left;
  }

  /// Optional [now] like [remaining]/LockoutState.isLocked, so
  /// tests can use fake time instead of the wall clock (a getter
  /// reading DateTime.now() made the cooldown test a time bomb).
  bool canResend([DateTime? now]) => remaining(now) == 0;
  static const spamNote =
      'No email yet? Wait a minute, then check Spam / Promotions. '
      'Codes expire in 15 minutes.';
}

/// Login lockout: 5 failed attempts -> 10-minute countdown.
class LockoutState {
  const LockoutState({this.failedAttempts = 0, this.lockedUntil});
  final int failedAttempts;
  final DateTime? lockedUntil;
  static const maxAttempts = 5;
  static const lockMinutes = 10;

  bool isLocked([DateTime? now]) =>
      lockedUntil != null && lockedUntil!.isAfter(now ?? DateTime.now());

  int remainingSeconds([DateTime? now]) {
    if (!isLocked(now)) return 0;
    return lockedUntil!.difference(now ?? DateTime.now()).inSeconds + 1;
  }

  String countdownLabel([DateTime? now]) {
    final s = remainingSeconds(now);
    final m = s ~/ 60, r = s % 60;
    return 'Try again in ${m}m ${r.toString().padLeft(2, '0')}s';
  }

  /// Persisted across app restarts (settings store) so closing
  /// the app does not reset the countdown.
  String encode() =>
      '$failedAttempts|${lockedUntil?.millisecondsSinceEpoch ?? 0}';

  static LockoutState decode(String? raw, [DateTime? now]) {
    if (raw == null) return const LockoutState();
    final parts = raw.split('|');
    if (parts.length != 2) return const LockoutState();
    final fails = int.tryParse(parts[0]) ?? 0;
    final untilMs = int.tryParse(parts[1]) ?? 0;
    final until = untilMs > 0
        ? DateTime.fromMillisecondsSinceEpoch(untilMs)
        : null;
    // An expired lock resets the counter too.
    if (until != null && !until.isAfter(now ?? DateTime.now())) {
      return const LockoutState();
    }
    return LockoutState(failedAttempts: fails, lockedUntil: until);
  }

  LockoutState recordFailure([DateTime? now]) {
    final fails = failedAttempts + 1;
    return LockoutState(
      failedAttempts: fails,
      lockedUntil: fails >= maxAttempts
          ? (now ?? DateTime.now()).add(const Duration(minutes: lockMinutes))
          : lockedUntil,
    );
  }
}

abstract final class InviteLinks {
  static const base = 'https://x-group.is-a.dev';

  /// Public profile invite. Contains only the username — never a
  /// device id, code, email or key.
  static String forUsername(String username) =>
      '$base/u/${Uri.encodeComponent(Usernames.normalize(username))}';

  static String? usernameFromLink(String link) {
    final text = link.trim();
    final uri = Uri.tryParse(text);
    if (uri != null) {
      final seg = uri.pathSegments.where((e) => e.isNotEmpty).toList();
      final parts = [
        if (uri.scheme == 'xgroup' && uri.host.isNotEmpty) uri.host,
        ...seg,
      ];
      if (parts.length == 2 && parts[0] == 'u') {
        final u = Usernames.normalize(parts[1]);
        return Usernames.validate(u) == null ? u : null;
      }
    }
    if (text.startsWith('@')) {
      final u = Usernames.normalize(text);
      return Usernames.validate(u) == null ? u : null;
    }
    return null;
  }
}

class FaqEntry {
  const FaqEntry(this.question, this.answer, [this.keywords = '']);
  final String question;
  final String answer;
  final String keywords;
}

abstract final class Faq {
  static const entries = <FaqEntry>[
    FaqEntry(
      'Do I need a phone number?',
      'No. X Group never asks for a phone number. Sign in with '
          'Google, or a username/email and password. Your chats '
          'stay on your phone.',
      'phone number mobile otp sms privacy',
    ),
    FaqEntry(
      'How do I sign in?',
      'Tap Continue with Google and pick your Google account — '
          'you go straight to your chats, with your name and '
          '@username made for you (you can change them later). '
          'Or sign in with your email and password. No phone '
          'number is ever asked.',
      'login signin google account',
    ),
    FaqEntry(
      'I forgot my password',
      'Use Forgot password: we email a link and a 6-digit code '
          '(valid 15 minutes) to reset your password. To restore '
          'your identity after reinstalling, sign in with the '
          'same Google account you used before — Google backup '
          'is on by default after Google sign-in.',
      'forgot reset password email code',
    ),
    FaqEntry(
      'I forgot my username',
      'Use Forgot username and enter your email. If an account '
          'uses it, we email the username. For privacy we show '
          'the same message either way.',
      'forgot username email',
    ),
    FaqEntry(
      'Why verify my email?',
      'So password resets and security alerts reach you. We send '
          'a link and a 6-digit code; check Spam/Promotions if it '
          'does not arrive in a minute.',
      'verify email code otp spam',
    ),
    FaqEntry(
      'Can X Group read my messages or backup?',
      'No. Messages are end-to-end encrypted and your identity '
          'backup is encrypted on your phone before upload. The '
          'server stores ciphertext only. The one exception you '
          'can choose is Google recovery, which lets the server '
          'help unwrap your backup after Google sign-in — it is '
          'on by default after Google sign-in so a reinstall '
          'restores your identity, you can turn it off in '
          'Settings > Account, and the app explains the '
          'trade-off there.',
      'encryption e2ee privacy backup google recovery',
    ),
    FaqEntry(
      'How do I see or sign out other devices?',
      'Settings > Account > Active devices lists every signed-in '
          'device. You can sign out others there; changing your '
          'password also signs out other devices.',
      'devices sessions logout sign out',
    ),
    FaqEntry(
      'How do I deactivate or delete my account?',
      'Settings > Account. Deactivating hides your profile and '
          'stops sign-in until you return. Deleting starts a '
          '7-day grace period — sign in within 7 days to cancel; '
          'after that the account and encrypted backup are '
          'removed. Chats already on your phone stay yours.',
      'delete deactivate account grace',
    ),
    FaqEntry(
      'How do I invite someone?',
      'Share your invite link (x-group.is-a.dev/u/username) or '
          'its QR code from your profile. It contains only your '
          'username.',
      'invite link qr share profile',
    ),
    FaqEntry(
      'I signed in with Google only — what should I set up?',
      'Nothing is required: your name and @username were made '
          'for you, and Google backup is on by default, so '
          'signing in with the same Google account after a '
          'reinstall restores your identity. In Settings > '
          'Account you can also set a password and verify your '
          'email, so you can sign in with email too.',
      'google only password setup restore reinstall',
    ),
    FaqEntry(
      'Can I change my username?',
      'Yes, in Settings > Account. Your old handle keeps '
          'working as an alias for 30 days, then anyone can '
          'claim it. You can change once every 14 days. Chats '
          'and encryption do not change.',
      'change username handle alias cooldown',
    ),
    FaqEntry(
      'Can I use a passkey?',
      'Settings > Account shows whether your phone supports '
          'passkeys. Server support is not switched on yet, so '
          'there is nothing to enrol today — Google sign-in and '
          'email + password keep working, and no SMS is ever '
          'needed.',
      'passkey fingerprint face biometric webauthn',
    ),
    FaqEntry(
      'What are security notifications and scam alerts?',
      'Settings > Account. Security notifications alert you '
          'about new sign-ins, linked devices and password, '
          'email or username changes. Scam alerts warn about '
          'first-contact links, changed security keys, and '
          'requests for codes, passwords or money. X Group '
          'staff never ask for your code.',
      'security notifications scam alerts fraud warning',
    ),
    FaqEntry(
      'Business or creator profile?',
      'Settings > Account lets you label your profile '
          'Business or Creator instead of Personal. It changes '
          'the label only — chats, encryption and your '
          '@username stay the same.',
      'business creator profile label shop',
    ),
    FaqEntry(
      'How do I get a copy of my account info?',
      'Settings > Account > Request account info asks for '
          'the server-held copy by email, and Export info from '
          'this phone shares a JSON file with your profile, '
          'account, security settings and chat list. Message '
          'contents are end-to-end encrypted and are not in '
          'either file.',
      'export download account info data copy json',
    ),
    FaqEntry(
      'How do business / creator tools work?',
      'Settings > Business & creator tools: business profile '
          'with hours, address, links and social, a catalog you '
          'can share, greeting and away messages, quick replies '
          'and customer lists. Everything is saved only on your '
          'phone and shared only when you share it.',
      'business creator shop catalog tools profile hours quick reply greeting away list',
    ),
    FaqEntry(
      'Can customers pay me inside X Group?',
      'No. X Group has no payment gateway and moves no money. '
          'You can show your UPI QR (display only) so a customer '
          'pays you with their own UPI app, and note orders and '
          'payments manually in Business tools. Always check '
          'the name and amount in the UPI app.',
      'payment pay upi qr money order gateway checkout',
    ),
    FaqEntry(
      'How do I report a channel, group or user?',
      'Settings > Help > Report a channel, group or user. '
          'Only what you type in the form is sent; you get a '
          'ticket number when it reaches us.',
      'report channel group user spam scam harassment block',
    ),
    FaqEntry(
      'How do I report a bug?',
      'Settings > Help > Report a bug. Add a screenshot if you '
          'can — you will get a ticket number to quote.',
      'bug report ticket support help',
    ),
  ];

  static List<FaqEntry> search(String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return entries;
    final terms = q.split(RegExp(r'\s+'));
    return entries.where((e) {
      final hay = '${e.question} ${e.answer} ${e.keywords}'.toLowerCase();
      return terms.every(hay.contains);
    }).toList();
  }
}

class BugReportDraft {
  const BugReportDraft({
    required this.title,
    required this.description,
    this.contactEmail,
    this.screenshotBytes,
  });
  final String title;
  final String description;
  final String? contactEmail;
  final int? screenshotBytes;
  static const maxScreenshotBytes = 2 * 1024 * 1024;

  String? validate() {
    if (title.trim().length < 4) return 'Give the bug a short title.';
    if (title.trim().length > 120) return 'Title is too long (120 max).';
    if (description.trim().length < 10) {
      return 'Describe what happened (10+ characters).';
    }
    if (description.length > 4000) return 'Description is too long.';
    if (contactEmail != null &&
        contactEmail!.trim().isNotEmpty &&
        !EmailAddress.isValid(contactEmail!)) {
      return 'That contact email does not look right.';
    }
    if (screenshotBytes != null && screenshotBytes! > maxScreenshotBytes) {
      return 'Screenshot is too large (2 MB max).';
    }
    return null;
  }
}

/// Account lifecycle as the UI presents it.
enum AccountLifecycle { active, deactivated, deletionPending }

AccountLifecycle lifecycleFrom(String? status, DateTime? deleteAfter) {
  if (status == 'deactivated') return AccountLifecycle.deactivated;
  if (deleteAfter != null) return AccountLifecycle.deletionPending;
  return AccountLifecycle.active;
}

String deletionGraceLabel(DateTime deleteAfter, [DateTime? now]) {
  final days = deleteAfter.difference(now ?? DateTime.now()).inDays;
  if (days < 0) return 'Deletion is due.';
  return 'Scheduled for deletion in ${days + 1} day(s). '
      'Sign in to cancel.';
}
