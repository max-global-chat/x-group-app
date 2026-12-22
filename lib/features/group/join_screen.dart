import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../app/deep_link.dart';
import '../../data/group_meta.dart';
import '../../data/group_roles.dart';
import '../../data/models.dart';
import '../home/home_screen.dart';
import 'group_avatar.dart';

/// Join Now landing for an invite link (pasted or deep-linked):
/// group photo/name first, one tap to join — like the PWA.
/// Preview comes from the server (name/logo); approval state is
/// only known once the retained group meta arrives after joining,
/// and the button says so honestly when it is not known yet.
class JoinGroupScreen extends StatefulWidget {
  const JoinGroupScreen({
    super.key,
    required this.state,
    required this.roomId,
    this.previewName,
    this.previewLogo,
    this.previewMemberCount,
  });
  final AppState state;
  final String roomId;
  final String? previewName;
  final String? previewLogo;
  final int? previewMemberCount;

  @override
  State<JoinGroupScreen> createState() => _JoinGroupScreenState();
}

class _JoinGroupScreenState extends State<JoinGroupScreen> {
  String? _name;
  String? _logo;
  bool _loading = true;
  bool _notFound = false;
  bool _approveJoin = false;
  bool _alreadyMember = false;
  bool _full = false;
  bool _banned = false;
  bool _joining = false;
  int? _memberCount;
  String? _joinState; // checking|waiting|joined|full|...
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    _name = widget.previewName;
    _logo = widget.previewLogo;
    _memberCount = widget.previewMemberCount;
    final existing = await widget.state.db.chat(widget.roomId);
    if (existing != null && !existing.left) {
      _alreadyMember = existing.joinState == 'joined';
      // Surface every non-member state, not just checking:
      // full/declined arrivals must see why, with a way to
      // re-check / re-request instead of a dead Join button.
      if (!_alreadyMember) _joinState = existing.joinState;
      _name = existing.title;
      _logo = existing.logo;
    }
    // Local meta (rejoin / previously seen) knows approval state.
    final meta = await widget.state.db.groupMetaJson(widget.roomId);
    if (meta != null) {
      _name ??= GroupMetaProtocol.cleanName(meta['name']);
      final logo = GroupMetaProtocol.validLogo(meta['logo']);
      if (logo != null && logo.isNotEmpty) _logo = logo;
      final safety = GroupSafety.fromMeta(meta['safety']);
      _approveJoin = safety.approveJoin;
      _banned = safety.isBanned(widget.state.identity.deviceId ?? '');
      _memberCount ??= widget.state.groups.memberCountOf(meta);
      _full = !_alreadyMember && GroupRoles.isFull(_memberCount ?? 0);
    }
    try {
      final preview = await widget.state.api.groupPreview(widget.roomId);
      if (preview != null) {
        _name = preview.name;
        if (preview.logo.isNotEmpty) _logo = preview.logo;
        _memberCount ??= preview.memberCount;
        if (_memberCount != null) {
          _full = !_alreadyMember && GroupRoles.isFull(_memberCount!);
        }
      } else if (_name == null) {
        _notFound = true;
      }
    } catch (_) {
      if (_name == null) _notFound = true;
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _join() async {
    setState(() {
      _joining = true;
      _checking = true;
    });
    final Chat chat;
    try {
      chat = await widget.state.joinGroup(
        widget.roomId,
        previewName: _name,
        previewLogo: _logo,
      );
    } on StateError catch (e) {
      if (mounted) {
        setState(() {
          _joining = false;
          _checking = false;
        });
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
      return;
    }
    // Fail-closed: poll retained meta briefly; if it never
    // arrives we stay in 'checking' with Retry — never auto-join.
    // Meta already on this phone resolves at once (rejoin
    // re-checks must not sit through the whole poll).
    var resolved = chat.joinState;
    if (resolved == 'checking') {
      resolved = await widget.state.resolveJoinCheck(widget.roomId);
    }
    for (var i = 0; i < 4 && resolved == 'checking'; i++) {
      await Future<void>.delayed(const Duration(seconds: 2));
      resolved = await widget.state.resolveJoinCheck(widget.roomId);
    }
    if (!mounted) return;
    setState(() {
      _joining = false;
      _checking = false;
      _joinState = resolved;
      _alreadyMember = resolved == 'joined';
    });
    if (resolved == 'joined' || resolved == 'waiting') {
      final fresh = await widget.state.db.chat(chat.id) ?? chat;
      if (!mounted) return;
      Navigator.of(context).pop();
      await openChat(context, widget.state, fresh);
    }
  }

  Future<void> _retryCheck() async {
    setState(() => _checking = true);
    final resolved = await widget.state.retryJoinCheck(widget.roomId);
    if (!mounted) return;
    setState(() {
      _checking = false;
      _joinState = resolved;
      _alreadyMember = resolved == 'joined';
    });
    if (resolved == 'joined' || resolved == 'waiting') {
      final chat = await widget.state.db.chat(widget.roomId);
      if (chat == null || !mounted) return;
      Navigator.of(context).pop();
      await openChat(context, widget.state, chat);
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = _name ?? 'Group';
    return Scaffold(
      appBar: AppBar(title: const Text('Join group')),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_loading)
                const CircularProgressIndicator()
              else ...[
                GroupAvatar(name: name, logo: _logo, radius: 56),
                const SizedBox(height: 16),
                Text(
                  _notFound ? 'Group not found' : name,
                  style: Theme.of(context).textTheme.headlineSmall,
                  textAlign: TextAlign.center,
                ),
                if (_memberCount != null && !_notFound) ...[
                  const SizedBox(height: 4),
                  Text(
                    _memberCount == 1 ? '1 member' : '$_memberCount members',
                  ),
                ],
                const SizedBox(height: 8),
                Text(
                  _joinState == 'checking'
                      ? 'Checking this group… We have not heard back '
                            'from the group yet, so messaging stays '
                            'locked until it confirms you (approval '
                            'groups and full groups are checked too).'
                      : _joinState == 'full'
                      ? 'This group is full (5,000 members). '
                            'Check again later — a seat may open up.'
                      : _joinState == 'declined'
                      ? 'An admin declined your join request. '
                            'You can request again; a fresh request '
                            'is accepted a day after the decline.'
                      : _joinState == 'waiting'
                      ? 'Waiting for an admin to approve you.'
                      : _joinState == 'banned'
                      ? 'You were banned from this group.'
                      : _joinState == 'removed'
                      ? 'You were removed from this group. '
                            'You can rejoin with this invite link.'
                      : _alreadyMember
                      ? 'You are already in this group.'
                      : _notFound
                      ? 'This invite link may be wrong, or the group '
                            'has not published its preview yet. You can '
                            'still try joining with the link.'
                      : _banned
                      ? 'You were banned from this group.'
                      : _full
                      ? 'This group is full (5,000 members). '
                            'The invite link no longer lets new '
                            'people in.'
                      : _approveJoin
                      ? 'New members need admin approval to join. '
                            'You can see the group name and picture now; '
                            'you can read and send messages once an admin approves you.'
                      : 'You were invited to join this group on X Group.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                if (_joinState == 'checking') ...[
                  FilledButton(
                    onPressed: _checking ? null : _retryCheck,
                    child: Text(_checking ? 'Checking…' : 'Retry check'),
                  ),
                  TextButton(
                    onPressed: () async {
                      final chat = await widget.state.db.chat(widget.roomId);
                      if (chat == null || !context.mounted) return;
                      Navigator.of(context).pop();
                      await openChat(context, widget.state, chat);
                    },
                    child: const Text('Open group'),
                  ),
                ] else if (_alreadyMember || _joinState == 'waiting')
                  FilledButton(
                    onPressed: () async {
                      final chat = await widget.state.db.chat(widget.roomId);
                      if (chat == null || !context.mounted) return;
                      Navigator.of(context).pop();
                      await openChat(context, widget.state, chat);
                    },
                    child: const Text('Open group'),
                  )
                else
                  FilledButton(
                    // A known-full first join is refused, but a
                    // full/declined/removed rejoin may always
                    // re-check: local meta can be stale.
                    onPressed:
                        _joining || _banned || (_full && _joinState != 'full')
                        ? null
                        : _join,
                    child: Text(
                      _joining
                          ? 'Checking…'
                          : _joinState == 'full'
                          ? 'Check again'
                          : _joinState == 'declined'
                          ? 'Request again'
                          : _joinState == 'removed'
                          ? 'Rejoin'
                          : _notFound
                          ? 'Join anyway'
                          : _approveJoin
                          ? 'Request to join'
                          : 'Join Now',
                    ),
                  ),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('Not now'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Open a /u/USERNAME invite: exact-match person search,
/// then DM. Honest when not found / it is you.
Future<void> openUsernameLink(
  BuildContext context,
  AppState state,
  String username,
) async {
  if (username == state.effectiveUsername ||
      username == state.accountUsername) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('That invite link is yours.')));
    return;
  }
  try {
    final people = await state.api.searchPeople(username);
    final exact = people
        .where((p) => p.username?.toLowerCase() == username.toLowerCase())
        .firstOrNull;
    if (!context.mounted) return;
    if (exact == null) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Person not found'),
          content: Text(
            'No one with @$username was found. They may not be '
            'findable yet — ask them to check their username, '
            'or search by name or code.',
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      return;
    }
    final chat = await state.openDm(exact);
    if (context.mounted) await openChat(context, state, chat);
  } catch (e) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '$e'
                .replaceFirst('Bad state: ', '')
                .replaceFirst('Invalid argument(s): ', ''),
          ),
        ),
      );
    }
  }
}

/// Resolve a slug invite to its group, then Join Now screen.
Future<void> openSlugLink(
  BuildContext context,
  AppState state,
  String slug,
) async {
  try {
    final preview = await state.api.invitePreview(slug);
    if (!context.mounted) return;
    if (preview == null || preview.room.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'That invite link was not found. It may be private '
            'or no longer active.',
          ),
        ),
      );
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => JoinGroupScreen(
          state: state,
          roomId: preview.room,
          previewName: preview.name,
          previewLogo: preview.logo.isEmpty ? null : preview.logo,
          previewMemberCount: preview.memberCount,
        ),
      ),
    );
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Could not load that invite. Check your connection.'),
        ),
      );
    }
  }
}

Future<void> openDeepLink(
  BuildContext context,
  AppState state,
  DeepLink link,
) async {
  if (link.roomId != null) {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => JoinGroupScreen(state: state, roomId: link.roomId!),
      ),
    );
  } else if (link.slug != null) {
    await openSlugLink(context, state, link.slug!);
  } else if (link.username != null) {
    await openUsernameLink(context, state, link.username!);
  }
}

/// Paste-an-invite dialog (Home FAB / menu). Accepts group,
/// slug and /u/username links; junk never creates a phantom.
Future<void> showJoinWithLinkDialog(
  BuildContext context,
  AppState state,
) async {
  final controller = TextEditingController();
  String? error;
  final link = await showDialog<DeepLink>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: const Text('Join with invite link'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                hintText: 'Paste invite link',
                errorText: error,
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final parsed = DeepLinks.parse(controller.text);
              if (parsed == null) {
                setState(() => error = 'That is not a valid invite link.');
              } else {
                Navigator.pop(context, parsed);
              }
            },
            child: const Text('Continue'),
          ),
        ],
      ),
    ),
  );
  if (link == null || !context.mounted) return;
  await openDeepLink(context, state, link);
}
