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
import '../../data/feature_gaps.dart';
import '../../data/media_store.dart';
import '../../data/models.dart';
import '../../data/group_meta.dart';
import '../../data/image_compressor.dart';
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
  Map<String, List<PollVote>> _pollVotes = const {};
  Message? _replyTo;
  final Set<String> _selected = {};
  List<ScheduledMessage> _scheduled = const [];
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
    final scheduled = await widget.state.scheduledFor(widget.chat.id);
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
      _scheduled = scheduled;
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
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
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
              leading: const Icon(Icons.schedule_send),
              title: const Text('Schedule message'),
              subtitle: const Text('Write it now, send it later'),
              onTap: () => Navigator.pop(context, 'schedule'),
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
      case 'schedule':
        await _scheduleComposer();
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
    var quiz = false;
    var quizCorrect = 0;
    final quizExplanation = TextEditingController();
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
                SwitchListTile(
                  title: const Text('Quiz mode'),
                  subtitle: const Text(
                    'One correct answer, revealed after voting',
                  ),
                  value: quiz,
                  onChanged: (v) => setLocal(() {
                    quiz = v;
                    if (v) allowMultiple = false;
                  }),
                ),
                if (quiz)
                  DropdownButtonFormField<int>(
                    initialValue: quizCorrect,
                    decoration: const InputDecoration(
                      labelText: 'Correct answer',
                    ),
                    items: [
                      for (var i = 0; i < options.length; i++)
                        DropdownMenuItem(
                          value: i,
                          child: Text('Option ${i + 1}'),
                        ),
                    ],
                    onChanged: (v) => setLocal(() => quizCorrect = v ?? 0),
                  ),
                if (quiz)
                  TextField(
                    controller: quizExplanation,
                    maxLength: 500,
                    decoration: const InputDecoration(
                      labelText: 'Explanation (optional)',
                    ),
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
        quizCorrect: quiz ? quizCorrect : -1,
        quizExplanation: quiz ? quizExplanation.text : null,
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
          '${poll.isQuiz ? '🎯 Quiz' : '📊'} ${poll.question}',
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
        if (poll.isQuiz &&
            (ended ||
                votes.any((v) => v.byId == widget.state.identity.deviceId) ||
                m.mine))
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Text(
              '✅ Correct answer: ${poll.options[poll.quizCorrect]}'
              '${poll.quizExplanation == null ? '' : '\n${poll.quizExplanation}'}',
              style: const TextStyle(fontWeight: FontWeight.w600),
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

  String _whenLabel(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    final hh = t.hour % 12 == 0 ? 12 : t.hour % 12;
    final mm = t.minute.toString().padLeft(2, '0');
    final ampm = t.hour < 12 ? 'am' : 'pm';
    return '${t.day}/${t.month} $hh:$mm $ampm';
  }

  /// Schedule the composer text: stays on this phone until due,
  /// then sends through the normal encrypted path. Long-press
  /// Send or use Attach > Schedule message.
  Future<void> _scheduleComposer() async {
    final text = _composer.text.trim();
    if (text.isEmpty) {
      _snack('Write the message first, then schedule it.');
      return;
    }
    final now = DateTime.now();
    final date = await showDatePicker(
      context: context,
      initialDate: now,
      firstDate: now,
      lastDate: now.add(const Duration(days: 365)),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(now.add(const Duration(hours: 1))),
    );
    if (time == null || !mounted) return;
    final sendAt = DateTime(
      date.year,
      date.month,
      date.day,
      time.hour,
      time.minute,
    ).millisecondsSinceEpoch;
    try {
      await widget.state.scheduleMessage(_chat, text, sendAt);
      _composer.clear();
      _snack(
        'Scheduled for ${_whenLabel(sendAt)}. It stays on this '
        'phone until then — if the phone is off, it sends when '
        'you next open X Group.',
      );
    } on StateError catch (e) {
      _snack(e.message);
    }
    await _load();
  }

  Future<void> _showScheduled() async {
    final items = await widget.state.scheduledFor(widget.chat.id);
    if (!mounted) return;
    if (items.isEmpty) {
      _snack('No scheduled messages in this chat.');
      return;
    }
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ListTile(
                leading: Icon(Icons.schedule_send),
                title: Text('Scheduled messages'),
                subtitle: Text('Stored only on this phone until sent.'),
              ),
              for (final item in items)
                ListTile(
                  title: Text(
                    item.body,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text('Sends ${_whenLabel(item.sendAt)}'),
                  trailing: IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: 'Cancel scheduled message',
                    onPressed: () async {
                      await widget.state.cancelScheduled(item.id);
                      if (context.mounted) Navigator.pop(context);
                      await _load();
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  /// Forward picker: choose one or more chats; messages re-send
  /// through each chat's own encrypted path.
  Future<void> _forwardPicker(List<Message> messages) async {
    final forwardable = messages.where(isForwardable).toList();
    if (forwardable.isEmpty) {
      _snack('These messages cannot be forwarded.');
      return;
    }
    final targets = widget.state.chats
        .where((c) => !c.left && c.joinState == 'joined')
        .toList();
    final picked = <String>{};
    final go = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.forward),
                title: Text(
                  'Forward ${forwardable.length} '
                  'message${forwardable.length == 1 ? '' : 's'} to…',
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final chat in targets)
                      CheckboxListTile(
                        value: picked.contains(chat.id),
                        title: Text(chat.title),
                        subtitle: Text(switch (chat.kind) {
                          ChatKind.group => 'Group',
                          ChatKind.dm => 'Direct message',
                          ChatKind.saved => 'Saved messages',
                        }),
                        onChanged: (v) => setSheetState(() {
                          if (v == true) {
                            picked.add(chat.id);
                          } else {
                            picked.remove(chat.id);
                          }
                        }),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton(
                  onPressed: picked.isEmpty
                      ? null
                      : () => Navigator.pop(context, true),
                  child: Text('Forward to ${picked.length} chat(s)'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (go != true || !mounted) return;
    try {
      final sent = await widget.state.forwardMessages(
        forwardable,
        targets.where((c) => picked.contains(c.id)).toList(),
      );
      _snack('Forwarded $sent message(s).');
      setState(() => _selected.clear());
    } on StateError catch (e) {
      _snack(e.message);
    }
    await _load();
  }

  Future<void> _remindPicker(Message message) async {
    final choice = await showModalBottomSheet<Duration>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const ListTile(
              leading: Icon(Icons.notifications_active_outlined),
              title: Text('Remind me about this'),
              subtitle: Text(
                'Lands in Saved messages at that time. '
                'Stored only on this phone.',
              ),
            ),
            for (final (label, offset) in reminderPresets)
              ListTile(
                title: Text(label),
                onTap: () => Navigator.pop(context, offset),
              ),
          ],
        ),
      ),
    );
    if (choice == null || !mounted) return;
    final at = DateTime.now().add(choice).millisecondsSinceEpoch;
    try {
      await widget.state.remindAbout(message, at);
      _snack('Reminder set for ${_whenLabel(at)}.');
    } on StateError catch (e) {
      _snack(e.message);
    }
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
              if (!message.deleted && isForwardable(message))
                ListTile(
                  leading: const Icon(Icons.forward),
                  title: const Text('Forward'),
                  onTap: () => Navigator.pop(context, 'forward'),
                ),
              if (!message.deleted && message.body.trim().isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.translate),
                  title: const Text('Translate (on-device)'),
                  onTap: () => Navigator.pop(context, 'translate'),
                ),
              if (!message.deleted)
                ListTile(
                  leading: const Icon(Icons.notifications_active_outlined),
                  title: const Text('Remind me'),
                  onTap: () => Navigator.pop(context, 'remind'),
                ),
              if (!message.deleted)
                ListTile(
                  leading: const Icon(Icons.check_circle_outline),
                  title: const Text('Select'),
                  onTap: () => Navigator.pop(context, 'select'),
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
      } else if (choice == 'forward') {
        await _forwardPicker([message]);
        return;
      } else if (choice == 'translate') {
        final result = widget.state.translateMessage(message.body);
        await showDialog<void>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text(
              result.fromHindi ? 'Hindi → English' : 'English → Hindi',
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(result.text),
                const SizedBox(height: 12),
                Text(
                  result.coverage >= 0.99
                      ? 'Translated on this phone — nothing was sent anywhere.'
                      : 'Translated on this phone with the built-in '
                            'dictionary; some words are unchanged. '
                            'Nothing was sent anywhere.',
                  style: const TextStyle(fontSize: 12),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Close'),
              ),
            ],
          ),
        );
        return;
      } else if (choice == 'remind') {
        await _remindPicker(message);
        return;
      } else if (choice == 'select') {
        setState(() => _selected.add(message.id));
        return;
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
          else if (_chat.joinState == 'full')
            const MaterialBanner(
              content: Text(
                'This group is full (5,000 members). '
                'New members cannot join until someone leaves.',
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
          if (_scheduled.isNotEmpty)
            MaterialBanner(
              leading: const Icon(Icons.schedule_send),
              content: Text(
                '${_scheduled.length} scheduled — next '
                '${_whenLabel(_scheduled.first.sendAt)}: '
                '${_scheduled.first.body}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              actions: [
                TextButton(
                  onPressed: _showScheduled,
                  child: const Text('View'),
                ),
              ],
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
                            onTap: _selected.isEmpty
                                ? null
                                : () => setState(() {
                                    if (!_selected.remove(m.id)) {
                                      _selected.add(m.id);
                                    }
                                  }),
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
                                border: _selected.contains(m.id)
                                    ? Border.all(
                                        color: XColors.burntOrange,
                                        width: 2,
                                      )
                                    : null,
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
                        ),
                      );
                    },
                  ),
          ),
          if (_selected.isNotEmpty)
            ListTile(
              dense: true,
              leading: const Icon(Icons.check_circle),
              title: Text('${_selected.length} selected'),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    icon: const Icon(Icons.forward),
                    tooltip: 'Forward selected',
                    onPressed: () => _forwardPicker(
                      _messages.where((m) => _selected.contains(m.id)).toList(),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: 'Clear selection',
                    onPressed: () => setState(() => _selected.clear()),
                  ),
                ],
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
              _chat.joinState != 'declined' &&
              _chat.joinState != 'full')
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
                      GestureDetector(
                        onLongPress: _scheduleComposer,
                        child: IconButton.filled(
                          onPressed: _send,
                          icon: const Icon(Icons.send),
                          tooltip: 'Send (long-press to schedule)',
                        ),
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
