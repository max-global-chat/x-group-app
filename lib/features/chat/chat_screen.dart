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
import '../../data/image_compressor.dart';
import '../../data/permission_service.dart';
import '../../data/voice_service.dart';
import '../group/group_avatar.dart';
import '../group/group_info_screen.dart';
import '../privacy/report_dialog.dart';
import '../../data/privacy/app_lock_service.dart';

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
  Map<String, List<PollVote>> _pollVotes = const {};
  Message? _replyTo;
  int _memberCount = 0;
  int _pendingCount = 0;
  bool _iAmAdmin = false;
  final _recorder = VoiceRecorder();
  final _player = VoicePlayer();
  Timer? _recordTimer;
  bool _composerEmpty = true;
  bool _viewOnceNext = false;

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
    final pending = await widget.state.pendingForChat(widget.chat.id);
    final reactions = await widget.state.reactions(widget.chat.id);
    final pinned = await widget.state.pinned(widget.chat.id);
    final pollVotes = <String, List<PollVote>>{};
    for (final m in messages.where((m) => m.isPoll)) {
      pollVotes[m.id] = await widget.state.pollVotes(m);
    }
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
      _pendingCount = pending;
      _messages = messages;
      _reactions = reactions;
      _pinned = pinned;
      _pollVotes = pollVotes;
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
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.timer_outlined),
                title: const Text('View once'),
                subtitle: const Text(
                  'Photo/video can be opened once, then it disappears',
                ),
                value: _viewOnceNext,
                onChanged: (v) => setSheetState(() => _viewOnceNext = v),
              ),
            ListTile(
              leading: const Icon(Icons.photo),
              title: const Text('Photo / video'),
              subtitle: const Text(ImageTargets.mediaGuidance),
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
              leading: const Icon(Icons.poll),
              title: const Text('Poll'),
              onTap: () => Navigator.pop(context, 'poll'),
            ),
              ListTile(
                leading: const Icon(Icons.location_on),
                title: const Text('Location'),
                onTap: () => Navigator.pop(context, 'location'),
              ),
            ],
          ),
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
        if (picked != null) {
          await _sendPicked(picked.path, picked.name, viewOnce: _viewOnceNext);
        }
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
        if (shot != null) {
          await _sendPicked(shot.path, shot.name, viewOnce: _viewOnceNext);
        }
      case 'poll':
        await _createPoll();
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

  Future<void> _createPoll() async {
    final question = TextEditingController();
    final options = [TextEditingController(), TextEditingController()];
    var allowMultiple = true;
    var voterVis = 'everyone';
    var endChoice = 0;
    final create = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setLocal) => AlertDialog(
          title: const Text('Create poll'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: question,
                  maxLength: 255,
                  decoration: const InputDecoration(labelText: 'Question'),
                ),
                for (var i = 0; i < options.length; i++)
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: options[i],
                          maxLength: 100,
                          decoration: InputDecoration(
                            labelText: 'Option ${i + 1}',
                          ),
                        ),
                      ),
                      if (options.length > 2)
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => setLocal(() => options.removeAt(i)),
                        ),
                    ],
                  ),
                if (options.length < 12)
                  TextButton.icon(
                    onPressed: () =>
                        setLocal(() => options.add(TextEditingController())),
                    icon: const Icon(Icons.add),
                    label: const Text('Add option'),
                  ),
                SwitchListTile(
                  title: const Text('Allow multiple answers'),
                  value: allowMultiple,
                  onChanged: (v) => setLocal(() => allowMultiple = v),
                ),
                DropdownButtonFormField<String>(
                  initialValue: voterVis,
                  decoration: const InputDecoration(
                    labelText: 'Who can see who voted',
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: 'everyone',
                      child: Text('Everyone'),
                    ),
                    DropdownMenuItem(value: 'onlyme', child: Text('Only me')),
                    DropdownMenuItem(
                      value: 'nobody',
                      child: Text('Nobody (anonymous)'),
                    ),
                  ],
                  onChanged: (v) => setLocal(() => voterVis = v ?? 'everyone'),
                ),
                DropdownButtonFormField<int>(
                  initialValue: endChoice,
                  decoration: const InputDecoration(labelText: 'Ends'),
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('No end')),
                    DropdownMenuItem(value: 3600000, child: Text('In 1 hour')),
                    DropdownMenuItem(value: 86400000, child: Text('In 1 day')),
                    DropdownMenuItem(
                      value: 604800000,
                      child: Text('In 1 week'),
                    ),
                  ],
                  onChanged: (v) => setLocal(() => endChoice = v ?? 0),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Create'),
            ),
          ],
        ),
      ),
    );
    if (create != true || !mounted) return;
    try {
      await widget.state.sendPoll(
        widget.chat,
        question: question.text,
        options: options.map((c) => c.text).toList(),
        allowMultiple: allowMultiple,
        voterVis: voterVis,
        endAt: endChoice == 0
            ? 0
            : DateTime.now().millisecondsSinceEpoch + endChoice,
      );
      await _load();
    } catch (e) {
      _snack('$e'.replaceFirst('Invalid argument(s): ', ''));
    }
  }

  Widget _pollBubble(Message m) {
    final poll = m.poll!;
    final votes = _pollVotes[m.id] ?? const <PollVote>[];
    final counts = List<int>.filled(poll.options.length, 0);
    var totalVotes = 0;
    for (final v in votes) {
      for (final idx in v.options) {
        if (idx >= 0 && idx < counts.length) {
          counts[idx]++;
          totalVotes++;
        }
      }
    }
    final ended = poll.endedAtTime(DateTime.now().millisecondsSinceEpoch);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '📊 ${poll.question}',
          style: const TextStyle(fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        for (var i = 0; i < poll.options.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: InkWell(
              onTap: ended
                  ? null
                  : () async {
                      await widget.state.toggleVote(widget.chat, m, i);
                      await _load();
                    },
              child: Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  border: Border.all(color: XColors.burntOrange),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(child: Text(poll.options[i])),
                        Text(
                          '${counts[i]} · ${totalVotes == 0 ? 0 : (100 * counts[i] / totalVotes).round()}%',
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    LinearProgressIndicator(
                      value: totalVotes == 0 ? 0 : counts[i] / totalVotes,
                    ),
                  ],
                ),
              ),
            ),
          ),
        Text(
          '$totalVotes votes · ${votes.length} voters'
          '${poll.anonymous ? ' · Anonymous' : ''}'
          '${ended ? ' · Poll ended' : ''}',
          style: const TextStyle(fontSize: 12),
        ),
        Row(
          children: [
            if (poll.canViewVotes(isCreator: m.mine))
              TextButton(
                onPressed: () => _viewVotes(m, votes),
                child: const Text('View votes'),
              ),
            if (m.mine && !ended)
              TextButton(
                onPressed: () async {
                  await widget.state.endPoll(widget.chat, m);
                  await _load();
                },
                child: const Text('End poll'),
              ),
          ],
        ),
      ],
    );
  }

  Future<void> _viewVotes(Message m, List<PollVote> votes) async {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Votes'),
        content: SizedBox(
          width: double.maxFinite,
          child: votes.isEmpty
              ? const Text('No votes yet.')
              : ListView(
                  shrinkWrap: true,
                  children: [
                    for (final v in votes)
                      ListTile(
                        title: Text(v.byName),
                        subtitle: Text(
                          v.options
                              .where((i) => i < m.poll!.options.length)
                              .map((i) => m.poll!.options[i])
                              .join(', '),
                        ),
                      ),
                  ],
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _dmInfo() async {
    final safety = await widget.state.safetyNumber(_chat);
    final changed = await widget.state.identityChangedFor(_chat);
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(_chat.title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (_chat.username != null) Text('@${_chat.username}'),
            if (_chat.code != null) Text('Code ${_chat.code}'),
            const SizedBox(height: 12),
            if (changed)
              const Text(
                '⚠️ Safety number changed — confirm with this person '
                'that this is still their device.',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
            const SizedBox(height: 8),
            const Text('Safety number'),
            SelectableText(
              safety ??
                  'Waiting for their encryption key. It appears once '
                      'you exchange messages.',
              style: const TextStyle(fontFamily: 'monospace'),
            ),
            const SizedBox(height: 8),
            const Text(
              'Compare it with the other person to be sure you are '
              'talking to the right device.',
            ),
            const Divider(),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.timer_outlined),
              title: const Text('Disappearing messages'),
              subtitle: Text(
                GroupMetaProtocol.disappearLabel(_chat.disappearMs),
              ),
              onTap: () async {
                Navigator.pop(context);
                await _disappearSheet();
              },
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(
                _chat.lockedChat ? Icons.lock_open : Icons.lock,
              ),
              title: Text(_chat.lockedChat ? 'Unlock chat' : 'Lock chat'),
              onTap: () async {
                Navigator.pop(context);
                try {
                  await widget.state.setChatLocked(
                    _chat,
                    !_chat.lockedChat,
                  );
                } on StateError catch (e) {
                  _snack(e.message);
                }
                await _load();
              },
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Media visibility'),
              subtitle: Text(switch (_chat.mediaVisibility) {
                'show' => 'Show in gallery',
                'hide' => 'Keep only in X Group',
                _ => 'Use app default',
              }),
              onTap: () async {
                Navigator.pop(context);
                await _mediaSettingsSheet();
              },
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.download_outlined),
              title: const Text('Auto-download media'),
              subtitle: Text(switch (_chat.autoDownload) {
                'always' => 'Always',
                'never' => 'Never — tap to download',
                _ => 'Use app default',
              }),
              onTap: () async {
                Navigator.pop(context);
                await _mediaSettingsSheet();
              },
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.block),
              title: Text(
                widget.state.isBlockedChat(_chat) ? 'Unblock' : 'Block',
              ),
              onTap: () async {
                Navigator.pop(context);
                await confirmBlock(context, widget.state, _chat);
                await _load();
              },
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: const Icon(Icons.report_outlined),
              title: const Text('Report'),
              onTap: () async {
                Navigator.pop(context);
                await showReportDialog(context, widget.state, chat: _chat);
                await _load();
              },
            ),
          ],
        ),
        actions: [
          if (changed)
            TextButton(
              onPressed: () async {
                await widget.state.confirmIdentity(_chat);
                if (context.mounted) Navigator.pop(context);
              },
              child: const Text('Confirm identity'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  Future<void> _mediaSettingsSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const ListTile(title: Text('Media in this chat')),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: Text('Gallery visibility'),
              ),
              RadioGroup<String>(
                groupValue: _chat.mediaVisibility,
                onChanged: (v) async {
                  await widget.state.setMediaVisibility(_chat, v!);
                  setSheetState(() {});
                  await _load();
                },
                child: Column(
                  children: [
                    for (final (value, label) in const [
                      ('default', 'Use app default'),
                      ('show', 'Show in gallery'),
                      ('hide', 'Keep only in X Group'),
                    ])
                      RadioListTile<String>(
                        value: value,
                        title: Text(label),
                      ),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: Text('Auto-download'),
              ),
              RadioGroup<String>(
                groupValue: _chat.autoDownload,
                onChanged: (v) async {
                  await widget.state.setChatAutoDownload(_chat, v!);
                  setSheetState(() {});
                  await _load();
                },
                child: Column(
                  children: [
                    for (final (value, label) in const [
                      ('default', 'Use app default'),
                      ('always', 'Always'),
                      ('never', 'Never — tap to download'),
                    ])
                      RadioListTile<String>(
                        value: value,
                        title: Text(label),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await _load();
  }

  Future<void> _disappearSheet() async {
    final choice = await showModalBottomSheet<int>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              title: Text('Disappearing messages'),
              subtitle: Text(
                'New messages disappear after the timer. '
                'Older messages stay.',
              ),
            ),
            for (final ms in GroupMetaProtocol.disappearValues)
              ListTile(
                title: Text(GroupMetaProtocol.disappearLabel(ms)),
                trailing: _chat.disappearMs == ms
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.pop(context, ms),
              ),
          ],
        ),
      ),
    );
    if (choice == null || choice == _chat.disappearMs) return;
    await widget.state.setDmDisappear(_chat, choice);
    _snack(
      choice == 0
          ? 'Disappearing messages off.'
          : 'New messages will disappear after '
                '${GroupMetaProtocol.disappearLabel(choice)}.',
    );
    await _load();
  }

  Future<void> _sendPicked(String path, String name,
      {bool viewOnce = false}) async {
    var file = File(path);
    var sendName = name;
    // Photos: auto-resize/compress like WhatsApp, show size.
    // Other files (and unreadable images) send as-is, explained.
    final mime = lookupMimeType(name) ?? '';
    if (mime.startsWith('image/')) {
      final bytes = await file.readAsBytes();
      final compressed = ImageCompressor.compress(bytes, ImageTargets.media);
      if (compressed != null && compressed.bytes.length < bytes.length) {
        final tmp = File(
          '${Directory.systemTemp.path}/xg_${DateTime.now().millisecondsSinceEpoch}.jpg',
        );
        await tmp.writeAsBytes(compressed.bytes);
        file = tmp;
        sendName = name.replaceAll(RegExp(r'\.[^.]+$'), '.jpg');
        _snack(
          'Photo resized to ${compressed.width}×${compressed.height}, '
          '${compressed.sizeLabel} (was '
          '${CompressedImage.formatSize(bytes.length)}).',
        );
      }
    }
    final size = await file.length();
    path = file.path;
    name = sendName;
    try {
      await widget.state.sendAttachment(
        widget.chat,
        sourcePath: path,
        fileName: name,
        mimeType: lookupMimeType(name),
        size: size,
        caption: _composer.text.trim(),
        replyTo: _replyTo,
        viewOnce: viewOnce,
      );
    } on ArgumentError catch (e) {
      _snack(e.message.toString());
      return;
    } on StateError catch (e) {
      _snack(e.message);
      return;
    } finally {
      if (mounted) setState(() => _viewOnceNext = false);
    }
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
    if (m.viewOnce) return _viewOnceBubble(m);
    if (!m.hasMedia) return const SizedBox.shrink();
    if (m.isVoice) return _voiceBubble(m);
    final children = <Widget>[];
    if (m.isImage && m.mediaOnDevice) {
      children.add(
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.file(
            File(m.mediaPath!),
            width: 240,
            fit: BoxFit.cover,
            // Decode at display size, not full camera resolution.
            cacheWidth: 720,
          ),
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

  Widget _viewOnceBubble(Message m) {
    final opened = m.viewOnceOpened;
    final label = m.mine
        ? opened
              ? 'View once · opened'
              : 'View once · sent'
        : opened
        ? 'View once · opened'
        : 'View once ${m.isImage ? 'photo' : 'video'} · tap to view';
    return InkWell(
      onTap: m.mine || opened ? null : () => _openViewOnce(m),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(opened ? Icons.timer_off_outlined : Icons.timer_outlined),
          const SizedBox(width: 8),
          Flexible(child: Text(label)),
        ],
      ),
    );
  }

  Future<void> _openViewOnce(Message m) async {
    var message = m;
    if (!message.mediaOnDevice) {
      final ok = await widget.state.downloadMedia(message);
      if (!ok) {
        _snack('Download failed — will retry.');
        return;
      }
      await _load();
      message =
          _messages.where((x) => x.id == m.id).firstOrNull ?? message;
      if (!message.mediaOnDevice) return;
    }
    if (!mounted) return;
    // Screenshot/recents protection while it is on screen.
    await SecureWindow.setSecure(true);
    if (!mounted) return;
    try {
      if (message.isImage) {
        await showDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (context) => Dialog.fullscreen(
            backgroundColor: Colors.black,
            child: Stack(
              children: [
                Center(
                  child: Image.file(
                    File(message.mediaPath!),
                    fit: BoxFit.contain,
                  ),
                ),
                if (message.body.isNotEmpty)
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: 32,
                    child: Text(
                      message.body,
                      style: const TextStyle(color: Colors.white),
                      textAlign: TextAlign.center,
                    ),
                  ),
                Positioned(
                  top: 8,
                  right: 8,
                  child: IconButton(
                    icon: const Icon(Icons.close, color: Colors.white),
                    onPressed: () => Navigator.pop(context),
                  ),
                ),
              ],
            ),
          ),
        );
      } else {
        await OpenFilex.open(message.mediaPath!);
      }
    } finally {
      await SecureWindow.setSecure(widget.state.appLock.enabled);
      // Burn this copy + opened receipt to the sender.
      await widget.state.consumeViewOnce(message);
      await _load();
    }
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
              if (!message.mine && !message.deleted)
                ListTile(
                  leading: const Icon(Icons.report_outlined),
                  title: const Text('Report'),
                  onTap: () => Navigator.pop(context, 'report'),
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
      } else if (choice == 'report') {
        await showReportDialog(
          context,
          widget.state,
          chat: _chat,
          message: message,
        );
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
              : _chat.kind == ChatKind.dm
              ? _dmInfo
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
              if (_chat.disappearMs > 0)
                const Icon(Icons.timer, size: 18, color: Colors.white70),
            ],
          ),
        ),
      ),
      body: Column(
        children: [
          if (_pendingCount > 0)
            MaterialBanner(
              leading: const Icon(Icons.schedule_send),
              content: Text(
                '$_pendingCount message${_pendingCount == 1 ? '' : 's'} '
                'waiting to send. They retry automatically — '
                'check your connection if this stays.',
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    await widget.state.retryOutbox();
                    await _load();
                  },
                  child: const Text('Retry now'),
                ),
              ],
            ),
          if (widget.state.isBlockedChat(_chat))
            MaterialBanner(
              content: const Text(
                'You blocked this person. They cannot message '
                'you and are not told.',
              ),
              actions: [
                TextButton(
                  onPressed: () async {
                    await confirmBlock(context, widget.state, _chat);
                    await _load();
                  },
                  child: const Text('Unblock'),
                ),
              ],
            )
          else if (_chat.left)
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
                    // Perf: bounded cache, no keep-alives — long
                    // histories scroll smoothly on low-end phones.
                    cacheExtent: 900,
                    addAutomaticKeepAlives: false,
                    padding: const EdgeInsets.all(12),
                    itemCount: _messages.length,
                    itemBuilder: (context, i) {
                      final m = _messages[i];
                      return Align(
                        alignment: m.mine
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Semantics(
                          label:
                              '${m.mine ? 'You' : m.sender}: '
                              '${m.deleted ? 'message deleted' : m.body}',
                          hint: 'Long press for message options',
                          child: GestureDetector(
                            onLongPress: () => _messageActions(m),
                            child: Container(
                              margin: const EdgeInsets.symmetric(vertical: 3),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 10,
                              ),
                              constraints: BoxConstraints(
                                maxWidth:
                                    MediaQuery.sizeOf(context).width * 0.78,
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
                                    if (m.isPoll && !m.deleted) _pollBubble(m),
                                    if (m.body.isNotEmpty && !m.isPoll)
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
                                      m.status != MessageStatus.sent
                                          ? Icons.schedule
                                          : m.deliveredAt != null ||
                                                m.readAt != null
                                          ? Icons.done_all
                                          : Icons.done,
                                      size: 14,
                                      color: m.readAt != null
                                          ? const Color(0xFF53BDEB)
                                          : null,
                                      semanticLabel: m.readAt != null
                                          ? 'read'
                                          : m.deliveredAt != null
                                          ? 'delivered'
                                          : m.status.name,
                                    ),
                                  ],
                                ],
                              ),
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
              !widget.state.isBlockedChat(_chat) &&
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
