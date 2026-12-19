import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:image_picker/image_picker.dart';
import 'package:mime/mime.dart';
import 'package:open_filex/open_filex.dart';

import '../../app/app_state.dart';
import '../../core/theme.dart';
import '../../data/media_store.dart';
import '../../data/models.dart';
import '../../data/group_meta.dart';
import '../../data/permission_service.dart';
import '../../data/voice_service.dart';
import '../group/group_avatar.dart';
import '../group/group_info_screen.dart';

class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.state, required this.chat});
  final AppState state;
  final Chat chat;

  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _composer = TextEditingController();
  final _scroll = ScrollController();
  List<Message> _messages = const [];
  List<Reaction> _reactions = const [];
  List<Message> _pinned = const [];
  Message? _replyTo;
  int _memberCount = 0;
  bool _iAmAdmin = false;
  final _recorder = VoiceRecorder();
  final _player = VoicePlayer();
  Timer? _recordTimer;
  bool _composerEmpty = true;

  /// Live chat row (name/logo/muted/left change under us).
  Chat get _chat =>
      widget.state.chats.where((c) => c.id == widget.chat.id).firstOrNull ??
      widget.chat;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_load);
    _player.onChanged = () {
      if (mounted) setState(() {});
    };
    _composer.addListener(() {
      final empty = _composer.text.trim().isEmpty;
      if (empty != _composerEmpty && mounted) {
        setState(() => _composerEmpty = empty);
      }
      if (!empty) widget.state.notifyTyping(widget.chat.id);
    });
    _load();
  }

  @override
  void dispose() {
    widget.state.removeListener(_load);
    widget.state.closedChat(widget.chat.id);
    _recordTimer?.cancel();
    unawaited(_recorder.dispose());
    unawaited(_player.dispose());
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final messages = await widget.state.messages(widget.chat.id);
    final reactions = await widget.state.reactions(widget.chat.id);
    final pinned = await widget.state.pinned(widget.chat.id);
    var memberCount = _memberCount;
    var iAmAdmin = _iAmAdmin;
    if (widget.chat.kind == ChatKind.group) {
      try {
        final data = await widget.state.groups.load(widget.chat.id);
        memberCount = data.memberCount;
        iAmAdmin = data.iAmAdmin;
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _messages = messages;
      _reactions = reactions;
      _pinned = pinned;
      _memberCount = memberCount;
      _iAmAdmin = iAmAdmin;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _send() async {
    final text = _composer.text.trim();
    if (text.isEmpty) return;
    try {
      await widget.state.sendText(widget.chat, text, replyTo: _replyTo);
      _composer.clear();
      setState(() => _replyTo = null);
    } on StateError catch (e) {
      _snack(e.message);
    }
    await _load();
  }

  Future<void> _attachSheet() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.photo),
              title: const Text('Photo / video'),
              onTap: () => Navigator.pop(context, 'media'),
            ),
            ListTile(
              leading: const Icon(Icons.attach_file),
              title: const Text('File'),
              onTap: () => Navigator.pop(context, 'file'),
            ),
            ListTile(
              leading: const Icon(Icons.camera_alt),
              title: const Text('Camera'),
              onTap: () => Navigator.pop(context, 'camera'),
            ),
            ListTile(
              leading: const Icon(Icons.mic),
              title: const Text('Voice note'),
              onTap: () => Navigator.pop(context, 'mic'),
            ),
            ListTile(
              leading: const Icon(Icons.location_on),
              title: const Text('Location'),
              onTap: () => Navigator.pop(context, 'location'),
            ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    final perms = widget.state.permissions;
    switch (choice) {
      case 'media':
        await perms.request(AppPermission.photos);
        await perms.request(AppPermission.videos);
        final picked = await ImagePicker().pickMedia();
        if (picked != null) await _sendPicked(picked.path, picked.name);
      case 'file':
        final result = await FilePicker.platform.pickFiles();
        final f = result?.files.single;
        if (f?.path != null) await _sendPicked(f!.path!, f.name);
      case 'camera':
        // First-use permission, only now.
        final st = await perms.request(AppPermission.camera);
        if (!st.usable) {
          _snack('Camera permission is off.');
          return;
        }
        final shot = await ImagePicker().pickImage(source: ImageSource.camera);
        if (shot != null) await _sendPicked(shot.path, shot.name);
      case 'mic':
        await _startRecording();
      case 'location':
        final st = await perms.request(AppPermission.location);
        if (!st.usable) {
          _snack('Location permission is off.');
          return;
        }
        try {
          final pos = await Geolocator.getCurrentPosition();
          await widget.state.sendText(
            widget.chat,
            '📍 https://www.openstreetmap.org/?mlat=${pos.latitude}&mlon=${pos.longitude}',
          );
          await _load();
        } catch (_) {
          _snack('Could not get location.');
        }
    }
  }

  Future<void> _sendPicked(String path, String name) async {
    final file = File(path);
    final size = await file.length();
    await widget.state.sendAttachment(
      widget.chat,
      sourcePath: path,
      fileName: name,
      mimeType: lookupMimeType(name),
      size: size,
      caption: _composer.text.trim(),
      replyTo: _replyTo,
    );
    _composer.clear();
    setState(() => _replyTo = null);
    await _load();
  }

  void _snack(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Widget _mediaBubble(Message m) {
    if (!m.hasMedia) return const SizedBox.shrink();
    if (m.isVoice) return _voiceBubble(m);
    final children = <Widget>[];
    if (m.isImage && m.mediaOnDevice) {
      children.add(
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.file(File(m.mediaPath!), width: 240, fit: BoxFit.cover),
        ),
      );
    } else {
      children.add(
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(m.isImage ? Icons.photo : Icons.insert_drive_file),
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                '${m.mediaName}\n${MediaStore.formatBytes(m.mediaSize)}'
                '${m.mediaOnDevice ? ' · on this phone' : ' · tap to download'}',
              ),
            ),
          ],
        ),
      );
    }
    return InkWell(
      onTap: () async {
        if (m.mediaOnDevice) {
          await OpenFilex.open(m.mediaPath!);
        } else {
          final ok = await widget.state.downloadMedia(m);
          _snack(ok ? 'Saved to this phone.' : 'Download failed — will retry.');
          await _load();
        }
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
  }

  Future<void> _startRecording() async {
    // Mic permission at first use only.
    final st = await widget.state.permissions.request(AppPermission.microphone);
    if (!st.usable) {
      _snack('Microphone permission is off.');
      return;
    }
    if (!await _recorder.start()) {
      _snack('Could not start recording.');
      return;
    }
    _recordTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (mounted) setState(() {});
    });
    if (mounted) setState(() {});
  }

  Future<void> _stopAndSendVoice() async {
    _recordTimer?.cancel();
    final result = await _recorder.stop();
    if (mounted) setState(() {});
    if (result == null) {
      _snack('Voice note too short.');
      return;
    }
    final size = await File(result.path).length();
    await widget.state.sendAttachment(
      widget.chat,
      sourcePath: result.path,
      fileName: 'voice-${DateTime.now().millisecondsSinceEpoch}.m4a',
      mimeType: 'audio/mp4',
      size: size,
      replyTo: _replyTo,
      durationMs: result.durationMs,
      peaks: result.peaks,
    );
    setState(() => _replyTo = null);
    await _load();
  }

  Future<void> _cancelRecording() async {
    _recordTimer?.cancel();
    await _recorder.cancel();
    if (mounted) setState(() {});
  }

  String _fmtDuration(int ms) {
    final s = (ms / 1000).round();
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  Widget _waveform(List<int> peaks, {double progress = 0}) {
    final bars = peaks.isEmpty ? List.filled(40, 18) : peaks;
    return SizedBox(
      height: 28,
      width: 150,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (var i = 0; i < bars.length; i++)
            Expanded(
              child: Container(
                margin: const EdgeInsets.symmetric(horizontal: 0.5),
                height: 4 + bars[i] / 100 * 24,
                decoration: BoxDecoration(
                  color: i / bars.length <= progress
                      ? XColors.burntOrange
                      : Colors.grey,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _voiceBubble(Message m) {
    final playing = _player.playingId == m.id && _player.isPlaying;
    final progress =
        _player.playingId == m.id && _player.duration.inMilliseconds > 0
        ? _player.position.inMilliseconds / _player.duration.inMilliseconds
        : 0.0;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        IconButton(
          icon: Icon(playing ? Icons.pause_circle : Icons.play_circle),
          tooltip: playing ? 'Pause voice note' : 'Play voice note',
          onPressed: () async {
            if (m.mediaOnDevice) {
              await _player.toggle(m.id, m.mediaPath!);
            } else {
              final ok = await widget.state.downloadMedia(m);
              _snack(ok ? 'Saved to this phone.' : 'Download failed.');
              await _load();
            }
          },
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _waveform(m.peaks, progress: progress),
            Text(
              m.mediaOnDevice
                  ? _fmtDuration(m.durationMs)
                  : '${_fmtDuration(m.durationMs)} · tap play to download',
              style: const TextStyle(fontSize: 12),
            ),
          ],
        ),
      ],
    );
  }

  Widget _reactionChips(Message m) {
    final mine = _reactions.where((r) => r.targetId == m.id).toList();
    if (mine.isEmpty) return const SizedBox.shrink();
    final counts = <String, int>{};
    for (final r in mine) {
      counts[r.emoji] = (counts[r.emoji] ?? 0) + 1;
    }
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 4,
        children: [
          for (final e in counts.entries)
            InkWell(
              onTap: () async {
                await widget.state.toggleReaction(_chat, m, e.key);
                await _load();
              },
              child: Chip(
                label: Text('${e.key} ${e.value}'),
                visualDensity: VisualDensity.compact,
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _messageActions(Message message) async {
    final canDeleteEveryone = GroupMetaProtocol.canDeleteForEveryone(
      mine: message.mine,
      iAmAdmin: _iAmAdmin,
      messageAtMs: message.createdAt,
      nowMs: DateTime.now().millisecondsSinceEpoch,
      alreadyDeleted: message.deleted,
    );
    final canEdit =
        message.mine &&
        !message.hasMedia &&
        !message.deleted &&
        DateTime.now().millisecondsSinceEpoch - message.createdAt <
            15 * 60 * 1000;
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!message.deleted)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      for (final emoji in ['❤️', '😂', '😮', '😢', '🙏', '👍'])
                        InkWell(
                          onTap: () => Navigator.pop(context, 'react:$emoji'),
                          child: Text(
                            emoji,
                            style: const TextStyle(fontSize: 28),
                          ),
                        ),
                    ],
                  ),
                ),
              if (!message.deleted)
                ListTile(
                  leading: const Icon(Icons.reply),
                  title: const Text('Reply'),
                  onTap: () => Navigator.pop(context, 'reply'),
                ),
              if (canEdit)
                ListTile(
                  leading: const Icon(Icons.edit),
                  title: const Text('Edit'),
                  onTap: () => Navigator.pop(context, 'edit'),
                ),
              if (!message.deleted)
                ListTile(
                  leading: Icon(
                    message.starred ? Icons.star : Icons.star_border,
                  ),
                  title: Text(message.starred ? 'Unstar' : 'Star'),
                  onTap: () => Navigator.pop(context, 'star'),
                ),
              if (!message.deleted)
                ListTile(
                  leading: const Icon(Icons.push_pin),
                  title: Text(message.pinned ? 'Unpin' : 'Pin'),
                  onTap: () => Navigator.pop(context, 'pin'),
                ),
              if (canDeleteEveryone)
                ListTile(
                  leading: const Icon(Icons.delete_forever),
                  title: const Text('Delete for everyone'),
                  onTap: () => Navigator.pop(context, 'everyone'),
                ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: const Text('Delete for me'),
                onTap: () => Navigator.pop(context, 'me'),
              ),
            ],
          ),
        ),
      ),
    );
    if (choice == null || !mounted) return;
    try {
      if (choice.startsWith('react:')) {
        await widget.state.toggleReaction(_chat, message, choice.substring(6));
      } else if (choice == 'reply') {
        setState(() => _replyTo = message);
        return;
      } else if (choice == 'edit') {
        await _editMessage(message);
        return;
      } else if (choice == 'star') {
        await widget.state.toggleStar(message);
      } else if (choice == 'pin') {
        await widget.state.togglePin(_chat, message);
      } else if (choice == 'everyone') {
        await widget.state.groups.deleteForEveryone(_chat.id, message);
        _snack('Message deleted for everyone.');
      } else if (choice == 'me') {
        await widget.state.deleteMessageForMe(message);
      }
    } on StateError catch (e) {
      _snack(e.message);
    }
    await _load();
  }

  Future<void> _editMessage(Message message) async {
    final controller = TextEditingController(text: message.body);
    final text = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Edit message'),
        content: TextField(controller: controller, autofocus: true),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (text == null || !mounted) return;
    try {
      await widget.state.editMessage(_chat, message, text);
    } on StateError catch (e) {
      _snack(e.message);
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      appBar: AppBar(
        title: InkWell(
          onTap: _chat.kind == ChatKind.group
              ? () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        GroupInfoScreen(state: widget.state, chat: _chat),
                  ),
                )
              : null,
          child: Row(
            children: [
              if (_chat.kind == ChatKind.group) ...[
                GroupAvatar(name: _chat.title, logo: _chat.logo, radius: 20),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_chat.title, overflow: TextOverflow.ellipsis),
                    Text(
                      widget.state.typingNames(_chat.id).isNotEmpty
                          ? '${widget.state.typingNames(_chat.id).join(', ')} typing…'
                          : widget.state.onlineCount(_chat.id) > 0 &&
                                _chat.kind == ChatKind.group
                          ? '${widget.state.onlineCount(_chat.id)} online'
                          : switch (_chat.kind) {
                              ChatKind.group =>
                                _chat.left
                                    ? 'You left this group'
                                    : _chat.joinState == 'waiting'
                                    ? 'Waiting for approval'
                                    : _memberCount > 0
                                    ? '$_memberCount members'
                                    : 'Group',
                              ChatKind.dm =>
                                _chat.username != null
                                    ? '@${_chat.username}'
                                    : 'Direct message',
                              ChatKind.saved => 'Only you can see these',
                            },
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white70,
                      ),
                    ),
                  ],
                ),
              ),
              if (_chat.kind == ChatKind.group && _chat.disappearMs > 0)
                const Icon(Icons.timer, size: 18, color: Colors.white70),
            ],
          ),
        ),
      ),
      body: Column(
        children: [
          if (_chat.left)
            const MaterialBanner(
              content: Text(
                'You left this group. You will not receive new '
                'messages. Delete it from group info to remove '
                'it from this phone.',
              ),
              actions: [SizedBox.shrink()],
            )
          else if (_chat.joinState == 'waiting' ||
              _chat.joinState == 'declined')
            MaterialBanner(
              content: Text(
                _chat.joinState == 'declined'
                    ? 'An admin declined your request to join. '
                          'You can ask again after 24 hours.'
                    : 'Waiting for an admin to approve you. You '
                          'can read and send messages once approved.',
              ),
              actions: const [SizedBox.shrink()],
            )
          else if (widget.chat.kind == ChatKind.dm)
            const MaterialBanner(
              content: Text(
                'Direct messages are end-to-end encrypted '
                '(Signal). Locked messages are waiting for the '
                "sender's key.",
              ),
              actions: [SizedBox.shrink()],
            )
          else if (widget.chat.kind == ChatKind.group)
            const MaterialBanner(
              content: Text(
                'Group messages are end-to-end encrypted '
                '(Signal). Locked messages are waiting for the '
                "sender's key.",
              ),
              actions: [SizedBox.shrink()],
            ),
          if (_pinned.isNotEmpty)
            MaterialBanner(
              leading: const Icon(Icons.push_pin),
              content: Text(
                'Pinned: ${AppState.snippetOf(_pinned.last)}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              actions: const [SizedBox.shrink()],
            ),
          Expanded(
            child: _messages.isEmpty
                ? const Center(child: Text('No messages yet. Say hello!'))
                : ListView.builder(
                    controller: _scroll,
                    padding: const EdgeInsets.all(12),
                    itemCount: _messages.length,
                    itemBuilder: (context, i) {
                      final m = _messages[i];
                      return Align(
                        alignment: m.mine
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: GestureDetector(
                          onLongPress: () => _messageActions(m),
                          child: Container(
                            margin: const EdgeInsets.symmetric(vertical: 3),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            constraints: BoxConstraints(
                              maxWidth: MediaQuery.sizeOf(context).width * 0.78,
                            ),
                            decoration: BoxDecoration(
                              color: m.mine
                                  ? (dark
                                        ? XColors.darkSurface
                                        : XColors.bubbleMine)
                                  : (dark
                                        ? const Color(0xFF311A47)
                                        : XColors.bubbleTheirs),
                              borderRadius: BorderRadius.circular(18),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (!m.mine &&
                                    widget.chat.kind == ChatKind.group)
                                  Text(
                                    m.sender,
                                    style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                if (!m.deleted && m.replyToSnippet != null)
                                  Container(
                                    margin: const EdgeInsets.only(bottom: 6),
                                    padding: const EdgeInsets.all(8),
                                    decoration: BoxDecoration(
                                      color: Colors.black.withValues(
                                        alpha: 0.06,
                                      ),
                                      borderRadius: BorderRadius.circular(8),
                                      border: const Border(
                                        left: BorderSide(
                                          color: XColors.burntOrange,
                                          width: 3,
                                        ),
                                      ),
                                    ),
                                    child: Text(
                                      '${m.replyToSender ?? ''}\n${m.replyToSnippet}',
                                      maxLines: 3,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                  ),
                                if (m.deleted)
                                  Text(
                                    m.deletedBy != null &&
                                            m.deletedBy!.isNotEmpty &&
                                            !m.mine
                                        ? '🚫 This message was deleted by '
                                              '${m.deletedBy}'
                                        : '🚫 This message was deleted',
                                    style: const TextStyle(
                                      fontStyle: FontStyle.italic,
                                    ),
                                  )
                                else ...[
                                  _mediaBubble(m),
                                  if (m.body.isNotEmpty)
                                    Text(
                                      m.body,
                                      style: m.locked
                                          ? const TextStyle(
                                              fontStyle: FontStyle.italic,
                                            )
                                          : null,
                                    ),
                                ],
                                if (!m.deleted) _reactionChips(m),
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (m.edited && !m.deleted)
                                      const Text(
                                        'Edited ',
                                        style: TextStyle(fontSize: 11),
                                      ),
                                    if (m.starred)
                                      const Icon(Icons.star, size: 13),
                                    if (m.pinned)
                                      const Icon(Icons.push_pin, size: 13),
                                  ],
                                ),
                                if (m.mine && !m.deleted) ...[
                                  const SizedBox(height: 2),
                                  Icon(
                                    m.status == MessageStatus.sent
                                        ? Icons.done_all
                                        : Icons.schedule,
                                    size: 14,
                                    semanticLabel: m.status.name,
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
          if (_replyTo != null)
            ListTile(
              dense: true,
              leading: const Icon(Icons.reply),
              title: Text('Reply to ${_replyTo!.sender}'),
              subtitle: Text(
                AppState.snippetOf(_replyTo!),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: IconButton(
                icon: const Icon(Icons.close),
                onPressed: () => setState(() => _replyTo = null),
              ),
            ),
          if (_recorder.recording)
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Row(
                  children: [
                    const Icon(Icons.fiber_manual_record, color: Colors.red),
                    const SizedBox(width: 8),
                    Text(_fmtDuration(_recorder.elapsed.inMilliseconds)),
                    const SizedBox(width: 8),
                    Expanded(child: _waveform(_recorder.livePeaks)),
                    IconButton(
                      icon: const Icon(Icons.delete_outline),
                      tooltip: 'Cancel recording',
                      onPressed: _cancelRecording,
                    ),
                    IconButton.filled(
                      icon: const Icon(Icons.send),
                      tooltip: 'Send voice note',
                      onPressed: _stopAndSendVoice,
                    ),
                  ],
                ),
              ),
            )
          else if (!_chat.left &&
              _chat.joinState != 'waiting' &&
              _chat.joinState != 'declined')
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 10, 10),
                child: Row(
                  children: [
                    IconButton(
                      onPressed: _attachSheet,
                      icon: const Icon(Icons.attach_file),
                      tooltip: 'Attach photo, file, camera, location',
                    ),
                    Expanded(
                      child: TextField(
                        controller: _composer,
                        minLines: 1,
                        maxLines: 5,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _send(),
                        decoration: const InputDecoration(
                          hintText: 'Message',
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (_composerEmpty)
                      IconButton.filled(
                        onPressed: _startRecording,
                        icon: const Icon(Icons.mic),
                        tooltip: 'Record voice note',
                      )
                    else
                      IconButton.filled(
                        onPressed: _send,
                        icon: const Icon(Icons.send),
                        tooltip: 'Send',
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}
