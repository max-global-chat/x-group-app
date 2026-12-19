import 'dart:async';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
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
  const JoinGroupScreen({super.key, required this.state, required this.roomId});
  final AppState state;
  final String roomId;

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

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final existing = await widget.state.db.chat(widget.roomId);
    if (existing != null && !existing.left) {
      _alreadyMember = true;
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
      _full =
          !_alreadyMember &&
          GroupRoles.isFull(widget.state.groups.memberCountOf(meta));
    }
    try {
      final preview = await widget.state.api.groupPreview(widget.roomId);
      if (preview != null) {
        _name = preview.name;
        if (preview.logo.isNotEmpty) _logo = preview.logo;
      } else if (_name == null) {
        _notFound = true;
      }
    } catch (_) {
      if (_name == null) _notFound = true;
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _join() async {
    setState(() => _joining = true);
    final Chat chat;
    try {
      chat = await widget.state.joinGroup(
        widget.roomId,
        previewName: _name,
        previewLogo: _logo,
      );
    } on StateError catch (e) {
      if (mounted) {
        setState(() => _joining = false);
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message)));
      }
      return;
    }
    // Give the retained meta a moment to resolve checking ->
    // joined/waiting/full/banned; then enter either way (the
    // chat screen shows the state honestly).
    await Future<void>.delayed(const Duration(seconds: 2));
    await widget.state.resolveJoinCheck(widget.roomId);
    if (!mounted) return;
    final fresh = await widget.state.db.chat(chat.id) ?? chat;
    if (!mounted) return;
    Navigator.of(context).pop();
    await openChat(context, widget.state, fresh);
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
                const SizedBox(height: 8),
                Text(
                  _alreadyMember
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
                            'messages unlock once an admin approves you.'
                      : 'You were invited to join this group on X Group.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                if (_alreadyMember)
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
                    onPressed: _joining || _full || _banned ? null : _join,
                    child: Text(
                      _joining
                          ? 'Joining…'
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

/// Paste-an-invite dialog (Home FAB / menu). Validates strictly:
/// junk never creates a phantom group.
Future<void> showJoinWithLinkDialog(
  BuildContext context,
  AppState state,
) async {
  final controller = TextEditingController();
  String? error;
  final roomId = await showDialog<String>(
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
              final parsed = GroupMetaProtocol.parseInvite(controller.text);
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
  if (roomId == null || !context.mounted) return;
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => JoinGroupScreen(state: state, roomId: roomId),
    ),
  );
}
