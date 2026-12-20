import 'group_roles.dart';
import 'models.dart';

/// Phase 6 — Updates tab: Channels + Events.
///
/// Honest architecture (no new server): a Channel is an
/// announcement-only E2EE group room (`gc-…`) whose signed meta
/// carries `channel:true`. Posts are ordinary Signal-encrypted
/// group messages, so they inherit the existing relay/server
/// backfill, sender-key distribution, 5,000-member cap and
/// announcement gate (non-privileged sends are refused by the
/// sender gate AND blocked on ingest by automod). There is no
/// public channel directory on the free stack yet: following is
/// by invite link/code, exactly like groups. Follower counts are
/// the group's declared member count (honest-users, like the cap).
abstract final class ChannelCaps {
  /// Followers per channel = the strict group cap.
  static const maxFollowers = GroupRoles.maxMembers; // 5000

  /// Channels one phone may follow/own (bounds meta scans,
  /// subscriptions and feed queries).
  static const maxChannelsPerPhone = 500;

  static const maxNameLength = 40;
  static const maxDescriptionLength = 500;
  static const maxPostLength = 4000;

  /// Posts loaded into one channel feed page.
  static const feedPageSize = 200;
}

class ChannelInfo {
  const ChannelInfo({
    required this.chat,
    required this.following,
    required this.verifiedChannel,
    required this.myRole,
    required this.followerCount,
    required this.announcementOnly,
  });

  final Chat chat;

  /// This phone chose to follow (persisted locally).
  final bool following;

  /// Signed meta confirmed `channel:true`. False while a
  /// follow-by-link is still checking (meta not arrived yet).
  final bool verifiedChannel;

  final GroupRole myRole;
  final int followerCount;
  final bool announcementOnly;

  bool get mine => myRole == GroupRole.owner;
  bool get isFull => followerCount >= ChannelCaps.maxFollowers;
  bool get joined => !chat.left && chat.joinState == 'joined';

  /// Only owner/admins/moderators post — the same privileged
  /// set the announcement gate enforces on send + ingest.
  bool get canPost => joined && myRole.isPrivileged;

  /// Why posting is unavailable, or null when [canPost].
  String? get postBlockReason {
    if (canPost) return null;
    if (chat.left) return 'You unfollowed this channel.';
    switch (chat.joinState) {
      case 'checking':
        return 'Checking this channel… posting unlocks once it confirms you.';
      case 'waiting':
        return 'Waiting for an admin to approve you.';
      case 'declined':
        return 'An admin declined your join request.';
      case 'full':
        return 'This channel is full (${ChannelCaps.maxFollowers} followers).';
      case 'banned':
        return 'You were banned from this channel.';
      case 'removed':
        return 'You were removed from this channel.';
    }
    return 'Only the channel owner and admins can post here.';
  }
}

/// Extract a channel/group room id from an invite link, a
/// `gc-…` code, or text containing one. Null when absent.
String? parseChannelRoomId(String input) {
  final match = RegExp(r'gc-[a-z0-9]{10}').firstMatch(input.trim());
  return match?.group(0);
}

enum EventFilter { all, upcoming, notResponded }

class EventItem {
  const EventItem({
    required this.message,
    required this.chat,
    required this.rsvps,
    required this.myResponse,
  });

  final Message message;
  final Chat chat;
  final List<EventRsvp> rsvps;

  /// going|maybe|notgoing, or null when I have not responded.
  final String? myResponse;

  EventData get event => message.event!;
  bool get mine => message.mine;
  bool isUpcomingAt(int nowMs) => !event.cancelled && event.when > nowMs;
  bool get responded => myResponse != null;

  int countOf(String response) =>
      rsvps.where((r) => r.response == response).length;

  /// RSVP is closed for past/cancelled events and for chats I
  /// am not a joined member of (left/waiting/full/banned…).
  String? rsvpBlockReason(int nowMs) {
    if (event.cancelled) return 'This event was cancelled.';
    if (event.when > 0 && nowMs >= event.when) return 'This event has ended.';
    if (chat.left) return 'You left this chat.';
    if (chat.blocked) return 'You blocked this person.';
    switch (chat.joinState) {
      case 'joined':
        return null;
      case 'checking':
        return 'Checking this group… RSVP unlocks once it confirms you.';
      case 'waiting':
        return 'Waiting for an admin to approve you.';
      case 'full':
        return 'This group is full (${GroupRoles.maxMembers} members).';
      case 'banned':
        return 'You were banned from this group.';
      case 'removed':
        return 'You were removed from this group.';
      default:
        return 'You are not a member of this chat.';
    }
  }
}

/// Pure filter + ordering for the Events screen: upcoming
/// first (soonest first), then past/cancelled (newest first).
List<EventItem> filterEvents(
  List<EventItem> items,
  EventFilter filter,
  int nowMs,
) {
  final kept = items.where((e) {
    return switch (filter) {
      EventFilter.all => true,
      EventFilter.upcoming => e.isUpcomingAt(nowMs),
      // Not responded = still answerable and I have not answered.
      // My own events need no response from me.
      EventFilter.notResponded =>
        e.isUpcomingAt(nowMs) && !e.responded && !e.mine,
    };
  }).toList();
  kept.sort((a, b) {
    final aUp = a.isUpcomingAt(nowMs);
    final bUp = b.isUpcomingAt(nowMs);
    if (aUp != bUp) return aUp ? -1 : 1;
    return aUp
        ? a.event.when.compareTo(b.event.when)
        : b.event.when.compareTo(a.event.when);
  });
  return kept;
}

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// "21 Dec 2026, 6:30 PM" in local time.
String formatEventWhen(int ms) {
  if (ms <= 0) return 'Date to be decided';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  final hour12 = d.hour % 12 == 0 ? 12 : d.hour % 12;
  final minute = d.minute.toString().padLeft(2, '0');
  final ampm = d.hour < 12 ? 'AM' : 'PM';
  return '${d.day} ${_months[d.month - 1]} ${d.year}, $hour12:$minute $ampm';
}

/// Short relative label for channel posts / status row.
String formatAgo(int ms, int nowMs) {
  final diff = nowMs - ms;
  if (diff < 60000) return 'just now';
  if (diff < 3600000) return '${diff ~/ 60000}m ago';
  if (diff < 86400000) return '${diff ~/ 3600000}h ago';
  if (diff < 7 * 86400000) return '${diff ~/ 86400000}d ago';
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  return '${d.day} ${_months[d.month - 1]} ${d.year}';
}
