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
  int _memberCount = 0;
  bool _iAmAdmin = false;

  /// Live chat row (name/logo/muted/left change under us).
  Chat get _chat =>
      widget.state.chats.where((c) => c.id == widget.chat.id).firstOrNull ??
      widget.chat;

  @override
  void initState() {
    super.initState();
    widget.state.addListener(_load);
    _load();
  }

  @override
  void dispose() {
    widget.state.removeListener(_load);
    widget.state.closedChat(widget.chat.id);
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final messages = await widget.state.messages(widget.chat.id);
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
      await widget.state.sendText(widget.chat, text);
      _composer.clear();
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
        final st = await perms.request(AppPermission.microphone);
        _snack(
          st.usable
              ? 'Microphone allowed — voice recording lands in the next slice.'
              : 'Microphone permission is off.',
        );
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
    );
    _composer.clear();
    await _load();
  }

  void _snack(String text) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
    }
  }

  Widget _mediaBubble(Message m) {
    if (!m.hasMedia) return const SizedBox.shrink();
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

  Future<void> _messageActions(Message message) async {
    final canDeleteEveryone = GroupMetaProtocol.canDeleteForEveryone(
      mine: message.mine,
      iAmAdmin: _iAmAdmin,
      messageAtMs: message.createdAt,
      nowMs: DateTime.now().millisecondsSinceEpoch,
      alreadyDeleted: message.deleted,
    );
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (canDeleteEveryone)
              ListTile(
                leading: const Icon(Icons.delete_forever),
                title: const Text('Delete for everyone'),
                subtitle: const Text(
                  'Replaces this message with "This message was '
                  'deleted" for everyone in the group.',
                ),
                onTap: () => Navigator.pop(context, 'everyone'),
              ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete for me'),
              subtitle: const Text('Removes it only from this phone.'),
              onTap: () => Navigator.pop(context, 'me'),
            ),
          ],
        ),
      ),
    );
    if (choice == 'everyone') {
      try {
        await widget.state.groups.deleteForEveryone(_chat.id, message);
        _snack('Message deleted for everyone.');
      } on StateError catch (e) {
        _snack(e.message);
      }
      await _load();
    } else if (choice == 'me') {
      await widget.state.deleteMessageForMe(message);
      await _load();
    }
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
                      switch (_chat.kind) {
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
                'Direct messages are end-to-end encrypted. '
                'Encryption is not in this build yet, so messages '
                'you send here are held on this phone, not sent '
                'as plain text.',
              ),
              actions: [SizedBox.shrink()],
            )
          else if (widget.chat.kind == ChatKind.group)
            const MaterialBanner(
              content: Text(
                'Group encryption is not in this build yet — '
                'messages you send here are not encrypted. '
                'Locked messages were encrypted by the sender.',
              ),
              actions: [SizedBox.shrink()],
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
          if (!_chat.left &&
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
