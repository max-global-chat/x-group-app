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
import '../../data/hardening.dart';
import '../../data/image_compressor.dart';
import '../../data/permission_service.dart';
import '../../data/voice_service.dart';
import '../../data/database.dart' show MediaTransfer;
import '../group/group_avatar.dart';
import 'chat_ui.dart';
import '../group/group_info_screen.dart';
import 'chat_gallery_screen.dart';
import 'attach_cards.dart';
import '../privacy/report_dialog.dart';
import '../../data/privacy/app_lock_service.dart';
import '../../data/account/account_prefs.dart' show ScamAlertPolicy;

class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.state,
    required this.chat,
    this.focusMessageId,
  });
  final AppState state;
  final Chat chat;

  /// Search jump-to-message: page back until this message is
  /// loaded, scroll to it and highlight it briefly.
  final String? focusMessageId;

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
  Map<String, List<EventRsvp>> _eventRsvps = const {};
  Message? _replyTo;
  final Set<String> _selected = {};
  List<ScheduledMessage> _scheduled = const [];
  int _memberCount = 0;
  int _pendingCount = 0;
  bool _iAmAdmin = false;
  bool _translateChat = false;
  final _recorder = VoiceRecorder();
  final _player = VoicePlayer();
  Timer? _recordTimer;
  bool _composerEmpty = true;
  final Set<String> _revealedSpoilers = {};
  bool _hasMore = false;
  bool _loadingOlder = false;
  bool _initialLoaded = false;
  bool _viewOnceNext = false;
  bool _loadFailed = false;
  bool _identityChanged = false;
  bool _scamDismissed = false;
  String? _highlightId;
  bool _focusDone = false;
  final _focusKey = GlobalKey();

  /// Persistent draft (AppState draftFor/saveDraft/clearDraft,
  /// DB settings): survives leaving the chat AND closing the
  /// app. Saves are debounced; dispose flushes the last text.
  Timer? _draftTimer;
  String _lastSavedDraft = '';

  void _saveDraftNow() {
    final text = _composer.text;
    if (text == _lastSavedDraft) return;
    _lastSavedDraft = text;
    unawaited(widget.state.saveDraft(widget.chat.id, text));
  }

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
    _player.onPlayed = (messageId) {
      final m = _messages.where((e) => e.id == messageId).firstOrNull;
      if (m != null) widget.state.noteVoicePlayed(m);
    };
    _scroll.addListener(() {
      if (_scroll.hasClients &&
          _scroll.position.pixels < 240 &&
          _hasMore &&
          !_loadingOlder) {
        unawaited(_loadOlder());
      }
    });
    unawaited(
      widget.state.draftFor(widget.chat.id).then((draft) {
        // Never overwrite text typed before the draft loaded.
        if (!mounted || draft == null || draft.isEmpty) return;
        if (_composer.text.isNotEmpty) return;
        _lastSavedDraft = draft;
        _composer.text = draft;
        _composer.selection = TextSelection.collapsed(offset: draft.length);
        if (mounted) {
          setState(() => _composerEmpty = draft.trim().isEmpty);
        }
      }),
    );
    _composer.addListener(() {
      // Leading-edge save + 400ms coalesce window: the first
      // keystroke persists at once, bursts write once more.
      if (_draftTimer?.isActive ?? false) {
        // trailing save reads the latest text when it fires
      } else {
        _saveDraftNow();
        _draftTimer = Timer(const Duration(milliseconds: 400), _saveDraftNow);
      }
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
    _draftTimer?.cancel();
    // Flush only unsaved text (fire-and-forget: dispose
    // cannot await, the DB write still lands).
    _saveDraftNow();
    widget.state.removeListener(_load);
    widget.state.closedChat(widget.chat.id);
    _recordTimer?.cancel();
    unawaited(_recorder.dispose());
    unawaited(_player.dispose());
    _composer.dispose();
    _scroll.dispose();
    super.dispose();
  }

  int get _pageSize => widget.state.lowRamMode ? 25 : 40;

  Future<void> _load() async {
    final nearBottom =
        !_scroll.hasClients ||
        _scroll.position.maxScrollExtent - _scroll.position.pixels < 320;
    try {
      await _loadInner(nearBottom);
      if (mounted && _loadFailed) setState(() => _loadFailed = false);
    } catch (_) {
      // Never leave a silent empty-looking chat on a load error.
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  Future<void> _loadInner(bool nearBottom) async {
    final page = await widget.state.messagesPage(
      widget.chat.id,
      limit: _pageSize,
    );
    // Merge: keep older pages already loaded, refresh newest.
    final freshIds = page.messages.map((m) => m.id).toSet();
    final older = _messages.where((m) => !freshIds.contains(m.id)).toList();
    final messages = [...older, ...page.messages]
      ..sort((a, b) {
        final byTs = a.createdAt.compareTo(b.createdAt);
        return byTs != 0 ? byTs : a.id.compareTo(b.id);
      });
    final pending = await widget.state.pendingForChat(widget.chat.id);
    final translateChat = await widget.state.chatTranslateEnabled(
      widget.chat.id,
    );
    final scheduled = await widget.state.scheduledFor(widget.chat.id);
    final identityChanged = widget.chat.kind == ChatKind.dm
        ? await widget.state.identityChangedFor(widget.chat)
        : false;
    final reactions = await widget.state.reactions(widget.chat.id);
    final pinned = await widget.state.pinned(widget.chat.id);
    // One query for all polls (was N+1 per poll per load).
    final pollVotes = await widget.state.pollVotesForChat(widget.chat.id);
    final eventRsvps = <String, List<EventRsvp>>{};
    for (final m in messages.where((m) => m.isEvent)) {
      eventRsvps[m.id] = await widget.state.eventRsvps(m);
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
      if (!_initialLoaded) _hasMore = page.hasMore;
      _reactions = reactions;
      _pinned = pinned;
      _scheduled = scheduled;
      _pollVotes = pollVotes;
      _eventRsvps = eventRsvps;
      _memberCount = memberCount;
      _iAmAdmin = iAmAdmin;
      _translateChat = translateChat;
      _identityChanged = identityChanged;
    });
    final focusId = widget.focusMessageId;
    if (focusId != null && !_focusDone) {
      _initialLoaded = true;
      await _jumpToFocus(focusId);
      return;
    }
    if (!_initialLoaded || nearBottom) {
      _initialLoaded = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          _scroll.jumpTo(_scroll.position.maxScrollExtent);
        }
      });
    }
  }

  /// Page backwards (bounded) until the searched message is in
  /// the list, then scroll it into view and highlight it.
  Future<void> _jumpToFocus(String focusId) async {
    var guard = 0;
    while (mounted &&
        !_messages.any((m) => m.id == focusId) &&
        _hasMore &&
        _messages.isNotEmpty &&
        guard++ < 25) {
      final page = await widget.state.messagesPage(
        widget.chat.id,
        limit: _pageSize,
        before: _messages.first,
      );
      if (!mounted) return;
      final known = _messages.map((m) => m.id).toSet();
      final older = page.messages.where((m) => !known.contains(m.id)).toList();
      if (older.isEmpty) break;
      setState(() {
        _messages = [...older, ..._messages];
        _hasMore = page.hasMore;
      });
    }
    _focusDone = true;
    if (!mounted || !_messages.any((m) => m.id == focusId)) return;
    setState(() => _highlightId = focusId);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final ctx = _focusKey.currentContext;
      if (ctx != null) {
        await Scrollable.ensureVisible(
          ctx,
          alignment: 0.35,
          duration: const Duration(milliseconds: 350),
        );
      }
      await Future<void>.delayed(const Duration(seconds: 3));
      if (mounted && _highlightId == focusId) {
        setState(() => _highlightId = null);
      }
    });
  }

  Future<void> _loadOlder() async {
    if (_loadingOlder || !_hasMore || _messages.isEmpty) return;
    _loadingOlder = true;
    try {
      final beforeExtent = _scroll.hasClients
          ? _scroll.position.maxScrollExtent
          : 0.0;
      final beforePixels = _scroll.hasClients ? _scroll.position.pixels : 0.0;
      final page = await widget.state.messagesPage(
        widget.chat.id,
        limit: _pageSize,
        before: _messages.first,
      );
      if (!mounted) return;
      final known = _messages.map((m) => m.id).toSet();
      final older = page.messages.where((m) => !known.contains(m.id)).toList();
      setState(() {
        _messages = [...older, ..._messages];
        _hasMore = page.hasMore;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          final delta = _scroll.position.maxScrollExtent - beforeExtent;
          _scroll.jumpTo(beforePixels + delta);
        }
      });
    } finally {
      _loadingOlder = false;
    }
  }

  Future<void> _send() async {
    final text = _composer.text.trim();
    if (text.isEmpty) return;
    try {
      await widget.state.sendText(widget.chat, text, replyTo: _replyTo);
      _draftTimer?.cancel();
      _lastSavedDraft = '';
      await widget.state.clearDraft(widget.chat.id);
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
    // Chats > Show recent media in attach sheet.
    for (final m
        in widget.state.p6.showRecentMedia
            ? _messages.reversed
            : const <Message>[]) {
      if (m.isImage && m.mediaOnDevice && !recent.contains(m.mediaPath)) {
        recent.add(m.mediaPath!);
        if (recent.length >= 12) break;
      }
    }
    final choice = await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => AttachSheet(
          strings: strings,
          recentMediaPaths: recent,
          viewOnce: _viewOnceNext,
          onViewOnceChanged: (v) => setSheetState(() => _viewOnceNext = v),
          onAction: (action) => Navigator.pop(sheetContext, action),
          onRecentMedia: (path) => Navigator.pop(sheetContext, path),
        ),
      ),
    );
    if (choice == null || !mounted) return;
    if (choice is String) {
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
      case AttachAction.checklist:
        await _createChecklist();
      case AttachAction.schedule:
        await _scheduleComposer();
      case AttachAction.location:
        await _shareLocation();
      case AttachAction.voice:
        await _startRecording();
      case AttachAction.contact:
        await showContactComposer(context, widget.state, _chat, onSent: _load);
      case AttachAction.event:
        await showEventComposer(context, widget.state, _chat, onSent: _load);
      case AttachAction.stickers:
        await showStickerPicker(context, widget.state, _chat, onSent: _load);
      case AttachAction.gif:
        await _pickGif();
    }
  }

  Future<void> _pickGallery() async {
    final perms = widget.state.permissions;
    await perms.request(AppPermission.photos);
    await perms.request(AppPermission.videos);
    final picked = await ImagePicker().pickMedia();
    if (picked != null) {
      await _sendPicked(picked.path, picked.name, viewOnce: _viewOnceNext);
    }
  }

  Future<void> _pickGif() async {
    await widget.state.permissions.request(AppPermission.photos);
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['gif'],
    );
    final f = result?.files.single;
    if (f?.path != null) await _sendPicked(f!.path!, f.name);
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
    if (shot != null) {
      await _sendPicked(shot.path, shot.name, viewOnce: _viewOnceNext);
    }
  }

  Future<void> _shareLocation() async {
    // Privacy > Live location audience, enforced before any
    // location is read: contacts-only means DM chats only,
    // Nobody means location sharing is off entirely.
    final p6 = widget.state.p6;
    final allowed = p6.liveLocation.allowsRoom(
      isDm: widget.chat.kind == ChatKind.dm,
      peerPubkey: widget.chat.peerPubkey,
      excepted: p6.exceptedFor('liveLocation'),
    );
    if (!allowed) {
      _snack(
        'Location sharing is off for this chat '
        '(Settings > Privacy > Live location: '
        '${p6.liveLocation.label}).',
      );
      return;
    }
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
              Text(
                strings.wallpaperAllChats,
                style: Theme.of(sheetContext).textTheme.bodySmall,
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  for (final option in ChatWallpaper.values) ...[
                    Expanded(
                      child: Semantics(
                        button: true,
                        selected: option == current,
                        label: switch (option) {
                          ChatWallpaper.doodle => strings.wallpaperDoodle,
                          ChatWallpaper.plain => strings.wallpaperPlain,
                          ChatWallpaper.marigold => strings.wallpaperMarigold,
                        },
                        excludeSemantics: true,
                        onTap: () => Navigator.pop(sheetContext, option),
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

  Future<void> _createChecklist() async {
    final controller = TextEditingController();
    final create = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Checklist / tasks'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 6,
          decoration: const InputDecoration(
            hintText: 'One task per line\nAdd @username to assign',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Send'),
          ),
        ],
      ),
    );
    if (create != true || !mounted) return;
    try {
      await widget.state.sendChecklist(
        widget.chat,
        controller.text.split('\n'),
      );
      await _load();
    } catch (e) {
      _snack('$e');
    }
  }

  /// Message body with spoiler blur + checklist rendering.
  Widget _bodyWidget(Message m) {
    final items = parseChecklist(m.body);
    if (items != null) {
      final done = items.where((i) => i.done).length;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.state.strings.tasksLabel(done, items.length),
            style: const TextStyle(fontWeight: FontWeight.w700),
          ),
          for (var i = 0; i < items.length; i++)
            Semantics(
              button: true,
              checked: items[i].done,
              label: items[i].text,
              excludeSemantics: true,
              onTap: () async {
                await widget.state.toggleChecklist(_chat, m, i);
                await _load();
              },
              child: InkWell(
                onTap: () async {
                  await widget.state.toggleChecklist(_chat, m, i);
                  await _load();
                },
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        items[i].done
                            ? Icons.check_box
                            : Icons.check_box_outline_blank,
                        size: 18,
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: Text(
                          items[i].text +
                              (items[i].assignee == null
                                  ? ''
                                  : '  @${items[i].assignee}'),
                          style: items[i].done
                              ? const TextStyle(
                                  decoration: TextDecoration.lineThrough,
                                )
                              : null,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      );
    }
    final segments = parseSpoilers(m.body);
    if (segments.every((seg) => !seg.spoiler)) {
      final original = Text(
        m.body,
        style: m.locked ? const TextStyle(fontStyle: FontStyle.italic) : null,
      );
      // Group-info Translate toggle: incoming text shows the
      // on-device translation under the original (never sent
      // anywhere). Spoiler/checklist bodies are left alone.
      if (!_translateChat || m.mine || m.locked || m.body.trim().isEmpty) {
        return original;
      }
      final result = widget.state.translateMessage(m.body);
      if (result.text.trim() == m.body.trim() || result.coverage == 0) {
        return original;
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          original,
          const SizedBox(height: 4),
          Text(
            result.text,
            style: const TextStyle(fontStyle: FontStyle.italic, fontSize: 13),
          ),
          Text(
            result.fromHindi
                ? 'Hindi → English · on-device'
                : 'English → Hindi · on-device',
            style: const TextStyle(fontSize: 10.5),
          ),
        ],
      );
    }
    return Wrap(
      children: [
        for (var i = 0; i < segments.length; i++)
          if (!segments[i].spoiler)
            Text(segments[i].text)
          else
            Semantics(
              button: true,
              toggled: _revealedSpoilers.contains('${m.id}:$i'),
              label: _revealedSpoilers.contains('${m.id}:$i')
                  ? segments[i].text
                  : widget.state.strings.spoilerHidden,
              excludeSemantics: true,
              onTap: () => setState(() => _revealedSpoilers.add('${m.id}:$i')),
              child: InkWell(
                onTap: () =>
                    setState(() => _revealedSpoilers.add('${m.id}:$i')),
                child: Container(
                  constraints: const BoxConstraints(minHeight: 48),
                  alignment: Alignment.center,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.75),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    _revealedSpoilers.contains('${m.id}:$i')
                        ? segments[i].text
                        : widget.state.strings.spoilerHidden,
                    style: const TextStyle(color: Colors.white),
                  ),
                ),
              ),
            ),
      ],
    );
  }

  Future<void> _pinnedSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(title: Text('${_pinned.length} pinned messages')),
            for (final m in _pinned)
              ListTile(
                leading: const Icon(Icons.push_pin),
                title: Text(
                  AppState.snippetOf(m),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(m.sender),
                trailing: IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: 'Unpin',
                  onPressed: () async {
                    await widget.state.togglePin(_chat, m);
                    if (context.mounted) Navigator.pop(context);
                    await _load();
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _showDigest() async {
    final since = DateTime.now().millisecondsSinceEpoch - 24 * 60 * 60 * 1000;
    final digest = await widget.state.catchUp(widget.chat.id, since);
    if (!mounted) return;
    String line(Message m) =>
        '${m.sender}: ${spoilerSafeText(AppState.snippetOf(m))}';
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Catch up — last 24 hours'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (digest.isEmpty) const Text('Nothing needs your attention.'),
              if (digest.mentions.isNotEmpty) ...[
                const Text(
                  'Mentions',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                for (final m in digest.mentions) Text(line(m)),
              ],
              if (digest.pinned.isNotEmpty) ...[
                const Text(
                  'Pinned',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                for (final m in digest.pinned) Text(line(m)),
              ],
              if (digest.openPolls.isNotEmpty) ...[
                const Text(
                  'Open polls',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                for (final m in digest.openPolls) Text(line(m)),
              ],
              if (digest.openTasks.isNotEmpty) ...[
                const Text(
                  'Open tasks',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                for (final m in digest.openTasks) Text(line(m)),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  Future<void> _forward(Message message) async {
    final guard = forwardGuard(message);
    if (!guard.allowed) {
      _snack(guard.reason);
      return;
    }
    final targets = widget.state.chats.where((c) => !c.left).toList();
    final target = await showModalBottomSheet<Chat>(
      context: context,
      builder: (context) => ListView(
        shrinkWrap: true,
        children: [
          const ListTile(title: Text('Forward to…')),
          for (final c in targets)
            ListTile(
              title: Text(c.title),
              onTap: () => Navigator.pop(context, c),
            ),
        ],
      ),
    );
    if (target == null || !mounted) return;
    try {
      await widget.state.forwardMessage(target, message);
      _snack('Forwarded to ${target.title}.');
    } on StateError catch (e) {
      _snack(e.message);
    }
  }

  Future<void> _showReplyChain(Message message) async {
    final chain = await widget.state.replyChainFor(message);
    if (!mounted || chain.length < 2) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reply chain'),
        content: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final m in chain)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(
                    '${m.sender}: ${spoilerSafeText(AppState.snippetOf(m))}',
                  ),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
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
                          tooltip: 'Remove option ${i + 1}',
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
                    isExpanded: true,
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
                  isExpanded: true,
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
                  isExpanded: true,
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
          '${ended
              ? ' · Poll ended'
              : pollCountdown(poll, DateTime.now().millisecondsSinceEpoch) == null
              ? ''
              : ' · ${pollCountdown(poll, DateTime.now().millisecondsSinceEpoch)}'}',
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
              leading: Icon(_chat.lockedChat ? Icons.lock_open : Icons.lock),
              title: Text(_chat.lockedChat ? 'Unlock chat' : 'Lock chat'),
              onTap: () async {
                Navigator.pop(context);
                try {
                  await widget.state.setChatLocked(_chat, !_chat.lockedChat);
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
              title: Text(widget.state.strings.report),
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
                      RadioListTile<String>(value: value, title: Text(label)),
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
                      RadioListTile<String>(value: value, title: Text(label)),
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

  Future<void> _sendPicked(
    String path,
    String name, {
    bool viewOnce = false,
  }) async {
    var file = File(path);
    var sendName = name;
    // Photos: auto-resize/compress like WhatsApp, show size.
    // Other files (and unreadable images) send as-is, explained.
    final mime = lookupMimeType(name) ?? '';
    // GIFs bypass photo compression: recompressing to JPEG would
    // kill the animation. Sent as-is, animated everywhere.
    if (mime.startsWith('image/') && mime != 'image/gif') {
      final bytes = await file.readAsBytes();
      final target = widget.state.p6.uploadPhotoTarget;
      final compressed = ImageCompressor.compress(
        bytes,
        ImageTarget(
          maxDimension: target.maxDimension,
          maxBytes: target.maxBytes,
        ),
      );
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
    final screenWidth = MediaQuery.sizeOf(context).width;
    if (m.isSticker) {
      if (m.mediaOnDevice) {
        final stickerSize = (screenWidth * 0.45).clamp(96.0, 160.0);
        return Image.file(
          File(m.mediaPath!),
          width: stickerSize,
          height: stickerSize,
          fit: BoxFit.contain,
          cacheWidth: 512,
          semanticLabel: 'Sticker',
        );
      }
      return InkWell(
        onTap: () async {
          final ok = await widget.state.downloadMedia(m);
          _snack(ok ? 'Saved to this phone.' : 'Download failed — will retry.');
          await _load();
        },
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.emoji_emotions_outlined),
            SizedBox(width: 8),
            Text('Sticker · tap to download'),
          ],
        ),
      );
    }
    if (m.isVoice) return _voiceBubble(m);
    final children = <Widget>[];
    if (m.isImage && m.mediaOnDevice) {
      if (m.thumbPath == null) {
        WidgetsBinding.instance.addPostFrameCallback(
          (_) => unawaited(widget.state.ensureThumbnail(m)),
        );
      }
      final mediaWidth = (screenWidth * 0.62).clamp(160.0, 240.0);
      children.add(
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Image.file(
            // Lazy thumbnail (320px) while scrolling; full file
            // only on tap/open.
            File(m.thumbPath ?? m.mediaPath!),
            width: mediaWidth,
            height: mediaWidth * 0.75,
            fit: BoxFit.cover,
            cacheWidth: 480,
            frameBuilder: (context, child, frame, wasSync) => frame == null
                ? SizedBox(
                    width: mediaWidth,
                    height: mediaWidth * 0.75,
                    child: const Center(child: CircularProgressIndicator()),
                  )
                : child,
            errorBuilder: (_, _, _) => SizedBox(
              width: mediaWidth,
              height: mediaWidth * 0.75,
              child: const Center(child: Icon(Icons.broken_image)),
            ),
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
    final transfer = widget.state.transfers[m.id];
    if (transfer != null &&
        transfer.state != 'done' &&
        transfer.totalChunks > 0) {
      children.add(_transferBar(m, transfer));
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

  Widget _transferBar(Message m, MediaTransfer t) {
    final pct = (t.progress * 100).round();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 130,
            child: LinearProgressIndicator(value: t.progress),
          ),
          const SizedBox(width: 8),
          Text(
            '${t.kind == 'upload' ? 'Sending' : 'Downloading'} $pct% '
            '(${t.doneChunks}/${t.totalChunks})'
            '${t.state == 'paused' ? ' · paused' : ''}'
            '${t.state == 'failed' ? ' · will retry' : ''}',
            style: const TextStyle(fontSize: 12),
          ),
          IconButton(
            icon: Icon(
              t.state == 'paused' ? Icons.play_arrow : Icons.pause,
              size: 18,
            ),
            tooltip: t.state == 'paused' ? 'Resume transfer' : 'Pause transfer',
            onPressed: () async {
              if (t.state == 'paused') {
                await widget.state.resumeTransfer(m);
              } else {
                await widget.state.pauseTransfer(m);
              }
              await _load();
            },
          ),
        ],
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
      message = _messages.where((x) => x.id == m.id).firstOrNull ?? message;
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
                    tooltip: widget.state.strings.close,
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

  Future<void> _startRecording({bool lock = false}) async {
    // Mic permission at first use only.
    final st = await widget.state.permissions.request(AppPermission.microphone);
    if (!st.usable) {
      _snack('Microphone permission is off.');
      return;
    }
    if (!await _recorder.start(lock: lock)) {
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
    final progress = _player.playingId == m.id ? _player.progress : 0.0;
    final transfer = widget.state.transfers[m.id];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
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
                // Waveform scrub: tap or drag to seek.
                GestureDetector(
                  onTapDown: (d) => _scrubVoice(m, d.localPosition.dx),
                  onHorizontalDragUpdate: (d) =>
                      _scrubVoice(m, d.localPosition.dx),
                  child: _waveform(m.peaks, progress: progress),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      m.mediaOnDevice
                          ? _fmtDuration(m.durationMs)
                          : '${_fmtDuration(m.durationMs)} · tap play to download',
                      style: const TextStyle(fontSize: 12),
                    ),
                    const SizedBox(width: 8),
                    // Speed chip 0.5x-2x.
                    Semantics(
                      button: true,
                      label:
                          'Playback speed '
                          '${VoiceQuality.speedLabel(_player.speed)}',
                      excludeSemantics: true,
                      onTap: () async {
                        await _player.cycleSpeed();
                        if (mounted) setState(() {});
                      },
                      child: InkWell(
                        onTap: () async {
                          await _player.cycleSpeed();
                          if (mounted) setState(() {});
                        },
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 48,
                            minHeight: 48,
                          ),
                          child: Center(
                            child: Chip(
                              label: Text(
                                VoiceQuality.speedLabel(_player.speed),
                                style: const TextStyle(fontSize: 11),
                              ),
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
        // Audio reactions: react while listening, no long-press.
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final emoji in ['❤️', '😂', '👍', '😮'])
              Semantics(
                button: true,
                label: widget.state.strings.reactWith(emoji),
                excludeSemantics: true,
                onTap: () async {
                  await widget.state.toggleReaction(_chat, m, emoji);
                  await _load();
                },
                child: InkWell(
                  onTap: () async {
                    await widget.state.toggleReaction(_chat, m, emoji);
                    await _load();
                  },
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: Center(
                      child: Text(emoji, style: const TextStyle(fontSize: 16)),
                    ),
                  ),
                ),
              ),
            if (m.mine && m.status == MessageStatus.read)
              const Text('Played', style: TextStyle(fontSize: 11)),
          ],
        ),
        if (transfer != null &&
            transfer.state != 'done' &&
            transfer.totalChunks > 0)
          _transferBar(m, transfer),
      ],
    );
  }

  Future<void> _scrubVoice(Message m, double dx) async {
    if (!m.mediaOnDevice) return;
    await _player.scrub(
      m.id,
      m.mediaPath!,
      VoiceQuality.scrubFraction(dx, 150),
      knownDurationMs: m.durationMs,
    );
    if (mounted) setState(() {});
  }

  Widget _reactionChips(Message m) {
    final mine = _reactions.where((r) => r.targetId == m.id).toList();
    if (mine.isEmpty) return const SizedBox.shrink();
    final counts = <String, int>{};
    for (final r in mine) {
      counts[r.emoji] = (counts[r.emoji] ?? 0) + 1;
    }
    final myId = widget.state.identity.deviceId;
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 4,
        children: [
          for (final e in counts.entries)
            Semantics(
              button: true,
              selected: mine.any((r) => r.emoji == e.key && r.byId == myId),
              label: '${e.key} ${e.value}',
              excludeSemantics: true,
              onTap: () async {
                await widget.state.toggleReaction(_chat, m, e.key);
                await _load();
              },
              child: InkWell(
                onTap: () async {
                  await widget.state.toggleReaction(_chat, m, e.key);
                  await _load();
                },
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Center(
                    widthFactor: 1,
                    child: Chip(
                      label: Text('${e.key} ${e.value}'),
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                ),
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
    final strings = widget.state.strings;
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
        !message.isContact &&
        !message.isEvent &&
        !message.isPoll &&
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
                        Semantics(
                          button: true,
                          label: strings.reactWith(emoji),
                          excludeSemantics: true,
                          onTap: () => Navigator.pop(context, 'react:$emoji'),
                          child: InkWell(
                            onTap: () => Navigator.pop(context, 'react:$emoji'),
                            child: SizedBox(
                              width: 48,
                              height: 48,
                              child: Center(
                                child: Text(
                                  emoji,
                                  style: const TextStyle(fontSize: 28),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              if (!message.deleted)
                ListTile(
                  leading: const Icon(Icons.reply),
                  title: Text(strings.reply),
                  onTap: () => Navigator.pop(context, 'reply'),
                ),
              if (canEdit)
                ListTile(
                  leading: const Icon(Icons.edit),
                  title: Text(strings.edit),
                  onTap: () => Navigator.pop(context, 'edit'),
                ),
              if (!message.deleted)
                ListTile(
                  leading: Icon(
                    message.starred ? Icons.star : Icons.star_border,
                  ),
                  title: Text(message.starred ? strings.unstar : strings.star),
                  onTap: () => Navigator.pop(context, 'star'),
                ),
              if (!message.deleted)
                ListTile(
                  leading: const Icon(Icons.push_pin),
                  title: Text(message.pinned ? strings.unpin : strings.pin),
                  onTap: () => Navigator.pop(context, 'pin'),
                ),
              if (!message.deleted && isForwardable(message))
                ListTile(
                  leading: const Icon(Icons.forward),
                  title: Text(strings.forward),
                  onTap: () => Navigator.pop(context, 'forward'),
                ),
              if (!message.deleted && message.isSticker)
                ListTile(
                  leading: const Icon(Icons.star_border),
                  title: Text(strings.addStickerToFavorites),
                  onTap: () => Navigator.pop(context, 'favsticker'),
                ),
              if (!message.deleted && message.body.trim().isNotEmpty)
                ListTile(
                  leading: const Icon(Icons.translate),
                  title: Text(strings.translateOnDevice),
                  onTap: () => Navigator.pop(context, 'translate'),
                ),
              if (!message.deleted)
                ListTile(
                  leading: const Icon(Icons.notifications_active_outlined),
                  title: Text(strings.remindMe),
                  onTap: () => Navigator.pop(context, 'remind'),
                ),
              if (!message.deleted)
                ListTile(
                  leading: const Icon(Icons.check_circle_outline),
                  title: Text(strings.select),
                  onTap: () => Navigator.pop(context, 'select'),
                ),
              if (canDeleteEveryone)
                ListTile(
                  leading: const Icon(Icons.delete_forever),
                  title: Text(strings.deleteForEveryone),
                  onTap: () => Navigator.pop(context, 'everyone'),
                ),
              ListTile(
                leading: const Icon(Icons.delete_outline),
                title: Text(strings.deleteForMe),
                onTap: () => Navigator.pop(context, 'me'),
              ),
              if (!message.mine && !message.deleted)
                ListTile(
                  leading: const Icon(Icons.report_outlined),
                  title: Text(widget.state.strings.report),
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
      } else if (choice == 'forward') {
        await _forward(message);
        return;
      } else if (choice == 'pin') {
        await widget.state.togglePin(_chat, message);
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
      } else if (choice == 'favsticker') {
        await widget.state.stickers.favouriteReceived(message);
        _snack('Sticker added to favourites.');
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

  String _timeLabel(int ms) =>
      widget.state.strings.timeLabel(DateTime.fromMillisecondsSinceEpoch(ms));

  String _dateLabel(int ms) =>
      widget.state.strings.dayLabel(DateTime.fromMillisecondsSinceEpoch(ms));

  Color _senderColor(String name, bool dark) {
    // Per-brightness palettes: light hues are darkened to
    // ~4.5:1 on white, dark hues lightened for #1F2C34.
    const palette = [
      Color(0xFFC2410C),
      Color(0xFF00755F),
      Color(0xFF005FCC),
      Color(0xFFC2185B),
      Color(0xFF5E35B1),
      Color(0xFF8D5A00),
    ];
    const paletteDark = [
      Color(0xFFFFA94D),
      Color(0xFF3DDC97),
      Color(0xFF64B5F6),
      Color(0xFFFF7EB6),
      Color(0xFFB39DDB),
      Color(0xFFFFCA28),
    ];
    var hash = 0;
    for (final unit in name.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return (dark ? paletteDark : palette)[hash % palette.length];
  }

  Widget _bubble(Message m, bool dark) {
    final textColor = dark ? const Color(0xFFE9EDEF) : const Color(0xFF111B21);
    final metaColor = dark ? const Color(0xFFB7C5CD) : XColors.mutedLight;
    return Align(
      alignment: m.mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Semantics(
        label: [
          m.mine ? 'You' : m.sender,
          if (m.isSticker)
            'sticker'
          else if (m.isVoice)
            'voice note'
          else if (m.isPoll)
            'poll'
          else if (m.isContact)
            'contact card'
          else if (m.isEvent)
            'event'
          else if (m.isImage)
            'photo'
          else if (m.hasMedia)
            'file',
          m.deleted
              ? 'message deleted'
              : spoilerSafeText(AppState.snippetOf(m)),
          _timeLabel(m.createdAt),
          if (m.mine && !m.deleted) m.status.name,
        ].where((e) => e.isNotEmpty).join(', '),
        hint: 'Long press for message options',
        child: GestureDetector(
          onTap: _selected.isEmpty
              ? null
              : () => setState(() {
                  if (!_selected.remove(m.id)) _selected.add(m.id);
                }),
          onLongPress: () => _messageActions(m),
          child: Container(
            key: m.id == _highlightId ? _focusKey : null,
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
              border: _selected.contains(m.id) || m.id == _highlightId
                  ? Border.all(color: XColors.burntOrange, width: 2.5)
                  : null,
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
                        color: _senderColor(m.sender, dark),
                      ),
                    ),
                  ),
                if (!m.deleted && m.replyToSnippet != null)
                  InkWell(
                    onTap: () => _showReplyChain(m),
                    child: Container(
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
                  ),
                if (m.deleted)
                  Text(
                    m.deletedBy != null && m.deletedBy!.isNotEmpty && !m.mine
                        ? widget.state.strings.messageDeletedBy(m.deletedBy!)
                        : widget.state.strings.messageDeleted,
                    style: TextStyle(
                      fontStyle: FontStyle.italic,
                      color: textColor,
                    ),
                  )
                else ...[
                  _mediaBubble(m),
                  if (m.isPoll) _pollBubble(m),
                  if (m.isContact)
                    ContactBubble(state: widget.state, message: m),
                  if (m.isEvent)
                    EventBubble(
                      state: widget.state,
                      chat: _chat,
                      message: m,
                      rsvps: _eventRsvps[m.id] ?? const [],
                      onChanged: _load,
                    ),
                  if (m.body.isNotEmpty &&
                      !m.isPoll &&
                      !m.isSticker &&
                      !m.isContact &&
                      !m.isEvent)
                    _bodyWidget(m),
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
                          widget.state.strings.edited,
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
                        if (m.status.isQueued)
                          Semantics(
                            button: true,
                            label: widget.state.strings.retryNow,
                            excludeSemantics: true,
                            onTap: () => widget.state.retryMessage(m),
                            child: InkWell(
                              onTap: () => widget.state.retryMessage(m),
                              child: SizedBox(
                                width: 48,
                                height: 48,
                                child: Center(
                                  child: MessageTicks(status: m.status),
                                ),
                              ),
                            ),
                          )
                        else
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

  /// In-thread scam warnings (DM only, Settings > Account >
  /// Scam alerts). Warn-only, computed on-device from loaded
  /// incoming text; locked/deleted/view-once bodies excluded.
  /// First-contact link check only when the full history is
  /// loaded (no older page), so it never mislabels.
  List<String> _scamWarnings() {
    if (_chat.kind != ChatKind.dm) return const [];
    final policy = ScamAlertPolicy(
      enabled: widget.state.accountPrefs.scamAlerts,
    );
    final incoming = _messages
        .where((m) => !m.mine && !m.deleted && !m.locked && m.body.isNotEmpty)
        .toList();
    if (incoming.isEmpty && !_identityChanged) return const [];
    final warnings = <String>{
      ...policy.warnings(
        firstContact: !_hasMore && incoming.length == 1,
        identityChanged: _identityChanged,
        body: incoming.isEmpty ? '' : incoming.last.body,
      ),
      // Earliest message: only its first-contact link warning,
      // never stale code/money warnings from old messages.
      if (!_hasMore && incoming.length > 1)
        ...policy
            .warnings(
              firstContact: true,
              identityChanged: false,
              body: incoming.first.body,
            )
            .where((w) => w.startsWith('First message')),
    };
    return warnings.toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final strings = widget.state.strings;
    final subtitleColor = dark ? XColors.mutedDark : XColors.mutedLight;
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

    final typing = widget.state.typingNames(_chat.id);
    final subtitle = typing.isNotEmpty
        ? strings.typingLabel(typing.join(', '))
        : widget.state.presenceLabel(_chat) ??
              switch (_chat.kind) {
                ChatKind.group =>
                  _chat.left
                      ? strings.youLeftGroup
                      : _chat.joinState == 'full'
                      ? strings.groupFull
                      : _chat.joinState == 'waiting'
                      ? strings.waitingApproval
                      : _memberCount > 0
                      ? strings.memberCountLabel(_memberCount)
                      : strings.group,
                ChatKind.dm =>
                  _chat.username != null
                      ? '@${_chat.username}'
                      : strings.directMessage,
                ChatKind.saved => strings.onlyYouSeeThese,
              };
    final canSend =
        !_chat.left &&
        !widget.state.isBlockedChat(_chat) &&
        _chat.joinState != 'checking' &&
        _chat.joinState != 'waiting' &&
        _chat.joinState != 'declined' &&
        _chat.joinState != 'removed' &&
        _chat.joinState != 'banned' &&
        _chat.joinState != 'full';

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
                GroupAvatar(
                  name: _chat.title,
                  logo: _chat.logo,
                  radius: 20,
                  pending: widget.state.pendingAvatars.contains(_chat.id),
                ),
              const SizedBox(width: 10),
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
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
                        subtitle,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12, color: subtitleColor),
                      ),
                    ],
                  ),
                ),
              ),
              if (_chat.disappearMs > 0)
                Icon(Icons.timer, size: 18, color: subtitleColor),
            ],
          ),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.summarize_outlined),
            tooltip: strings.catchUp,
            onPressed: _showDigest,
          ),
          IconButton(
            icon: const Icon(Icons.photo_library),
            tooltip: strings.mediaInChat,
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) =>
                    ChatGalleryScreen(state: widget.state, chat: _chat),
              ),
            ),
          ),
          PopupMenuButton<String>(
            tooltip: strings.moreOptions,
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
                    _chat.kind == ChatKind.group
                        ? strings.groupInfo
                        : strings.chatInfo,
                  ),
                ),
              PopupMenuItem(value: 'wallpaper', child: Text(strings.wallpaper)),
            ],
          ),
        ],
      ),
      body: ChatWallpaperBackground(
        // Low-RAM: skip the doodle painter, flat background only.
        wallpaper: widget.state.lowRamMode
            ? ChatWallpaper.plain
            : ChatWallpaper.parse(widget.state.chatWallpaper),
        child: Column(
          children: [
            if (_pendingCount > 0)
              MaterialBanner(
                leading: const Icon(Icons.schedule_send),
                content: Text(strings.pendingToSend(_pendingCount)),
                actions: [
                  TextButton(
                    onPressed: () async {
                      await widget.state.retryOutbox();
                      await _load();
                    },
                    child: Text(strings.retryNow),
                  ),
                ],
              ),
            if (widget.state.isBlockedChat(_chat))
              MaterialBanner(
                content: Text(strings.blockedBanner),
                actions: [
                  TextButton(
                    onPressed: () async {
                      await confirmBlock(context, widget.state, _chat);
                      await _load();
                    },
                    child: Text(strings.unblock),
                  ),
                ],
              )
            else if (_chat.left)
              MaterialBanner(
                content: Text(strings.leftBanner),
                actions: const [SizedBox.shrink()],
              )
            else if (_chat.joinState == 'checking')
              MaterialBanner(
                content: Text(strings.checkingBanner),
                actions: [
                  TextButton(
                    onPressed: () async {
                      await widget.state.retryJoinCheck(_chat.id);
                      await _load();
                    },
                    child: const Text('Retry check'),
                  ),
                ],
              )
            else if (_chat.joinState == 'full')
              MaterialBanner(
                content: Text(strings.fullBanner),
                actions: const [SizedBox.shrink()],
              )
            else if (_chat.joinState == 'waiting' ||
                _chat.joinState == 'declined' ||
                _chat.joinState == 'removed' ||
                _chat.joinState == 'banned')
              MaterialBanner(
                content: Text(switch (_chat.joinState) {
                  'declined' => strings.declinedBanner,
                  'removed' => strings.removedBanner,
                  'banned' => strings.bannedBanner,
                  _ => strings.waitingBanner,
                }),
                actions: const [SizedBox.shrink()],
              )
            else
              ChatPill(icon: Icons.lock, label: strings.e2eePill),
            if (!_scamDismissed && _scamWarnings().isNotEmpty)
              MaterialBanner(
                leading: const Icon(Icons.warning_amber, color: Colors.orange),
                content: Text('Scam alert: ${_scamWarnings().join(' ')}'),
                actions: [
                  TextButton(
                    onPressed: () => setState(() => _scamDismissed = true),
                    child: Text(strings.dismiss),
                  ),
                ],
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
                        _pinned.length == 1
                            ? strings.pinnedLabel(
                                AppState.snippetOf(_pinned.last),
                              )
                            : strings.pinnedCountLabel(
                                _pinned.length,
                                AppState.snippetOf(_pinned.last),
                              ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13),
                      ),
                    ),
                    if (_pinned.length > 1)
                      TextButton(
                        onPressed: _pinnedSheet,
                        child: Text(strings.viewAll),
                      ),
                  ],
                ),
              ),
            if ((widget.state.downloadFailures[_chat.id] ?? const [])
                .isNotEmpty)
              MaterialBanner(
                leading: const Icon(Icons.cloud_off),
                content: Text(
                  strings.mediaDownloadsFailed(
                    widget.state.downloadFailures[_chat.id]!.length,
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () =>
                        widget.state.dismissDownloadFailures(_chat.id),
                    child: Text(strings.dismiss),
                  ),
                  TextButton(
                    onPressed: () async {
                      await widget.state.retryDownloadFailures(_chat.id);
                      await _load();
                    },
                    child: Text(strings.retry),
                  ),
                ],
              ),
            if (_hasMore)
              TextButton(
                onPressed: _loadingOlder ? null : _loadOlder,
                child: Text(
                  _loadingOlder ? strings.loading : strings.loadOlder,
                ),
              ),
            if (_scheduled.isNotEmpty)
              MaterialBanner(
                leading: const Icon(Icons.schedule_send),
                content: Text(
                  '${_scheduled.length} '
                  '${strings.scheduledLabel(_whenLabel(_scheduled.first.sendAt), _scheduled.first.body)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                actions: [
                  TextButton(
                    onPressed: _showScheduled,
                    child: Text(strings.view),
                  ),
                ],
              ),
            Expanded(
              child: _loadFailed && _messages.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ChatPill(label: strings.couldNotLoadMessages),
                          FilledButton(
                            onPressed: _load,
                            child: Text(strings.retry),
                          ),
                        ],
                      ),
                    )
                  : _messages.isEmpty && !_initialLoaded
                  ? Center(
                      child: Semantics(
                        liveRegion: true,
                        child: ChatPill(label: strings.loadingMessages),
                      ),
                    )
                  : _messages.isEmpty
                  ? Center(child: ChatPill(label: strings.noMessagesYet))
                  : ListView.builder(
                      controller: _scroll,
                      cacheExtent: widget.state.lowRamMode ? 300 : 900,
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
            if (_selected.isNotEmpty)
              ListTile(
                dense: true,
                leading: const Icon(Icons.check_circle),
                title: Text(strings.selectedCount(_selected.length)),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      icon: const Icon(Icons.forward),
                      tooltip: strings.forwardSelected,
                      onPressed: () => _forwardPicker(
                        _messages
                            .where((m) => _selected.contains(m.id))
                            .toList(),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      tooltip: strings.clearSelection,
                      onPressed: () => setState(() => _selected.clear()),
                    ),
                  ],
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
                            strings.replyTo(_replyTo!.sender),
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
                      tooltip: strings.cancelReply,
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
                              Icon(
                                _recorder.paused
                                    ? Icons.pause_circle
                                    : Icons.fiber_manual_record,
                                color: Colors.red,
                                size: 16,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                _fmtDuration(_recorder.elapsed.inMilliseconds),
                              ),
                              const SizedBox(width: 8),
                              Expanded(child: _waveform(_recorder.livePeaks)),
                              if (!_recorder.locked)
                                IconButton(
                                  icon: const Icon(Icons.lock_outline),
                                  tooltip: 'Lock recording (hands-free)',
                                  onPressed: () =>
                                      setState(() => _recorder.lock()),
                                )
                              else
                                const Icon(Icons.lock, size: 18),
                              IconButton(
                                icon: Icon(
                                  _recorder.paused
                                      ? Icons.play_arrow
                                      : Icons.pause,
                                ),
                                tooltip: _recorder.paused
                                    ? 'Resume recording'
                                    : 'Pause recording',
                                onPressed: () async {
                                  if (_recorder.paused) {
                                    await _recorder.resume();
                                  } else {
                                    await _recorder.pause();
                                  }
                                  if (mounted) setState(() {});
                                },
                              ),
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
            else
              ChatComposer(
                controller: _composer,
                empty: _composerEmpty,
                strings: strings,
                enabled: canSend,
                disabledHint: switch (_chat.joinState) {
                  'checking' => strings.checkingBanner,
                  'waiting' => strings.waitingBanner,
                  'full' => strings.fullBanner,
                  'banned' => strings.bannedBanner,
                  'declined' => strings.declinedBanner,
                  'removed' => strings.removedBanner,
                  _ => _chat.left ? strings.leftBanner : strings.blockedBanner,
                },
                enterIsSend: widget.state.enterSend,
                onEmoji: _emojiSheet,
                onAttach: _attachSheet,
                onCamera: _pickCamera,
                onMic: _startRecording,
                onMicLongPress: () => _startRecording(lock: true),
                onSend: _send,
                onSendLongPress: _scheduleComposer,
              ),
          ],
        ),
      ),
    );
  }
}
