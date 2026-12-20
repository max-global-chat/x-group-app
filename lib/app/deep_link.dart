import '../data/account_service.dart';
import '../data/device_first.dart';
import '../data/group_meta.dart';

/// One parsed inbound link. Exactly one field is non-null.
class DeepLink {
  const DeepLink({this.roomId, this.slug, this.username});
  final String? roomId; // gc-… group invite
  final String? slug; // /join/SLUG public invite
  final String? username; // /u/USERNAME profile invite

  bool get isGroup => roomId != null || slug != null;
  String get key => roomId ?? slug ?? username ?? '';

  @override
  bool operator ==(Object other) =>
      other is DeepLink &&
      other.roomId == roomId &&
      other.slug == slug &&
      other.username == username;
  @override
  int get hashCode => Object.hash(roomId, slug, username);
  @override
  String toString() => 'DeepLink($key)';
}

/// Parse every link shape X Group hands out, from a cold-start
/// route, a warm onNewIntent, or pasted text (share sheets wrap
/// the link in words):
///   https://x-group.is-a.dev/#g=gc-…      (group invite)
///   https://x-group.is-a.dev/join/SLUG  (public slug invite)
///   https://x-group.is-a.dev/u/USERNAME (profile invite)
///   xgroup://join?g=gc-… / xgroup://join/SLUG / xgroup://u/NAME
///   bare gc-… id, bare @username
/// Junk returns null — never a phantom group/person.
abstract final class DeepLinks {
  static DeepLink? parse(String? input) {
    if (input == null) return null;
    final text = input.trim();
    if (text.isEmpty || text.length > 4096) return null;

    // Group room id anywhere inside a recognised link shape, or
    // pasted share text that contains the full invite URL.
    final room = GroupMetaProtocol.parseInvite(text);
    if (room != null) return DeepLink(roomId: room);
    final embedded = RegExp(
      r'x-group\.is-a\.dev/[^\s]*?[#?&]g=(gc-[a-z0-9]{10})(?![a-z0-9])',
    ).firstMatch(text.toLowerCase());
    if (embedded != null) return DeepLink(roomId: embedded.group(1));

    // URL shapes (also embedded in pasted share text).
    final urlMatch = RegExp(
      r'(?:https?://x-group\.is-a\.dev|xgroup:/{0,2})[^\s]*',
      caseSensitive: false,
    ).firstMatch(text);
    final candidate = urlMatch?.group(0) ?? text;
    final uri = Uri.tryParse(candidate);
    if (uri != null) {
      final seg = uri.pathSegments
          .where((s) => s.isNotEmpty)
          .map(Uri.decodeComponent)
          .toList();
      // xgroup://join/SLUG puts 'join' in the host.
      final parts = [
        if (uri.scheme == 'xgroup' && uri.host.isNotEmpty) uri.host,
        ...seg,
      ];
      if (parts.length == 2 && parts[0] == 'join') {
        final slug = parts[1].toLowerCase();
        if (isValidInviteSlug(slug)) return DeepLink(slug: slug);
        // /join/gc-… is a room invite spelled as a path.
        if (RegExp(r'^gc-[a-z0-9]{10}$').hasMatch(slug)) {
          return DeepLink(roomId: slug);
        }
        return null;
      }
      if (parts.length == 2 && parts[0] == 'u') {
        final u = Usernames.normalize(parts[1]);
        return Usernames.validate(u) == null ? DeepLink(username: u) : null;
      }
      final qSlug = uri.queryParameters['slug'];
      if (qSlug != null && isValidInviteSlug(qSlug.toLowerCase())) {
        return DeepLink(slug: qSlug.toLowerCase());
      }
    }

    // Bare @username paste.
    if (text.startsWith('@')) {
      final u = Usernames.normalize(text);
      if (Usernames.validate(u) == null) return DeepLink(username: u);
    }
    return null;
  }
}
