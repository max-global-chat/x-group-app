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
import 'chat_ui.dart';
import '../group/group_info_screen.dart';

/// Hook for Contact/Event/Stickers attach actions. Worker 2 can
/// pass these to open the real flows; until then the placeholder
/// screen shows. Returning normally keeps the chat open.
typedef AttachHook = Future<void> Function(BuildContext context, Chat chat);

class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.state,
    required this.chat,
    this.onContactAttach,
    this.onEventAttach,
    this.onStickersAttach,
  });
  final AppState state;
  final Chat chat;
  final AttachHook? onContactAttach;
  final AttachHook? onEventAttach;
  final AttachHook? onStickersAttach;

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
    final strings = widget.state.strings;
    // Recent media: photos from this chat already on this phone,
    // newest first, de-duplicated. Tapping re-sends via the normal
    // encrypted attachment path.
    final recent = <String>[];
    for (final m in _messages.reversed) {
      if (m.isImage && m.mediaOnDevice && !recent.contains(m.mediaPath)) {
        recent.add(m.mediaPath!);
        if (recent.length >= 12) break;
      }
    }
    final choice = await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => AttachSheet(
        strings: strings,
        recentMediaPaths: recent,
        onAction: (action) => Navigator.pop(sheetContext, action),
        onRecentMedia: (path) => Navigator.pop(sheetContext, path),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice is String) {
      // Recent-media tap: re-send that on-device photo.
      await _sendPicked(choice, choice.split('/').last);
      return;
    }
    switch (choice as AttachAction) {
      case AttachAction.gallery:
        await _pickGallery();
      case AttachAction.document:
        await _pickDocument();
      case AttachAction.camera:
        await _pickCamera();
      case AttachAction.poll:
        await _createPoll();
      case AttachAction.location:
        await _shareLocation();
      case AttachAction.contact:
        await _attachHook(choice, widget.onContactAttach);
      case AttachAction.event:
        await _attachHook(choice, widget.onEventAttach);
      case AttachAction.stickers:
        await _attachHook(choice, widget.onStickersAttach);
    }
  }

  Future<void> _attachHook(AttachAction action, AttachHook? hook) async {
    if (hook != null) {
      await hook(context, _chat);
      await _load();
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AttachPlaceholderScreen(
          action: action,
          strings: widget.state.strings,
        ),
      ),
    );
  }

  Future<void> _pickGallery() async {
    final perms = widget.state.permissions;
    await perms.request(AppPermission.photos);
    await perms.request(AppPermission.videos);
    final picked = await ImagePicker().pickMedia();
    if (picked != null) await _sendPicked(picked.path, picked.name);
  }

  Future<void> _pickDocument() async {
    final result = await FilePicker.platform.pickFiles();
    final f = result?.files.single;
    if (f?.path != null) await _sendPicked(f!.path!, f.name);
  }

  Future<void> _pickCamera() async {
    // First-use permission, only now.
    final st = await widget.state.permissions.request(AppPermission.camera);
    if (!st.usable) {
      _snack('Camera permission is off.');
      return;
    }
    final shot = await ImagePicker().pickImage(source: ImageSource.camera);
    if (shot != null) await _sendPicked(shot.path, shot.name);
  }

  Future<void> _shareLocation() async {
    final st = await widget.state.permissions.request(AppPermission.location);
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

  Future<void> _emojiSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => EmojiPickerSheet(
        onEmoji: (emoji) {
          final selection = _composer.selection;
          final text = _composer.text;
          final start = selection.isValid ? selection.start : text.length;
          final end = selection.isValid ? selection.end : text.length;
          _composer.value = TextEditingValue(
            text: text.replaceRange(start, end, emoji),
            selection: TextSelection.collapsed(offset: start + emoji.length),
          );
          Navigator.pop(sheetContext);
        },
      ),
    );
  }

  Future<void> _wallpaperSheet() async {
    final strings = widget.state.strings;
    final current = ChatWallpaper.parse(widget.state.chatWallpaper);
    final choice = await showModalBottomSheet<ChatWallpaper>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                strings.wallpaper,
                style: Theme.of(sheetContext).textTheme.titleMedium,
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  for (final option in ChatWallpaper.values) ...[
                    Expanded(
                      child: InkWell(
                        key: ValueKey('wallpaper-${option.name}'),
                        borderRadius: BorderRadius.circular(12),
                        onTap: () => Navigator.pop(sheetContext, option),
                        child: Column(
                          children: [
                            Container(
                              height: 84,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(
                                  color: option == current
                                      ? XColors.chatGreen
                                      : Theme.of(
                                          sheetContext,
                                        ).colorScheme.outlineVariant,
                                  width: option == current ? 2.4 : 1,
                                ),
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(11),
                                child: ChatWallpaperBackground(
                                  wallpaper: option,
                                  child: const SizedBox.expand(),
                                ),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(switch (option) {
                              ChatWallpaper.doodle => strings.wallpaperDoodle,
                              ChatWallpaper.plain => strings.wallpaperPlain,
                              ChatWallpaper.marigold =>
                                strings.wallpaperMarigold,
                            }),
                          ],
                        ),
                      ),
                    ),
                    if (option != ChatWallpaper.values.last)
                      const SizedBox(width: 10),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
    if (choice != null) {
      await widget.state.setChatWallpaper(choice.name);
      if (mounted) setState(() {});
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
                  border: Border.all(color: XColors.chatGreen),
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

  Future<void> _sendPicked(String path, String name) async {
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
                      ? XColors.chatGreen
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

  String _timeLabel(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    final hh = t.hour % 12 == 0 ? 12 : t.hour % 12;
    final mm = t.minute.toString().padLeft(2, '0');
    return '$hh:$mm ${t.hour < 12 ? 'am' : 'pm'}';
  }

  String _dateLabel(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final day = DateTime(t.year, t.month, t.day);
    final today = DateTime(now.year, now.month, now.day);
    final strings = widget.state.strings;
    if (day == today) return strings.today;
    if (day == today.subtract(const Duration(days: 1))) {
      return strings.yesterday;
    }
    return '${t.day}/${t.month}/${t.year}';
  }

  Color _senderColor(String name) {
    const palette = [
      Color(0xFFE85D04),
      Color(0xFF00A884),
      Color(0xFF007BFC),
      Color(0xFFFF2E74),
      Color(0xFF7F66FF),
      Color(0xFFB7791F),
    ];
    var hash = 0;
    for (final unit in name.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return palette[hash % palette.length];
  }

  Widget _bubble(Message m, bool dark) {
    final textColor = dark ? const Color(0xFFE9EDEF) : const Color(0xFF111B21);
    final metaColor = dark ? const Color(0xFFB7C5CD) : const Color(0xFF667781);
    return Align(
      alignment: m.mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Semantics(
        label:
            '${m.mine ? 'You' : m.sender}: '
            '${m.deleted ? 'message deleted' : m.body}',
        hint: 'Long press for message options',
        child: GestureDetector(
          onLongPress: () => _messageActions(m),
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: const EdgeInsets.fromLTRB(9, 6, 7, 5),
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * 0.78,
            ),
            decoration: BoxDecoration(
              color: m.mine
                  ? (dark ? XColors.bubbleMineDark : XColors.bubbleMine)
                  : (dark ? XColors.bubbleTheirsDark : XColors.bubbleTheirs),
              borderRadius: BorderRadius.only(
                topLeft: const Radius.circular(8),
                topRight: const Radius.circular(8),
                bottomLeft: Radius.circular(m.mine ? 8 : 2),
                bottomRight: Radius.circular(m.mine ? 2 : 8),
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: dark ? 0.18 : 0.07),
                  blurRadius: 2,
                  offset: const Offset(0, 1),
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!m.mine && widget.chat.kind == ChatKind.group)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(
                      m.sender,
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w700,
                        color: _senderColor(m.sender),
                      ),
                    ),
                  ),
                if (!m.deleted && m.replyToSnippet != null)
                  Container(
                    margin: const EdgeInsets.only(bottom: 6),
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: (dark ? Colors.white : Colors.black).withValues(
                        alpha: 0.07,
                      ),
                      borderRadius: BorderRadius.circular(6),
                      border: const Border(
                        left: BorderSide(color: XColors.chatGreen, width: 3),
                      ),
                    ),
                    child: Text(
                      '${m.replyToSender ?? ''}\n${m.replyToSnippet}',
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: textColor),
                    ),
                  ),
                if (m.deleted)
                  Text(
                    m.deletedBy != null && m.deletedBy!.isNotEmpty && !m.mine
                        ? '🚫 This message was deleted by ${m.deletedBy}'
                        : '🚫 This message was deleted',
                    style: TextStyle(
                      fontStyle: FontStyle.italic,
                      color: textColor,
                    ),
                  )
                else ...[
                  _mediaBubble(m),
                  if (m.isPoll) _pollBubble(m),
                  if (m.body.isNotEmpty && !m.isPoll)
                    Text(
                      m.body,
                      style: TextStyle(
                        fontSize: 15.5,
                        height: 1.25,
                        color: textColor,
                        fontStyle: m.locked ? FontStyle.italic : null,
                      ),
                    ),
                ],
                if (!m.deleted) _reactionChips(m),
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (m.edited && !m.deleted)
                        Text(
                          'Edited ',
                          style: TextStyle(fontSize: 11, color: metaColor),
                        ),
                      if (m.starred)
                        Icon(Icons.star, size: 12, color: metaColor),
                      if (m.pinned)
                        Icon(Icons.push_pin, size: 12, color: metaColor),
                      Text(
                        _timeLabel(m.createdAt),
                        style: TextStyle(fontSize: 11, color: metaColor),
                      ),
                      if (m.mine && !m.deleted) ...[
                        const SizedBox(width: 3),
                        MessageTicks(status: m.status),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final strings = widget.state.strings;
    final subtitleColor = dark ? XColors.mutedDark : const Color(0xFF667781);
    void openInfo() {
      if (_chat.kind == ChatKind.group) {
        Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => GroupInfoScreen(state: widget.state, chat: _chat),
          ),
        );
      } else if (_chat.kind == ChatKind.dm) {
        _dmInfo();
      }
    }

    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: InkWell(
          onTap: _chat.kind == ChatKind.saved ? null : openInfo,
          child: Row(
            children: [
              if (_chat.kind == ChatKind.saved)
                const CircleAvatar(
                  radius: 20,
                  backgroundColor: XColors.chatGreen,
                  child: Icon(Icons.bookmark, color: Colors.white, size: 20),
                )
              else
                GroupAvatar(name: _chat.title, logo: _chat.logo, radius: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      _chat.title,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    Text(
                      widget.state.typingNames(_chat.id).isNotEmpty
                          ? '${widget.state.typingNames(_chat.id).join(', ')} typing…'
                          : widget.state.onlineCount(_chat.id) > 0 &&
                                _chat.kind == ChatKind.group
                          ? '${widget.state.onlineCount(_chat.id)} online'
                          : switch (_chat.kind) {
                              ChatKind.group =>
                                _chat.left
                                    ? strings.youLeftGroup
                                    : _chat.joinState == 'waiting'
                                    ? strings.waitingApproval
                                    : _memberCount > 0
                                    ? '$_memberCount ${strings.members.toLowerCase()}'
                                    : strings.group,
                              ChatKind.dm =>
                                _chat.username != null
                                    ? '@${_chat.username}'
                                    : strings.directMessage,
                              ChatKind.saved => 'Only you can see these',
                            },
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: subtitleColor),
                    ),
                  ],
                ),
              ),
              if (_chat.kind == ChatKind.group && _chat.disappearMs > 0)
                Icon(Icons.timer, size: 18, color: subtitleColor),
            ],
          ),
        ),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            onSelected: (value) {
              if (value == 'wallpaper') {
                _wallpaperSheet();
              } else if (value == 'info') {
                openInfo();
              }
            },
            itemBuilder: (context) => [
              if (_chat.kind != ChatKind.saved)
                PopupMenuItem(
                  value: 'info',
                  child: Text(
                    _chat.kind == ChatKind.group ? 'Group info' : 'Chat info',
                  ),
                ),
              PopupMenuItem(value: 'wallpaper', child: Text(strings.wallpaper)),
            ],
          ),
        ],
      ),
      body: ChatWallpaperBackground(
        wallpaper: ChatWallpaper.parse(widget.state.chatWallpaper),
        child: Column(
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
            else
              const ChatPill(
                icon: Icons.lock,
                label:
                    'Messages are end-to-end encrypted. Locked '
                    'messages are waiting for the sender\'s key.',
              ),
            if (_pinned.isNotEmpty)
              Container(
                width: double.infinity,
                color: dark ? XColors.headerDark : Colors.white,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    const Icon(
                      Icons.push_pin,
                      size: 16,
                      color: XColors.chatGreen,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Pinned: ${AppState.snippetOf(_pinned.last)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: _messages.isEmpty
                  ? const Center(
                      child: ChatPill(label: 'No messages yet. Say hello!'),
                    )
                  : ListView.builder(
                      controller: _scroll,
                      // Perf: bounded cache, no keep-alives — long
                      // histories scroll smoothly on low-end phones.
                      cacheExtent: 900,
                      addAutomaticKeepAlives: false,
                      padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
                      itemCount: _messages.length,
                      itemBuilder: (context, i) {
                        final m = _messages[i];
                        final showDate =
                            i == 0 ||
                            _dateLabel(m.createdAt) !=
                                _dateLabel(_messages[i - 1].createdAt);
                        return Column(
                          children: [
                            if (showDate)
                              ChatPill(label: _dateLabel(m.createdAt)),
                            _bubble(m, dark),
                          ],
                        );
                      },
                    ),
            ),
            if (_replyTo != null)
              Container(
                margin: const EdgeInsets.fromLTRB(10, 4, 10, 0),
                padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
                decoration: BoxDecoration(
                  color: dark ? XColors.composerDark : Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: const Border(
                    left: BorderSide(color: XColors.chatGreen, width: 3),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Reply to ${_replyTo!.sender}',
                            style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              fontSize: 13,
                            ),
                          ),
                          Text(
                            AppState.snippetOf(_replyTo!),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => setState(() => _replyTo = null),
                    ),
                  ],
                ),
              ),
            if (_recorder.recording)
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
                  child: Row(
                    children: [
                      Expanded(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: dark ? XColors.composerDark : Colors.white,
                            borderRadius: BorderRadius.circular(28),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.fiber_manual_record,
                                color: Colors.red,
                                size: 16,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                _fmtDuration(_recorder.elapsed.inMilliseconds),
                              ),
                              const SizedBox(width: 8),
                              Expanded(child: _waveform(_recorder.livePeaks)),
                              IconButton(
                                icon: const Icon(Icons.delete_outline),
                                tooltip: 'Cancel recording',
                                onPressed: _cancelRecording,
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Material(
                        color: XColors.sendGreen,
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _stopAndSendVoice,
                          child: const SizedBox(
                            width: 52,
                            height: 52,
                            child: Icon(
                              Icons.send,
                              color: Color(0xFF111B21),
                              semanticLabel: 'Send voice note',
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              )
            else if (!_chat.left &&
                _chat.joinState != 'waiting' &&
                _chat.joinState != 'declined')
              ChatComposer(
                controller: _composer,
                empty: _composerEmpty,
                strings: strings,
                enterIsSend: widget.state.enterSend,
                onEmoji: _emojiSheet,
                onAttach: _attachSheet,
                onCamera: _pickCamera,
                onMic: _startRecording,
                onSend: _send,
              ),
          ],
        ),
      ),
    );
  }
}
