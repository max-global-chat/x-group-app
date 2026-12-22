import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:video_player/video_player.dart';

import '../../app/app_state.dart';
import '../../data/image_compressor.dart';
import '../../data/models.dart';
import '../../data/permission_service.dart';
import '../../data/privacy/privacy_models.dart';
import '../../data/voice_service.dart';
import '../group/group_avatar.dart';
import '../home/home_screen.dart';

/// Status (Stories): 24h text/photo updates, end-to-end
/// encrypted to the chosen audience's rooms. No server copy —
/// delivery rides the same Signal side-event channel as
/// reactions, and own updates re-send while unexpired so
/// contacts who were offline still receive them.
class StatusScreen extends StatelessWidget {
  const StatusScreen({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final all = state.statusUpdates
            .where((s) => !s.expiredAt(now))
            .toList();
        final mine = all.where((s) => s.mine).toList();
        final theirs = all.where((s) => !s.mine).toList();
        final byAuthor = <String, List<StatusUpdate>>{};
        for (final s in theirs) {
          (byAuthor[s.authorPubkey] ??= []).add(s);
        }
        for (final list in byAuthor.values) {
          list.sort((a, b) => a.createdAt.compareTo(b.createdAt));
        }
        final recent = byAuthor.entries
            .where((e) => e.value.any((s) => !s.viewed))
            .toList();
        final viewed = byAuthor.entries
            .where((e) => e.value.every((s) => s.viewed))
            .toList();
        final strings = state.strings;
        return Scaffold(
          appBar: Navigator.of(context).canPop()
              ? AppBar(title: Text(strings.status))
              : null,
          body: ListView(
            children: [
              ListTile(
                leading: Stack(
                  children: [
                    GroupAvatar(
                      name: state.profile.displayName,
                      logo: state.profile.photo,
                      radius: 26,
                    ),
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: CircleAvatar(
                        radius: 10,
                        backgroundColor: Theme.of(context).colorScheme.primary,
                        child: const Icon(
                          Icons.add,
                          size: 14,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
                title: Text(strings.myStatus),
                subtitle: Text(
                  mine.isEmpty
                      ? strings.tapToAddStatus
                      : '${strings.statusUpdatesCount(mine.length)} · '
                            '${state.statusAudience.label}',
                ),
                onTap: () => addStatus(context),
              ),
              if (mine.isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.visibility_outlined),
                  title: Text(strings.viewMyStatus),
                  subtitle: Text(strings.seeWhoViewed),
                  onTap: () => openViewer(
                    context,
                    mine..sort((a, b) => a.createdAt.compareTo(b.createdAt)),
                  ),
                ),
              if (recent.isNotEmpty) ...[
                _Header(strings.recentUpdates),
                for (final e in recent) _authorTile(context, e.value),
              ],
              if (viewed.isNotEmpty) ...[
                _Header(strings.viewedUpdates),
                for (final e in viewed) _authorTile(context, e.value),
              ],
              if (theirs.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(strings.noStatusYet, textAlign: TextAlign.center),
                ),
            ],
          ),
          floatingActionButton: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              FloatingActionButton.small(
                heroTag: 'status-text',
                tooltip: strings.textStatus,
                onPressed: () => addStatus(context, textOnly: true),
                child: const Icon(Icons.edit),
              ),
              const SizedBox(height: 12),
              FloatingActionButton(
                heroTag: 'status-photo',
                tooltip: strings.photoStatus,
                onPressed: () => addStatus(context),
                child: const Icon(Icons.camera_alt),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _authorTile(BuildContext context, List<StatusUpdate> updates) {
    final latest = updates.last;
    final unviewed = updates.any((s) => !s.viewed);
    return Semantics(
      button: true,
      excludeSemantics: true,
      onTap: () => openViewer(context, updates),
      label:
          '${latest.authorName}, '
          '${state.strings.statusUpdatesCount(updates.length)}, '
          '${_ago(state, latest.createdAt)}'
          '${unviewed ? ', ${state.strings.unread}' : ''}',
      child: ListTile(
        leading: Container(
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: unviewed
                  ? Theme.of(context).colorScheme.primary
                  : Theme.of(context).colorScheme.outlineVariant,
              width: 2.5,
            ),
          ),
          child: GroupAvatar(name: latest.authorName, radius: 24),
        ),
        title: Text(latest.authorName),
        subtitle: Text(
          '${_ago(state, latest.createdAt)} · '
          '${state.strings.statusUpdatesCount(updates.length)}',
        ),
        onTap: () => openViewer(context, updates),
      ),
    );
  }

  static String _ago(AppState state, int ms) {
    final strings = state.strings;
    final diff = DateTime.now().millisecondsSinceEpoch - ms;
    if (diff < 60000) return strings.justNow;
    if (diff < 3600000) return strings.minutesAgo(diff ~/ 60000);
    return strings.hoursAgo(diff ~/ 3600000);
  }

  Future<void> openViewer(
    BuildContext context,
    List<StatusUpdate> updates,
  ) async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => StatusViewerScreen(state: state, updates: updates),
      ),
    );
    await state.reloadChats();
  }

  Future<void> addStatus(BuildContext context, {bool textOnly = false}) async {
    var kind = 'text';
    String? mediaData;
    String? mediaPath;
    List<int>? mediaBytes;
    if (!textOnly) {
      final choice = await showModalBottomSheet<String>(
        context: context,
        builder: (context) => SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.text_fields),
                title: const Text('Text'),
                onTap: () => Navigator.pop(context, 'text'),
              ),
              ListTile(
                leading: const Icon(Icons.photo),
                title: const Text('Photo'),
                onTap: () => Navigator.pop(context, 'image'),
              ),
              ListTile(
                leading: const Icon(Icons.videocam),
                title: const Text('Video'),
                subtitle: const Text('Up to 25 MB, encrypted'),
                onTap: () => Navigator.pop(context, 'video'),
              ),
              ListTile(
                leading: const Icon(Icons.mic),
                title: const Text('Voice'),
                onTap: () => Navigator.pop(context, 'audio'),
              ),
            ],
          ),
        ),
      );
      if (choice == null || !context.mounted) return;
      kind = choice;
      if (kind == 'image') {
        final picked = await ImagePicker().pickImage(
          source: ImageSource.gallery,
        );
        if (picked == null) return;
        final bytes = await picked.readAsBytes();
        final compressed = await ImageCompressor.compressAsync(
          bytes,
          ImageTargets.media,
        );
        if (compressed == null) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('That file is not a photo we can read.'),
              ),
            );
          }
          return;
        }
        mediaData = compressed.dataUrl;
        mediaPath = picked.path;
      } else if (kind == 'video') {
        final picked = await ImagePicker().pickVideo(
          source: ImageSource.gallery,
        );
        if (picked == null) return;
        // Cap BEFORE reading: a multi-GB pick must never be
        // loaded into RAM just to be rejected for size.
        if (await picked.length() > StatusUpdate.maxVideoBytes) {
          if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Video status is limited to 25 MB.'),
              ),
            );
          }
          return;
        }
        mediaBytes = await picked.readAsBytes();
        mediaPath = picked.path;
      }
    }
    if (!context.mounted) return;
    final posted = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => _StatusComposer(
          state: state,
          kind: kind,
          mediaData: mediaData,
          mediaPath: mediaPath,
          mediaBytes: mediaBytes,
        ),
      ),
    );
    if (posted == true && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Status posted for 24 hours.')),
      );
    }
  }
}

class _Header extends StatelessWidget {
  const _Header(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
    child: Text(
      text,
      style: TextStyle(
        color: Theme.of(context).colorScheme.primary,
        fontWeight: FontWeight.w700,
      ),
    ),
  );
}

/// Audience picker shared by composer + status privacy.
Future<StatusAudience?> pickStatusAudience(
  BuildContext context,
  AppState state,
  StatusAudience current,
) async {
  var kind = current.kind;
  final selected = {...current.roomIds};
  final chats = state.chats
      .where(
        (c) =>
            !c.left &&
            c.joinState == 'joined' &&
            !c.blocked &&
            !state.isChannelRoom(c.id),
      )
      .toList();
  return showModalBottomSheet<StatusAudience>(
    context: context,
    isScrollControlled: true,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.85,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ListTile(
                title: Text('Who can see my status?'),
                subtitle: Text(
                  'End-to-end encrypted to the chats you choose. '
                  'Nobody else can read it.',
                ),
              ),
              RadioGroup<StatusAudienceKind>(
                groupValue: kind,
                onChanged: (v) => setState(() => kind = v ?? kind),
                child: Column(
                  children: [
                    RadioListTile<StatusAudienceKind>(
                      value: StatusAudienceKind.contacts,
                      title: const Text('My contacts'),
                      subtitle: Text(
                        '${chats.where((c) => c.kind == ChatKind.dm).length} '
                        'people you chat with',
                      ),
                    ),
                    RadioListTile<StatusAudienceKind>(
                      value: StatusAudienceKind.groups,
                      title: const Text('My groups'),
                      subtitle: Text(
                        '${chats.where((c) => c.kind == ChatKind.group).length} groups',
                      ),
                    ),
                    RadioListTile<StatusAudienceKind>(
                      value: StatusAudienceKind.custom,
                      title: const Text('Only share with…'),
                    ),
                  ],
                ),
              ),
              if (kind == StatusAudienceKind.custom)
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final chat in chats.where(
                        (c) => c.kind != ChatKind.saved,
                      ))
                        CheckboxListTile(
                          value: selected.contains(chat.id),
                          title: Text(chat.title),
                          subtitle: Text(
                            chat.kind == ChatKind.group ? 'Group' : 'Chat',
                          ),
                          onChanged: (v) => setState(
                            () => v == true
                                ? selected.add(chat.id)
                                : selected.remove(chat.id),
                          ),
                        ),
                    ],
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(12),
                child: FilledButton(
                  onPressed: () => Navigator.pop(
                    context,
                    StatusAudience(
                      kind: kind,
                      roomIds: kind == StatusAudienceKind.custom
                          ? selected.toList()
                          : const [],
                    ),
                  ),
                  child: const Text('Done'),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

const _statusColorNames = [
  'deep green',
  'teal',
  'purple',
  'pink',
  'blue',
  'orange',
  'slate',
  'black',
];

const _statusColors = [
  0xFF075E54,
  0xFF128C7E,
  0xFF6A1B9A,
  0xFFAD1457,
  0xFF1565C0,
  0xFFEF6C00,
  0xFF37474F,
  0xFF000000,
];

/// Text themes: font family/weight + background pattern.
class StatusTheme {
  const StatusTheme(this.name, this.fontFamily, this.weight, this.pattern);
  final String name;
  final String? fontFamily;
  final FontWeight weight;
  final int pattern; // 0 none, 1 dots, 2 stripes, 3 rings
  TextStyle style(double size) => TextStyle(
    color: Colors.white,
    fontSize: size,
    fontWeight: weight,
    fontFamily: fontFamily,
  );
}

const statusThemes = [
  StatusTheme('Classic', null, FontWeight.w600, 0),
  StatusTheme('Serif', 'serif', FontWeight.w500, 1),
  StatusTheme('Mono', 'monospace', FontWeight.w500, 2),
  StatusTheme('Bold', null, FontWeight.w900, 3),
  StatusTheme('Light', null, FontWeight.w300, 1),
  StatusTheme('Serif bold', 'serif', FontWeight.w800, 0),
  StatusTheme('Mono bold', 'monospace', FontWeight.w700, 3),
  StatusTheme('Rounded', null, FontWeight.w700, 2),
];

class _PatternPainter extends CustomPainter {
  _PatternPainter(this.pattern);
  final int pattern;
  @override
  void paint(Canvas canvas, Size size) {
    if (pattern == 0) return;
    final paint = Paint()..color = Colors.white.withValues(alpha: 0.10);
    if (pattern == 1) {
      for (var x = 20.0; x < size.width; x += 44) {
        for (var y = 20.0; y < size.height; y += 44) {
          canvas.drawCircle(Offset(x, y), 5, paint);
        }
      }
    } else if (pattern == 2) {
      paint.strokeWidth = 10;
      for (var x = -size.height; x < size.width; x += 56) {
        canvas.drawLine(
          Offset(x, size.height),
          Offset(x + size.height, 0),
          paint,
        );
      }
    } else {
      paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3;
      for (var r = 40.0; r < size.longestSide; r += 64) {
        canvas.drawCircle(Offset(size.width, 0), r, paint);
        canvas.drawCircle(Offset(0, size.height), r, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_PatternPainter old) => old.pattern != pattern;
}

Widget statusBackground(int bg, int theme, Widget child) => Stack(
  fit: StackFit.expand,
  children: [
    ColoredBox(color: Color(bg)),
    CustomPaint(
      painter: _PatternPainter(
        statusThemes[theme.clamp(0, statusThemes.length - 1)].pattern,
      ),
    ),
    child,
  ],
);

class _StatusComposer extends StatefulWidget {
  const _StatusComposer({
    required this.state,
    this.kind = 'text',
    this.mediaData,
    this.mediaPath,
    this.mediaBytes,
  });
  final AppState state;
  final String kind; // text | image | video | audio
  final String? mediaData;
  final String? mediaPath;
  final List<int>? mediaBytes;

  @override
  State<_StatusComposer> createState() => _StatusComposerState();
}

class _StatusComposerState extends State<_StatusComposer> {
  final _text = TextEditingController();
  int _bg = _statusColors.first;
  int _theme = 0;
  late StatusAudience _audience = widget.state.statusAudience;
  bool _posting = false;
  String? _failure;
  final _recorder = VoiceRecorder();
  Timer? _recordTimer;
  String? _audioData;
  String? _audioPath;
  int _audioDurationMs = 0;

  @override
  void dispose() {
    _text.dispose();
    _recordTimer?.cancel();
    unawaited(_recorder.dispose());
    super.dispose();
  }

  Future<void> _toggleRecord() async {
    if (_recorder.recording) {
      _recordTimer?.cancel();
      final result = await _recorder.stop();
      if (result == null) {
        setState(() => _failure = 'Recording too short. Try again.');
        return;
      }
      final bytes = await File(result.path).readAsBytes();
      setState(() {
        _audioPath = result.path;
        _audioDurationMs = result.durationMs;
        _audioData = 'data:audio/mp4;base64,${base64Encode(bytes)}';
        _failure = null;
      });
      return;
    }
    final st = await widget.state.permissions.request(AppPermission.microphone);
    if (!st.usable) {
      setState(() => _failure = 'Microphone permission is off.');
      return;
    }
    if (!await _recorder.start()) {
      setState(() => _failure = 'Could not start recording.');
      return;
    }
    _recordTimer = Timer.periodic(const Duration(milliseconds: 200), (_) {
      if (mounted) setState(() {});
      if (_recorder.elapsed.inSeconds >= 60) unawaited(_toggleRecord());
    });
    setState(() {});
  }

  Future<void> _post() async {
    setState(() {
      _posting = true;
      _failure = null;
    });
    try {
      await widget.state.postStatus(
        text: _text.text,
        bgColor: _bg,
        theme: _theme,
        kind: widget.kind,
        mediaData: widget.kind == 'audio' ? _audioData : widget.mediaData,
        mediaPath: widget.kind == 'audio' ? _audioPath : widget.mediaPath,
        mediaBytes: widget.mediaBytes,
        durationMs: _audioDurationMs,
        audience: _audience,
      );
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _posting = false;
          _failure = e.toString().replaceFirst(
            RegExp(r'^(Bad state|Invalid argument\(s\)): '),
            '',
          );
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final isPhoto = widget.kind == 'image';
    final isVideo = widget.kind == 'video';
    final isAudio = widget.kind == 'audio';
    final theme = statusThemes[_theme];
    return Scaffold(
      backgroundColor: (isPhoto || isVideo) ? Colors.black : Color(_bg),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        elevation: 0,
        actions: [
          IconButton(
            icon: const Icon(Icons.privacy_tip_outlined),
            tooltip: 'Status privacy',
            onPressed: () async {
              final picked = await pickStatusAudience(
                context,
                widget.state,
                _audience,
              );
              if (picked != null && mounted) {
                setState(() => _audience = picked);
              }
            },
          ),
        ],
      ),
      body: statusBackground(
        (isPhoto || isVideo) ? 0xFF000000 : _bg,
        (isPhoto || isVideo) ? 0 : _theme,
        Column(
          children: [
            if (_failure != null)
              MaterialBanner(
                backgroundColor: Theme.of(context).colorScheme.errorContainer,
                content: Text(_failure!),
                actions: [
                  TextButton(
                    onPressed: _posting ? null : _post,
                    child: const Text('Retry'),
                  ),
                  TextButton(
                    onPressed: () => setState(() => _failure = null),
                    child: const Text('Dismiss'),
                  ),
                ],
              ),
            Expanded(
              child: Center(
                child: isPhoto
                    ? Image.memory(
                        cachedDataUrlBytes(widget.mediaData!) ?? Uint8List(0),
                        fit: BoxFit.contain,
                        cacheWidth: 1080,
                      )
                    : isVideo
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.videocam,
                            color: Colors.white,
                            size: 72,
                          ),
                          Text(
                            '${((widget.mediaBytes?.length ?? 0) / 1048576).toStringAsFixed(1)} MB video',
                            style: const TextStyle(color: Colors.white70),
                          ),
                        ],
                      )
                    : isAudio
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton.filled(
                            iconSize: 56,
                            tooltip: _recorder.recording
                                ? 'Stop recording'
                                : 'Record voice status',
                            onPressed: _toggleRecord,
                            icon: Icon(
                              _recorder.recording ? Icons.stop : Icons.mic,
                            ),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            _recorder.recording
                                ? 'Recording ${_recorder.elapsed.inSeconds}s · tap to stop'
                                : _audioData != null
                                ? 'Voice status ready (${(_audioDurationMs / 1000).toStringAsFixed(0)}s)'
                                : 'Tap to record (up to 60s)',
                            style: const TextStyle(color: Colors.white),
                          ),
                        ],
                      )
                    : Padding(
                        padding: const EdgeInsets.all(24),
                        child: TextField(
                          controller: _text,
                          autofocus: true,
                          maxLines: null,
                          maxLength: 700,
                          textAlign: TextAlign.center,
                          style: theme.style(28),
                          decoration: const InputDecoration(
                            hintText: 'Type a status',
                            hintStyle: TextStyle(color: Colors.white54),
                            border: InputBorder.none,
                            counterText: '',
                          ),
                        ),
                      ),
              ),
            ),
            if (isPhoto || isVideo || isAudio)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  controller: _text,
                  maxLength: 700,
                  style: const TextStyle(color: Colors.white),
                  decoration: const InputDecoration(
                    hintText: 'Add a caption',
                    hintStyle: TextStyle(color: Colors.white54),
                    counterText: '',
                  ),
                ),
              ),
            if (!isPhoto && !isVideo) ...[
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < statusThemes.length; i++)
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          child: ChoiceChip(
                            label: Text(statusThemes[i].name),
                            selected: _theme == i,
                            onSelected: (_) => setState(() => _theme = i),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Wrap(
                  alignment: WrapAlignment.center,
                  children: [
                    for (var i = 0; i < _statusColors.length; i++)
                      Semantics(
                        button: true,
                        selected: _bg == _statusColors[i],
                        label: 'Background ${_statusColorNames[i]}',
                        excludeSemantics: true,
                        onTap: () => setState(() => _bg = _statusColors[i]),
                        child: InkWell(
                          onTap: () => setState(() => _bg = _statusColors[i]),
                          child: SizedBox(
                            width: 48,
                            height: 48,
                            child: Center(
                              child: Container(
                                width: 34,
                                height: 34,
                                decoration: BoxDecoration(
                                  color: Color(_statusColors[i]),
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: _bg == _statusColors[i]
                                        ? Colors.white
                                        : Colors.white38,
                                    width: 2,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
            SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        'Visible 24 hours · ${_audience.label}',
                        style: const TextStyle(color: Colors.white70),
                      ),
                    ),
                    FilledButton.icon(
                      onPressed:
                          _posting ||
                              (isAudio && _audioData == null) ||
                              _recorder.recording
                          ? null
                          : _post,
                      icon: _posting
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.send),
                      label: const Text('Post'),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Full-screen status viewer: progress segments, auto-advance,
/// tap sides to move, reply (DM to author), viewed-by for mine.
class StatusViewerScreen extends StatefulWidget {
  const StatusViewerScreen({
    super.key,
    required this.state,
    required this.updates,
  });
  final AppState state;
  final List<StatusUpdate> updates;

  @override
  State<StatusViewerScreen> createState() => _StatusViewerScreenState();
}

class _StatusViewerScreenState extends State<StatusViewerScreen> {
  int _index = 0;
  Timer? _timer;
  final _reply = TextEditingController();
  final _page = PageController();
  final _player = VoicePlayer();
  VideoPlayerController? _video;
  List<StatusView> _views = const [];

  StatusUpdate get _current => widget.updates[_index];

  @override
  void initState() {
    super.initState();
    _show(0);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _reply.dispose();
    _page.dispose();
    unawaited(_player.dispose());
    unawaited(_video?.dispose() ?? Future.value());
    super.dispose();
  }

  Future<void> _setupMedia(StatusUpdate status) async {
    await _video?.dispose();
    _video = null;
    if (status.isVideo &&
        status.mediaPath != null &&
        File(status.mediaPath!).existsSync()) {
      final controller = VideoPlayerController.file(File(status.mediaPath!));
      _video = controller;
      try {
        await controller.initialize();
        await controller.setLooping(true);
        await controller.play();
        if (mounted) setState(() {});
      } catch (_) {}
    } else if (status.isAudio &&
        status.mediaPath != null &&
        File(status.mediaPath!).existsSync()) {
      unawaited(_player.toggle(status.id, status.mediaPath!));
    }
  }

  Future<void> _show(int index) async {
    _timer?.cancel();
    setState(() => _index = index);
    final status = widget.updates[index];
    unawaited(widget.state.viewStatus(status));
    unawaited(_setupMedia(status));
    if (status.mine) {
      final views = await widget.state.statusViews(status);
      if (mounted) setState(() => _views = views);
    }
    _timer = Timer(
      Duration(seconds: status.isVideo || status.isAudio ? 15 : 5),
      () {
        if (!mounted) return;
        if (_index + 1 < widget.updates.length) {
          _page.nextPage(
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOut,
          );
        } else {
          Navigator.pop(context);
        }
      },
    );
  }

  Future<void> _sendReply() async {
    final text = _reply.text.trim();
    if (text.isEmpty) return;
    _timer?.cancel();
    try {
      final chat = await widget.state.replyToStatus(_current, text);
      if (!mounted) return;
      Navigator.pop(context);
      await openChat(context, widget.state, chat);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$e')));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _current;
    return Scaffold(
      backgroundColor: status.isImage || status.isVideo
          ? Colors.black
          : Color(status.bgColor),
      body: statusBackground(
        status.isImage || status.isVideo ? 0xFF000000 : status.bgColor,
        status.isImage || status.isVideo ? 0 : status.theme,
        SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                child: Row(
                  children: [
                    for (var i = 0; i < widget.updates.length; i++)
                      Expanded(
                        child: Container(
                          margin: const EdgeInsets.symmetric(horizontal: 2),
                          height: 3,
                          decoration: BoxDecoration(
                            color: i <= _index ? Colors.white : Colors.white38,
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              ListTile(
                leading: GroupAvatar(name: status.authorName, radius: 20),
                title: Text(
                  status.mine ? 'My status' : status.authorName,
                  style: const TextStyle(color: Colors.white),
                ),
                subtitle: Text(
                  StatusScreen._ago(widget.state, status.createdAt),
                  style: const TextStyle(color: Colors.white70),
                ),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (status.mine)
                      IconButton(
                        icon: const Icon(
                          Icons.delete_outline,
                          color: Colors.white,
                        ),
                        tooltip: 'Delete status',
                        onPressed: () async {
                          _timer?.cancel();
                          await widget.state.deleteStatus(status);
                          if (context.mounted) Navigator.pop(context);
                        },
                      ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white),
                      tooltip: widget.state.strings.close,
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: PageView.builder(
                  controller: _page,
                  itemCount: widget.updates.length,
                  onPageChanged: (i) => unawaited(_show(i)),
                  itemBuilder: (context, i) => GestureDetector(
                    onTapUp: (details) {
                      final width = MediaQuery.sizeOf(context).width;
                      if (details.globalPosition.dx < width / 3) {
                        if (_index > 0) {
                          _page.previousPage(
                            duration: const Duration(milliseconds: 300),
                            curve: Curves.easeOut,
                          );
                        }
                      } else if (_index + 1 < widget.updates.length) {
                        _page.nextPage(
                          duration: const Duration(milliseconds: 300),
                          curve: Curves.easeOut,
                        );
                      } else {
                        Navigator.pop(context);
                      }
                    },
                    child: _pageContent(widget.updates[i]),
                  ),
                ),
              ),
              if ((status.isImage || status.isVideo || status.isAudio) &&
                  status.body.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    status.body,
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              if (status.mine)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: InkWell(
                    onTap: _views.isEmpty
                        ? null
                        : () => showModalBottomSheet<void>(
                            context: context,
                            builder: (context) => SafeArea(
                              child: ListView(
                                shrinkWrap: true,
                                children: [
                                  const ListTile(title: Text('Viewed by')),
                                  for (final v in _views)
                                    ListTile(
                                      leading: GroupAvatar(
                                        name: v.viewerName,
                                        radius: 18,
                                      ),
                                      title: Text(v.viewerName),
                                      subtitle: Text(
                                        StatusScreen._ago(
                                          widget.state,
                                          v.viewedAt,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(Icons.visibility, color: Colors.white70),
                        const SizedBox(width: 6),
                        Text(
                          '${_views.length} viewed',
                          style: const TextStyle(color: Colors.white70),
                        ),
                      ],
                    ),
                  ),
                )
              else
                SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _reply,
                            style: const TextStyle(color: Colors.white),
                            decoration: InputDecoration(
                              hintText: 'Reply to ${status.authorName}…',
                              hintStyle: const TextStyle(color: Colors.white54),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(24),
                              ),
                            ),
                            onSubmitted: (_) => _sendReply(),
                            onTap: () => _timer?.cancel(),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton.filled(
                          onPressed: _sendReply,
                          tooltip: widget.state.strings.send,
                          icon: const Icon(Icons.send),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _pageContent(StatusUpdate status) {
    if (status.isVideo) {
      final video = _video;
      if (video != null && video.value.isInitialized) {
        return Center(
          child: AspectRatio(
            aspectRatio: video.value.aspectRatio,
            child: VideoPlayer(video),
          ),
        );
      }
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.videocam, color: Colors.white54, size: 64),
            Text('Video downloading…', style: TextStyle(color: Colors.white70)),
          ],
        ),
      );
    }
    if (status.isAudio) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.graphic_eq, color: Colors.white, size: 72),
            const SizedBox(height: 12),
            Text(
              status.durationMs > 0
                  ? 'Voice status · ${(status.durationMs / 1000).toStringAsFixed(0)}s'
                  : 'Voice status',
              style: const TextStyle(color: Colors.white),
            ),
            if (status.mediaPath != null)
              IconButton.filled(
                iconSize: 40,
                tooltip: _player.isPlaying && _player.playingId == status.id
                    ? 'Pause voice status'
                    : 'Play voice status',
                onPressed: () => _player.toggle(status.id, status.mediaPath!),
                icon: Icon(
                  _player.isPlaying && _player.playingId == status.id
                      ? Icons.pause
                      : Icons.play_arrow,
                ),
              ),
          ],
        ),
      );
    }
    if (status.isImage) {
      return Center(
        child: status.mediaPath != null && File(status.mediaPath!).existsSync()
            ? Image.file(
                File(status.mediaPath!),
                fit: BoxFit.contain,
                cacheWidth: 1080,
              )
            : status.mediaData != null
            ? Image.memory(
                cachedDataUrlBytes(status.mediaData!) ?? Uint8List(0),
                fit: BoxFit.contain,
                cacheWidth: 1080,
              )
            : const Icon(Icons.broken_image, color: Colors.white54, size: 64),
      );
    }
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          status.body,
          textAlign: TextAlign.center,
          style: statusThemes[status.theme.clamp(0, statusThemes.length - 1)]
              .style(28),
        ),
      ),
    );
  }
}
