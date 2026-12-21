import 'group_meta.dart';

/// vCard export for group members (Phase 7 fallback when the
/// device-contacts write is denied/unavailable). Contains only
/// what the group already shows: name, @username, code and the
/// public profile link. No phone numbers exist in X Group.
abstract final class MemberContacts {
  static String _esc(String v) => v
      .replaceAll('\\', '\\\\')
      .replaceAll('\n', '\\n')
      .replaceAll(',', '\\,')
      .replaceAll(';', '\\;');

  static String noteFor(GroupMember m) => [
    'X Group',
    if (m.username != null && m.username!.isNotEmpty) '@${m.username}',
    if (m.code != null && m.code!.isNotEmpty) 'Code ${m.code}',
  ].join(' · ');

  static String profileUrl(GroupMember m) =>
      m.username == null || m.username!.isEmpty
      ? ''
      : 'https://x-group.is-a.dev/#u=${Uri.encodeComponent(m.username!)}';

  static String vCard(GroupMember m) {
    final lines = <String>[
      'BEGIN:VCARD',
      'VERSION:3.0',
      'FN:${_esc(m.name)}',
      'NOTE:${_esc(noteFor(m))}',
      if (profileUrl(m).isNotEmpty) 'URL:${profileUrl(m)}',
      'END:VCARD',
    ];
    return lines.join('\r\n');
  }

  static String vCards(Iterable<GroupMember> members) =>
      '${members.map(vCard).join('\r\n')}\r\n';
}
