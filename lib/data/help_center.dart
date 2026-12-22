import 'dart:convert';

import 'business_tools.dart' show SettingGetter, SettingSetter;

/// Phase 6 — Help center content + report/feedback drafts.
///
/// The privacy/terms texts below are the in-app summaries the
/// user can read offline. They describe what the app actually
/// does today (free, E2EE, chats on the phone, no payments, no
/// calls) and must be updated in the same change as any feature
/// that alters those facts — never promise more than ships.
class LegalSection {
  const LegalSection(this.title, this.body);
  final String title;
  final String body;
}

abstract final class HelpCenterContent {
  static const privacyTitle = 'Privacy policy';
  static const termsTitle = 'Terms of use';

  static const privacy = <LegalSection>[
    LegalSection(
      'The short version',
      'X Group is a free, encrypted chat app. No phone number is '
          'needed. Your chats and media live on your phone, '
          'unlimited, until you delete them. We do not sell your '
          'data and there are no ads.',
    ),
    LegalSection(
      'Messages',
      'Messages are end-to-end encrypted (Signal protocol). The '
          'server only relays and temporarily holds encrypted '
          'copies so a message can reach a phone that was '
          'offline; it cannot read message content. Who you '
          'message and when (metadata) can be visible to the '
          'relays that carry the traffic.',
    ),
    LegalSection(
      'Your identity',
      'You sign in with Google or email — no phone number. '
          'Your identity is a key on your phone, with a display '
          'name, a unique @username and a short code; with '
          'Google, the name and @username are made for you and '
          'can be changed later. Everyone on X Group can find '
          'you in people search by name or @username — this is '
          'always on and cannot be turned off. Your account '
          'backs up your identity encrypted on your phone '
          'before upload, so the server cannot read that '
          'backup; Google backup is on by default after Google '
          'sign-in so a reinstall restores your identity, and '
          'can be turned off in Settings > Account. Message '
          'history and media are not part of that backup.',
    ),
    LegalSection(
      'Business tools, catalog and orders',
      'Business profile details, catalog items, customer '
          'lists, quick replies, greeting/away messages and '
          'manual order/payment records are stored only on '
          'your phone. They leave the phone only when you '
          'share them yourself. X Group has no payment gateway '
          'and moves no money: a UPI QR shown in the app is '
          'display-only, and any payment happens in your own '
          'UPI or bank app, outside X Group.',
    ),
    LegalSection(
      'Groups and links',
      'Groups hold up to 5,000 members. Every group and chat '
          'has its own invite link; sharing a link never '
          'exposes your own ID. Public groups can appear in '
          'Explore; private groups never do. A changed group '
          'name or photo syncs to members, and link previews '
          'outside the app can stay cached by other apps.',
    ),
    LegalSection(
      'Permissions',
      'After you sign in, the app asks for notifications and '
          'photo/video/audio access, and for camera, microphone '
          'or location only when you first use them, through '
          'your phone\'s own system dialogs. You can change these '
          'any time in your phone settings. There are no voice '
          'or video calls in X Group.',
    ),
    LegalSection(
      'Deleting your data',
      'Deleting a chat or the app removes what is on that '
          'phone. Deleting your account starts a 7-day grace '
          'period, after which the account and its encrypted '
          'backup are removed. If you lose access to the '
          'Google account or email you signed in with, your '
          'identity cannot be restored after a reinstall — by '
          'anyone, including us.',
    ),
    LegalSection(
      'Children and safety',
      'Use X Group only if you are old enough to use a chat '
          'app where you live. You can block people and report '
          'a channel, group or user from Help. Reports include '
          'only what you type in the report form.',
    ),
  ];

  static const terms = <LegalSection>[
    LegalSection(
      'The short version',
      'X Group is free to use for unlimited messaging. Be '
          'decent, do not spam or break the law, and remember '
          'that what you sell, promise or charge outside the '
          'app is between you and your customer.',
    ),
    LegalSection(
      'Your account and identity',
      'One ID per device. Keep access to the Google account '
          'or email you signed in with: signing in with the '
          'same account is how your identity is restored after '
          'a reinstall. Names are chosen by users and are not '
          'verified, so check a person\'s safety number in a '
          '1-to-1 chat before trusting that they are who they '
          'claim to be.',
    ),
    LegalSection(
      'Acceptable use',
      'No spam, scams, harassment, impersonation, or illegal '
          'content or goods. No trying to break encryption, '
          'overload the service, or get around the 5,000-member '
          'group limit. Groups, channels or accounts that '
          'break these rules can be removed or blocked.',
    ),
    LegalSection(
      'Business and creator tools',
      'Catalogs, listings, prices, business hours and UPI IDs '
          'you publish are your responsibility: keep them true '
          'and lawful, and honour what you advertise. X Group '
          'is not a shop, marketplace or payment provider: it '
          'does not take orders, process payments, hold money, '
          'arrange delivery or settle disputes. Order and '
          'payment screens in the app are your own manual '
          'records only.',
    ),
    LegalSection(
      'Content',
      'You own what you post. You give X Group only the '
          'permission needed to relay it, encrypted, to the '
          'people you send it to. The X Group name and logo '
          'belong to the app and must not be used to pretend '
          'another service is X Group.',
    ),
    LegalSection(
      'Availability',
      'X Group is provided free, as-is, on free-tier '
          'infrastructure. A group of roughly 1,000–5,000 '
          'members works well; very large groups will feel '
          'slow. Features can change, and the service can be '
          'interrupted. Keep your own copies of anything you '
          'cannot afford to lose — chats live on your phone.',
    ),
    LegalSection(
      'Changes',
      'If these terms or the privacy policy change in a way '
          'that matters, the updated text will appear here in '
          'the app. Continuing to use X Group after that means '
          'you accept the updated text.',
    ),
  ];

  static const appInfoFacts = <(String, String)>[
    ('App', 'X Group'),
    ('Messaging', 'Unlimited, end-to-end encrypted (Signal)'),
    ('Calls', 'None — chat only, with HD voice notes'),
    ('Groups', 'Up to 5,000 members each'),
    ('Phone number', 'Never required'),
    ('Chats', 'Stored on your phone until you delete them'),
    (
      'Payments',
      'Not available — no gateway, no money moves '
          'through X Group',
    ),
    ('Price', 'Free'),
  ];
}

enum ReportTarget { channel, group, user }

extension ReportTargetLabel on ReportTarget {
  String get label => switch (this) {
    ReportTarget.channel => 'Channel',
    ReportTarget.group => 'Group',
    ReportTarget.user => 'User',
  };
}

const reportReasons = <String>[
  'Spam or scam',
  'Harassment or hate',
  'Impersonation',
  'Illegal goods or content',
  'Child safety',
  'Something else',
];

/// A report about a channel/group/user. Submitted through the
/// same support-ticket route as bug reports (real ticket number
/// or an honest error — never a fake "sent"), and kept as a
/// local record on this phone either way.
class ChannelReport {
  const ChannelReport({
    required this.id,
    required this.target,
    required this.targetName,
    required this.reason,
    this.details = '',
    this.ticketId,
    this.createdAtMs = 0,
  });
  final String id;
  final ReportTarget target;
  final String targetName;
  final String reason;
  final String details;

  /// Null until the server accepts it.
  final String? ticketId;
  final int createdAtMs;

  String get ticketTitle =>
      '[Report: ${target.label}] ${targetName.trim()} — $reason';
  String get ticketDescription =>
      'Reported ${target.label.toLowerCase()}: ${targetName.trim()}\n'
      'Reason: $reason\n'
      '${details.trim().isEmpty ? '' : 'Details: ${details.trim()}\n'}'
      'Sent from Help > Report a channel, group or user.';

  String? validate() {
    if (targetName.trim().isEmpty) {
      return 'Name the ${target.label.toLowerCase()} '
          '(name, @username or invite link).';
    }
    if (!reportReasons.contains(reason)) return 'Pick a reason.';
    return null;
  }

  ChannelReport copyWith({String? ticketId}) => ChannelReport(
    id: id,
    target: target,
    targetName: targetName,
    reason: reason,
    details: details,
    ticketId: ticketId ?? this.ticketId,
    createdAtMs: createdAtMs,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'target': target.name,
    'targetName': targetName,
    'reason': reason,
    'details': details,
    'ticketId': ticketId,
    'createdAtMs': createdAtMs,
  };

  factory ChannelReport.fromJson(Map<String, dynamic> j) => ChannelReport(
    id: j['id'] is String ? j['id'] as String : '',
    target: ReportTarget.values.firstWhere(
      (t) => t.name == j['target'],
      orElse: () => ReportTarget.group,
    ),
    targetName: j['targetName'] is String ? j['targetName'] as String : '',
    reason: j['reason'] is String ? j['reason'] as String : reportReasons.last,
    details: j['details'] is String ? j['details'] as String : '',
    ticketId: j['ticketId'] is String ? j['ticketId'] as String : null,
    createdAtMs: j['createdAtMs'] is num
        ? (j['createdAtMs'] as num).toInt()
        : 0,
  );
}

/// Local record of reports made from this phone (newest first,
/// capped). Stored in `settings`, like the business tools.
class ReportLog {
  ReportLog({required this.get, required this.set});
  final SettingGetter get;
  final SettingSetter set;
  static const storageKey = 'p6_help_reports_v1';
  static const maxReports = 100;

  factory ReportLog.memory([Map<String, String>? backing]) {
    final map = backing ?? <String, String>{};
    return ReportLog(
      get: (key) async => map[key],
      set: (key, value) async {
        if (value == null) {
          map.remove(key);
        } else {
          map[key] = value;
        }
      },
    );
  }

  Future<List<ChannelReport>> load() async {
    try {
      final raw = await get(storageKey);
      final decoded = raw == null ? null : jsonDecode(raw);
      if (decoded is! List) return const [];
      return [
        for (final e in decoded.take(maxReports))
          if (e is Map) ChannelReport.fromJson(e.cast<String, dynamic>()),
      ].where((r) => r.id.isNotEmpty).toList();
    } catch (_) {
      return const [];
    }
  }

  Future<List<ChannelReport>> add(ChannelReport report) async {
    final next = [
      report,
      ...(await load()).where((r) => r.id != report.id),
    ].take(maxReports).toList();
    await set(storageKey, jsonEncode([for (final r in next) r.toJson()]));
    return next;
  }
}
