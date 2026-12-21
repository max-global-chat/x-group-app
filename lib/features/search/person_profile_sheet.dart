import 'dart:convert';

import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/auth/profile_photo.dart';
import '../../data/models.dart';
import '../../data/p6_settings.dart';
import '../home/home_screen.dart';
import '../privacy/report_dialog.dart';

/// Tappable profile sheet for a person found in Search.
///
/// Photo privacy (inspected 21 Dec): [Person] and the
/// people-search payload carry no photo at all — name,
/// @username, code and country only. A profile photo exists
/// server-side only when its owner uploaded one, and the
/// phase-6 profile endpoint already audience-filters it
/// (photo is null unless the owner's profile-photo audience
/// allows this viewer); in-room profile sync likewise only
/// publishes the DP to rooms the audience allows. There is no
/// client API for that endpoint yet, so Search currently
/// supplies no photo and this sheet shows initials.
///
/// The gate below is therefore fail-closed: a photo is shown
/// only when a caller supplies one *and* proves the audience
/// allows this viewer ([photoAudience] + [isContact]).
/// Unknown audience means initials, never a guessed photo.
/// Name, @username and code are identity, not decoration —
/// they always show.
bool personPhotoVisible({
  required String? photoDataUrl,
  required PrivacyAudience? photoAudience,
  required bool isContact,
  bool isBlocked = false,
}) {
  if (photoDataUrl == null || photoDataUrl.isEmpty) return false;
  if (photoAudience == null) return false; // unknown -> initials
  return photoAudience.allows(isContact: isContact, isBlocked: isBlocked);
}

Future<void> showPersonProfileSheet(
  BuildContext context, {
  required AppState state,
  required Person person,
  String? photoDataUrl,
  PrivacyAudience? photoAudience,
  bool isContact = false,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => PersonProfileSheet(
      state: state,
      person: person,
      photoDataUrl: photoDataUrl,
      photoAudience: photoAudience,
      isContact: isContact,
    ),
  );
}

class PersonProfileSheet extends StatefulWidget {
  const PersonProfileSheet({
    super.key,
    required this.state,
    required this.person,
    this.photoDataUrl,
    this.photoAudience,
    this.isContact = false,

    /// Test seam: replaces the real open-DM navigation.
    this.onMessage,
  });
  final AppState state;
  final Person person;
  final String? photoDataUrl;
  final PrivacyAudience? photoAudience;
  final bool isContact;
  final VoidCallback? onMessage;

  @override
  State<PersonProfileSheet> createState() => _PersonProfileSheetState();
}

class _PersonProfileSheetState extends State<PersonProfileSheet> {
  bool _busy = false;

  AppState get _state => widget.state;
  Person get _person => widget.person;

  bool get _isSelf =>
      _person.pubkey == _state.identity.publicKeyHex ||
      (_person.username != null &&
          _person.username == _state.effectiveUsername);

  bool get _isBlocked => _state.blocked.any(
    (b) => b.pubkey.isNotEmpty && b.pubkey == _person.pubkey,
  );

  void _snack(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  String _friendly(Object e) => '$e'
      .replaceFirst('Bad state: ', '')
      .replaceFirst('Invalid argument(s): ', '');

  Future<void> _message() async {
    if (_busy) return;
    if (_isSelf) {
      _snack('That is you. Use Saved messages for notes.');
      return;
    }
    if (_isBlocked) {
      _snack('You blocked this person. Unblock to message them.');
      return;
    }
    if (widget.onMessage != null) {
      widget.onMessage!();
      return;
    }
    setState(() => _busy = true);
    try {
      final chat = await _state.openDm(_person);
      if (!mounted) return;
      final navigator = Navigator.of(context);
      navigator.pop(); // close the sheet
      // Search sits under the sheet; close it too so Back from
      // the chat returns Home, as the old direct-tap flow did.
      if (navigator.canPop()) navigator.pop();
      await openChat(navigator.context, _state, chat);
    } catch (e) {
      _snack(_friendly(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _toggleBlock() async {
    if (_busy || _isSelf) return;
    final blocked = _isBlocked;
    final sure = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          blocked
              ? 'Unblock ${_person.displayName}?'
              : 'Block ${_person.displayName}?',
        ),
        content: Text(
          blocked
              ? 'They will be able to message you again.'
              : 'They will not be able to message you or see your '
                    'status. They are not told. Chat history stays '
                    'on your phone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            key: const Key('person-block-confirm'),
            onPressed: () => Navigator.pop(context, true),
            child: Text(blocked ? 'Unblock' : 'Block'),
          ),
        ],
      ),
    );
    if (sure != true || !mounted) return;
    setState(() => _busy = true);
    try {
      if (blocked) {
        final entry = _state.blocked
            .where((b) => b.pubkey == _person.pubkey)
            .firstOrNull;
        if (entry != null) await _state.unblock(entry);
        _snack('Unblocked ${_person.displayName}.');
      } else {
        await _state.blockPerson(
          pubkey: _person.pubkey,
          name: _person.displayName,
          username: _person.username,
        );
        _snack('Blocked ${_person.displayName}.');
      }
    } catch (e) {
      _snack(_friendly(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _report() async {
    if (_busy || _isSelf) return;
    setState(() => _busy = true);
    try {
      // The existing report API files against a chat (the
      // record, optional block and any admin copy all key off
      // it), so resolve/create the DM first — same state API
      // Message uses. No message is sent.
      final chat = await _state.openDm(_person);
      if (!mounted) return;
      await showReportDialog(context, _state, chat: chat);
    } catch (e) {
      _snack(_friendly(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _identityRow(IconData icon, String label, String value, Key key) {
    return ListTile(
      dense: true,
      leading: Icon(icon),
      title: Text(label),
      subtitle: Text(value, key: key),
    );
  }

  @override
  Widget build(BuildContext context) {
    final showPhoto = personPhotoVisible(
      photoDataUrl: widget.photoDataUrl,
      photoAudience: widget.photoAudience,
      isContact: widget.isContact,
      isBlocked: _isBlocked,
    );
    ImageProvider? photoImage;
    if (showPhoto) {
      try {
        photoImage = MemoryImage(
          base64Decode(widget.photoDataUrl!.split(',').last),
        );
      } catch (_) {
        photoImage = null; // undecodable -> initials, never crash
      }
    }
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: CircleAvatar(
                key: Key(
                  photoImage != null ? 'person-photo' : 'person-initials',
                ),
                radius: 44,
                backgroundImage: photoImage,
                child: photoImage == null
                    ? Text(
                        initialsFor(
                          displayName: _person.name,
                          username: _person.username,
                        ),
                        style: const TextStyle(fontSize: 32),
                      )
                    : null,
              ),
            ),
            const SizedBox(height: 12),
            Text(
              _person.displayName,
              key: const Key('person-name'),
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.headlineSmall,
            ),
            if (_person.country.isNotEmpty)
              Text(_person.country, textAlign: TextAlign.center),
            const SizedBox(height: 8),
            // Name / @username / code always — identity fields
            // are not audience-gated.
            _identityRow(
              Icons.person_outline,
              'Name',
              _person.displayName,
              const Key('person-name-row'),
            ),
            _identityRow(
              Icons.alternate_email,
              'Username',
              _person.username == null ? 'Not set' : '@${_person.username}',
              const Key('person-username'),
            ),
            _identityRow(
              Icons.pin_outlined,
              'Code',
              _person.code ?? 'Not set',
              const Key('person-code'),
            ),
            if (_isBlocked)
              const ListTile(
                dense: true,
                leading: Icon(Icons.block),
                title: Text('You blocked this person'),
              ),
            const SizedBox(height: 8),
            FilledButton.icon(
              key: const Key('person-message'),
              onPressed: _busy ? null : _message,
              icon: const Icon(Icons.chat_bubble_outline),
              label: const Text('Message'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('person-block'),
              onPressed: _busy || _isSelf ? null : _toggleBlock,
              icon: const Icon(Icons.block),
              label: Text(_isBlocked ? 'Unblock' : 'Block'),
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('person-report'),
              onPressed: _busy || _isSelf ? null : _report,
              icon: const Icon(Icons.flag_outlined),
              label: const Text('Report'),
            ),
          ],
        ),
      ),
    );
  }
}
