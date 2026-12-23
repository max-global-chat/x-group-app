import 'dart:convert';
import 'dart:typed_data' show Int64List;
import 'dart:ui' show Color;

import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Local notifications: the surface both live sync and the FCM
/// background wake post to. FCM itself is data-only (no content
/// ever reaches Google); the phone decrypts and shows this.
///
/// Notification id is a STABLE hash of the chat id (FNV-1a):
/// Dart's String.hashCode is not guaranteed identical across
/// isolates/runs, so the background isolate's notification and
/// the foreground's cancel-on-open could use different ids —
/// duplicate alerts that never clear. Same chat = same id =
/// replace, never stack duplicates.
class NotificationService {
  NotificationService([FlutterLocalNotificationsPlugin? plugin])
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();
  final FlutterLocalNotificationsPlugin _plugin;
  void Function(String chatId)? onTapChat;

  /// Foreground action (reply/mark-read/mute) handler, wired by
  /// AppState. Background actions go through
  /// [backgroundActionHandler] (top-level, set in main).
  void Function(String actionId, String chatId, String? input)? onAction;
  DidReceiveBackgroundNotificationResponseCallback? backgroundActionHandler;

  static const actionReply = 'reply';
  static const actionMarkRead = 'mark_read';

  /// Mute durations. Android shows at most 3 actions in the
  /// shade, so Reply / Mark read / Mute 1h are the visible
  /// three; 8h and always are handled end-to-end (wake_service)
  /// for any surface that can offer them (chat mute menu).
  static const actionMute = 'mute'; // always
  static const actionMute1h = 'mute_1h';
  static const actionMute8h = 'mute_8h';
  static bool isMuteAction(String actionId) =>
      actionId == actionMute ||
      actionId == actionMute1h ||
      actionId == actionMute8h;

  /// Mute length for an action; null = always (no expiry).
  static Duration? muteDurationFor(String actionId) => switch (actionId) {
    actionMute1h => const Duration(hours: 1),
    actionMute8h => const Duration(hours: 8),
    _ => null,
  };

  /// Summary / invalid-room tap target: Home, never Saved
  /// messages. Not a chat id — tap handlers must treat it (and
  /// any unknown id) as "stay on Home".
  static const homePayload = '__home__';
  static const groupKey = 'xgroup_messages';
  static int get summaryId => idForChat('__summary__');

  /// Sound/vibrate dedupe: re-alerting the same chat inside
  /// this window updates silently (content still replaces).
  static const alertDedupeMs = 2500;
  final Map<String, int> _lastAlertAt = {};
  static bool shouldAlert(int? lastMs, int nowMs) =>
      lastMs == null || nowMs - lastMs >= alertDedupeMs;

  /// Recent lines per chat for MessagingStyle grouping.
  final Map<String, List<(String, String, int)>> _lines = {};
  bool sound = true;
  bool vibrate = true;

  /// Phase-6 notification preferences. Android freezes a
  /// channel's sound/vibration/lights/importance at creation,
  /// so each combination selects its own channel variant (see
  /// [channelIdFor]); the values below are the live selection.
  String vibratePattern = 'default'; // default|short|long
  String ledColor = 'off'; // off|green|orange|blue|white
  bool badgeEnabled = true;
  bool highPriority = true;
  String messageTone = 'default'; // default|chime|pop
  String statusTone = 'default';

  static const ledColors = <String, Color>{
    'green': Color(0xFF00A884),
    'orange': Color(0xFFF5A623),
    'blue': Color(0xFF53BDEB),
    'white': Color(0xFFFFFFFF),
  };

  static Int64List? vibrationPatternFor(String pattern) => switch (pattern) {
    'short' => Int64List.fromList([0, 80]),
    'long' => Int64List.fromList([0, 400, 150, 400]),
    _ => null, // system default pattern
  };

  /// Raw-resource sound for a tone choice; null = system default.
  static AndroidNotificationSound? soundFor(String tone) => switch (tone) {
    'chime' => const RawResourceAndroidNotificationSound('tone_chime'),
    'pop' => const RawResourceAndroidNotificationSound('tone_pop'),
    _ => null,
  };

  /// Grouped lines must survive isolate death: every closed-app
  /// wake is a fresh isolate, so in-memory lines alone made
  /// each wake replace the grouped notification with a single
  /// line. The owner wires these to DB settings
  /// (`notif_lines:<chatId>`, see wake_service.wireLineStore);
  /// lines are the already-redacted title/body shown in the
  /// shade (generic when preview is off or the chat is locked),
  /// capped at 5, dropped after 24h, cleared on cancel.
  Future<List<(String, String, int)>> Function(String chatId)? loadLines;
  Future<void> Function(String chatId, List<(String, String, int)> lines)?
  saveLines;

  /// Persistent never-re-notify claim (DB ledger, wired by
  /// wireLineStore in every isolate). Returns true only for
  /// the first alert ever for that message id — across app
  /// open/resume/restart/pull/wake concurrency. Null in unit
  /// tests that do not wire it (legacy allow).
  Future<bool> Function(String alertId, String chatId)? claimAlert;
  Future<void> Function(String alertId)? releaseAlert;

  /// Persisted badge-summary count: _lastBadgeCount alone
  /// reset every process, so every app open re-posted the
  /// "N unread" summary — the same notification coming back.
  Future<int?> Function()? loadBadgeCount;
  Future<void> Function(int count)? saveBadgeCount;

  static String encodeLines(List<(String, String, int)> lines) => jsonEncode([
    for (final l in lines)
      {
        't': l.$1.length > 80 ? l.$1.substring(0, 80) : l.$1,
        'b': l.$2.length > 200 ? l.$2.substring(0, 200) : l.$2,
        'at': l.$3,
      },
  ]);

  static List<(String, String, int)> decodeLines(String? raw, {int? nowMs}) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final cutoff =
          (nowMs ?? DateTime.now().millisecondsSinceEpoch) - 86400000;
      final out = <(String, String, int)>[];
      for (final e in decoded) {
        if (e is Map &&
            e['t'] is String &&
            e['b'] is String &&
            e['at'] is num) {
          final at = (e['at'] as num).toInt();
          if (at >= cutoff) out.add((e['t'] as String, e['b'] as String, at));
        }
      }
      return out.length > 5 ? out.sublist(out.length - 5) : out;
    } catch (_) {
      return const [];
    }
  }

  /// Apply the user's sound/vibrate toggles. Call on load (the
  /// toggles were read into AppState but never pushed here, so
  /// a restart silently re-enabled sound+vibrate until the
  /// user re-toggled) and on every toggle change.
  void applySoundVibrate({required bool sound, required bool vibrate}) {
    this.sound = sound;
    this.vibrate = vibrate;
  }

  /// Apply the phase-6 preferences (from P6Settings) in one go.
  /// Call on load in EVERY isolate that may alert (UI + wake),
  /// and on every settings change.
  void applyPreferences({
    required String vibratePattern,
    required String ledColor,
    required bool badge,
    required bool highPriority,
    required String messageTone,
    required String statusTone,
  }) {
    this.vibratePattern = vibratePattern;
    this.ledColor = ledColor;
    badgeEnabled = badge;
    this.highPriority = highPriority;
    this.messageTone = messageTone;
    this.statusTone = statusTone;
  }

  /// Real channel the next alert will use (diagnostics must
  /// not hard-code "sound + vibrate").
  String get activeChannelId => channelIdFor(
    sound: sound,
    vibrate: vibrate,
    tone: messageTone,
    pattern: vibratePattern,
    led: ledColor,
    badge: badgeEnabled,
    highPriority: highPriority,
  );
  String get channelDescription =>
      'Channel: Messages ($activeChannelId, '
      '${highPriority ? 'high' : 'default'} importance, '
      'sound ${sound ? 'on ($messageTone)' : 'off'}, '
      'vibrate ${vibrate ? 'on ($vibratePattern)' : 'off'}, '
      'LED $ledColor, badge ${badgeEnabled ? 'on' : 'off'})';
  bool _ready = false;
  String? _launchChatId;

  /// Base channel (sound+vibrate). Android freezes a channel's
  /// sound/vibration at creation, so the in-app toggles select
  /// among channel variants instead of pretending per-message
  /// flags work on Android 8+.
  static const channelId = 'messages_v2';

  /// Channel variant id. The all-defaults combination keeps the
  /// legacy v2 ids (existing installs keep their channel and
  /// any system-side tweaks); any phase-6 deviation gets a v3
  /// id encoding the full combination, because Android will not
  /// mutate an existing channel's sound/lights/importance.
  static String channelIdFor({
    required bool sound,
    required bool vibrate,
    String tone = 'default',
    String pattern = 'default',
    String led = 'off',
    bool badge = true,
    bool highPriority = true,
  }) {
    if (tone == 'default' &&
        pattern == 'default' &&
        led == 'off' &&
        badge &&
        highPriority) {
      return switch ((sound, vibrate)) {
        (true, true) => channelId,
        (true, false) => 'messages_v2_s',
        (false, true) => 'messages_v2_v',
        (false, false) => 'messages_v2_q',
      };
    }
    return 'messages_v3_${sound ? tone : 'silent'}'
        '_${vibrate ? pattern : 'novib'}'
        '_led$led${badge ? '' : '_nobadge'}'
        '${highPriority ? '' : '_normal'}';
  }

  AndroidNotificationChannel _channelFor(
    bool sound,
    bool vibrate, {
    String? tone,
  }) {
    final t = tone ?? messageTone;
    return AndroidNotificationChannel(
      channelIdFor(
        sound: sound,
        vibrate: vibrate,
        tone: t,
        pattern: vibratePattern,
        led: ledColor,
        badge: badgeEnabled,
        highPriority: highPriority,
      ),
      'Messages',
      description: 'New X Group messages',
      importance: highPriority ? Importance.high : Importance.defaultImportance,
      playSound: sound,
      sound: sound ? soundFor(t) : null,
      enableVibration: vibrate,
      vibrationPattern: vibrate ? vibrationPatternFor(vibratePattern) : null,
      enableLights: ledColor != 'off',
      ledColor: ledColors[ledColor],
      showBadge: badgeEnabled,
    );
  }

  /// Stable cross-isolate notification id for a chat.
  static int idForChat(String chatId) {
    var hash = 0x811c9dc5;
    for (final unit in chatId.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash == 0 ? 1 : hash;
  }

  Future<void> init() async {
    if (_ready) return;
    const settings = InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        requestAlertPermission: false,
        requestBadgePermission: false,
        requestSoundPermission: false,
      ),
    );
    await _plugin.initialize(
      settings,
      onDidReceiveNotificationResponse: (r) {
        final p = r.payload;
        if (p == null || p.isEmpty) return;
        final action = r.actionId;
        if (action != null && action.isNotEmpty) {
          onAction?.call(action, p, r.input);
        } else {
          onTapChat?.call(p);
        }
      },
      onDidReceiveBackgroundNotificationResponse: backgroundActionHandler,
    );
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    // Legacy sound/vibrate variants plus the exact active
    // phase-6 variant. Other variants are created on demand by
    // _ensureChannel when settings change — pre-creating every
    // combination would flood system notification settings.
    for (final s in [true, false]) {
      for (final v in [true, false]) {
        await android?.createNotificationChannel(
          AndroidNotificationChannel(
            channelIdFor(sound: s, vibrate: v),
            'Messages',
            description: 'New X Group messages',
            importance: Importance.high,
            playSound: s,
            enableVibration: v,
            showBadge: true,
          ),
        );
      }
    }
    await android?.createNotificationChannel(_channelFor(sound, vibrate));
    await android?.createNotificationChannel(
      _channelFor(sound, vibrate, tone: statusTone),
    );
    final launch = await _plugin.getNotificationAppLaunchDetails();
    if (launch?.didNotificationLaunchApp ?? false) {
      _launchChatId = launch?.notificationResponse?.payload;
    }
    _ready = true;
  }

  /// Create the exact active variant channel if this isolate
  /// has not yet (settings may have changed since init).
  Future<void> _ensureChannel(String tone) async {
    try {
      final android = _plugin
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >();
      await android?.createNotificationChannel(
        _channelFor(sound, vibrate, tone: tone),
      );
      await android?.createNotificationChannel(
        _channelFor(false, false, tone: tone),
      );
    } catch (_) {}
  }

  String? takeLaunchChatId() {
    final id = _launchChatId;
    _launchChatId = null;
    return (id == null || id.isEmpty) ? null : id;
  }

  Future<bool> requestPermission() async {
    await init();
    final a = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return await a?.requestNotificationsPermission() ?? true;
  }

  Future<bool> areEnabled() async {
    await init();
    final a = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    return await a?.areNotificationsEnabled() ?? true;
  }

  /// Last summary count actually posted by THIS isolate.
  /// reloadChats() calls setBadge on every sync change;
  /// re-posting the identical summary each time resurrects
  /// it after the user swiped it away / read the chat, which
  /// reads as "the notification keeps coming back".
  int? _lastBadgeCount;

  /// Launcher badge: carried by the notification `number` +
  /// channel showBadge (Android has no standard badge API;
  /// launcher variance applies, and swiping the alert away can
  /// clear the badge while unread remains in-app).
  /// app_badge_plus was removed: its Gradle script breaks on the
  /// current toolchain (CI-proven), and a badge plugin must never
  /// block the build.
  Future<void> setBadge(int count) async {
    // Silent group summary: Android groups per-chat alerts
    // under this; it must never sound/vibrate itself.
    try {
      if (count <= 0 || !badgeEnabled) {
        _lastBadgeCount = 0;
        try {
          await saveBadgeCount?.call(0);
        } catch (_) {}
        try {
          await init();
          await _plugin.cancel(summaryId);
        } catch (_) {}
        _lines.clear();
        return;
      }
      if (_lastBadgeCount == null) {
        try {
          _lastBadgeCount = await loadBadgeCount?.call();
        } catch (_) {}
      }
      if (_lastBadgeCount == count) return;
      _lastBadgeCount = count;
      try {
        await saveBadgeCount?.call(count);
      } catch (_) {}
      await init();
      final channel = _channelFor(false, false);
      await _plugin.show(
        summaryId,
        'X Group',
        '$count unread message${count == 1 ? '' : 's'}',
        NotificationDetails(
          android: AndroidNotificationDetails(
            channel.id,
            channel.name,
            channelDescription: channel.description,
            importance: Importance.low,
            priority: Priority.low,
            playSound: false,
            enableVibration: false,
            number: count,
            groupKey: groupKey,
            setAsGroupSummary: true,
            groupAlertBehavior: GroupAlertBehavior.children,
            onlyAlertOnce: true,
            silent: true,
          ),
        ),
        payload: homePayload,
      );
    } catch (_) {}
  }

  /// Shade actions (Android cap: 3 visible). Locked chats and
  /// non-chat payloads get none — callers pass actions:false
  /// for locked chats so Reply cannot bypass the lock.
  static List<AndroidNotificationAction> shadeActions(String chatId) =>
      (chatId == 'saved' || chatId == homePayload)
      ? const []
      : const [
          AndroidNotificationAction(
            actionReply,
            'Reply',
            inputs: [AndroidNotificationActionInput(label: 'Reply…')],
            semanticAction: SemanticAction.reply,
          ),
          AndroidNotificationAction(
            actionMarkRead,
            'Mark read',
            semanticAction: SemanticAction.markAsRead,
          ),
          AndroidNotificationAction(
            actionMute1h,
            'Mute 1h',
            semanticAction: SemanticAction.mute,
          ),
        ];

  Future<void> showMessage({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
    int? whenMs,
    int chatUnread = 0,
    bool actions = true,
  }) => _showMessage(
    chatId: chatId,
    title: title,
    body: body,
    showPreview: showPreview,
    badgeCount: badgeCount,
    whenMs: whenMs,
    chatUnread: chatUnread,
    actions: actions,
    tone: messageTone,
  );

  /// Alert at most once per [alertId] (message id), ever.
  /// The claim is taken BEFORE showing so concurrent
  /// pull/wake/resume cannot double-alert; released only if
  /// showing throws (never displayed). Returns whether shown.
  Future<bool> showMessageOnce({
    required String alertId,
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
    int? whenMs,
    int chatUnread = 0,
    bool actions = true,
  }) async {
    if (alertId.isNotEmpty && claimAlert != null) {
      bool won;
      try {
        won = await claimAlert!(alertId, chatId);
      } catch (_) {
        won = true; // ledger unavailable: alert beats silence once
      }
      if (!won) return false;
    }
    try {
      // Replace the server FCM generic floor for this chat
      // with the local preview — one shade entry, not two.
      await cancelFcmFloor(chatId);
      await showMessage(
        chatId: chatId,
        title: title,
        body: body,
        showPreview: showPreview,
        badgeCount: badgeCount,
        whenMs: whenMs,
        chatUnread: chatUnread,
        actions: actions,
      );
      return true;
    } catch (_) {
      try {
        await releaseAlert?.call(alertId);
      } catch (_) {}
      rethrow;
    }
  }

  /// Digest variant: claim every id; show only if at least
  /// one was never alerted before.
  Future<bool> showDigestOnce({
    required List<String> alertIds,
    required String chatId,
    required String title,
    required List<String> lines,
    int badgeCount = 0,
    bool actions = true,
  }) async {
    var anyNew = alertIds.isEmpty || claimAlert == null;
    for (final id in alertIds) {
      try {
        if (await claimAlert?.call(id, chatId) ?? true) anyNew = true;
      } catch (_) {
        anyNew = true;
      }
    }
    if (!anyNew) return false;
    await cancelFcmFloor(chatId);
    await showDigest(
      chatId: chatId,
      title: title,
      lines: lines,
      badgeCount: badgeCount,
      actions: actions,
    );
    return true;
  }

  static const _nativeChannel = MethodChannel('dev.xgroup.app/notifications');

  /// Server FCM floor tag (fcm.php): sha256(room) first 32 hex.
  static Future<String> fcmFloorTag(String chatId) async {
    final hash = await Sha256().hash(chatId.codeUnits);
    return hash.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .substring(0, 32);
  }

  /// Cancel the Android-displayed FCM generic floor for a
  /// chat (different id/tag from the local alert, so
  /// cancel(idForChat) never cleared it — it lingered and
  /// reappeared as "the same notification" after reading).
  Future<void> cancelFcmFloor(String chatId) async {
    if (chatId == homePayload || chatId == 'saved') return;
    try {
      await _nativeChannel.invokeMethod('cancelTag', {
        'tag': await fcmFloorTag(chatId),
      });
    } catch (_) {
      // Non-Android / test isolate: nothing to cancel.
    }
  }

  /// Status alert: same stable per-chat id/grouping, but the
  /// user's separate status tone. No shade actions (a status is
  /// not a message to reply to from the shade).
  Future<void> showStatusAlert({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
  }) async {
    try {
      await _showMessage(
        chatId: chatId,
        title: title,
        body: body,
        showPreview: showPreview,
        badgeCount: badgeCount,
        actions: false,
        tone: statusTone,
      );
    } catch (_) {
      // Alert surface unavailable (test isolate): status itself
      // is already filed; never let the alert break filing.
    }
  }

  /// Reaction alert (someone reacted to my message).
  Future<void> showReactionAlert({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
  }) async {
    try {
      await _showMessage(
        chatId: chatId,
        title: title,
        body: body,
        showPreview: showPreview,
        badgeCount: badgeCount,
        actions: false,
        tone: messageTone,
      );
    } catch (_) {}
  }

  Future<void> _showMessage({
    required String chatId,
    required String title,
    required String body,
    bool showPreview = true,
    int badgeCount = 0,
    int? whenMs,
    int chatUnread = 0,
    bool actions = true,
    required String tone,
  }) async {
    await init();
    await _ensureChannel(tone);
    var text = showPreview && body.isNotEmpty ? body : 'New message';
    if (chatUnread > 1 && showPreview) {
      text = '$text  ·  $chatUnread unread';
    }
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final alert = shouldAlert(_lastAlertAt[chatId], nowMs);
    if (alert) _lastAlertAt[chatId] = nowMs;
    final channel = _channelFor(sound && alert, vibrate && alert, tone: tone);
    var lines = _lines[chatId];
    if (lines == null) {
      // Fresh isolate (closed-app wake): restore grouped lines
      // persisted by the previous isolate instead of replacing
      // the group with this single line.
      lines = [];
      try {
        lines.addAll(await loadLines?.call(chatId) ?? const []);
      } catch (_) {}
      _lines[chatId] = lines;
    }
    final lineAt = whenMs ?? nowMs;
    final dupAt = lines.indexWhere(
      (l) => l.$1 == title && l.$2 == text && l.$3 == lineAt,
    );
    if (dupAt >= 0) {
      lines.removeAt(dupAt);
    }
    lines.add((title, text, lineAt));
    if (lines.length > 5) lines.removeRange(0, lines.length - 5);
    try {
      await saveLines?.call(chatId, List.of(lines));
    } catch (_) {}
    await _plugin.show(
      idForChat(chatId),
      title,
      text,
      NotificationDetails(
        android: AndroidNotificationDetails(
          channel.id,
          channel.name,
          channelDescription: channel.description,
          importance: Importance.high,
          priority: Priority.high,
          playSound: sound && alert,
          enableVibration: vibrate && alert,
          number: badgeCount > 0 ? badgeCount : null,
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.private,
          when: whenMs,
          showWhen: whenMs != null,
          groupKey: groupKey,
          groupAlertBehavior: GroupAlertBehavior.children,
          onlyAlertOnce: !alert,
          styleInformation: MessagingStyleInformation(
            const Person(name: 'You'),
            conversationTitle: title,
            groupConversation: true,
            messages: [
              for (final line in lines)
                Message(
                  line.$2,
                  DateTime.fromMillisecondsSinceEpoch(line.$3),
                  Person(name: line.$1),
                ),
            ],
          ),
          actions: actions ? shadeActions(chatId) : const [],
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: badgeEnabled,
          presentSound: sound,
          badgeNumber: badgeEnabled ? badgeCount : 0,
        ),
      ),
      payload: chatId,
    );
    if (badgeCount > 0) await setBadge(badgeCount);
  }

  /// Digest summary: one notification for a burst in a chat,
  /// inbox-style lines (preview toggle honoured by caller
  /// passing generic lines when preview is off).
  Future<void> showDigest({
    required String chatId,
    required String title,
    required List<String> lines,
    int badgeCount = 0,
    bool actions = true,
  }) async {
    await init();
    await _ensureChannel(messageTone);
    final count = lines.length;
    await _plugin.show(
      idForChat(chatId),
      title,
      '$count new messages',
      NotificationDetails(
        android: AndroidNotificationDetails(
          channelIdFor(
            sound: sound,
            vibrate: vibrate,
            tone: messageTone,
            pattern: vibratePattern,
            led: ledColor,
            badge: badgeEnabled,
            highPriority: highPriority,
          ),
          'Messages',
          channelDescription: 'New chat messages',
          importance: highPriority
              ? Importance.high
              : Importance.defaultImportance,
          priority: highPriority ? Priority.high : Priority.defaultPriority,
          playSound: sound,
          sound: sound ? soundFor(messageTone) : null,
          enableVibration: vibrate,
          vibrationPattern: vibrate
              ? vibrationPatternFor(vibratePattern)
              : null,
          enableLights: ledColor != 'off',
          ledColor: ledColors[ledColor],
          ledOnMs: ledColor == 'off' ? null : 1000,
          ledOffMs: ledColor == 'off' ? null : 2000,
          number: badgeEnabled && badgeCount > 0 ? badgeCount : null,
          category: AndroidNotificationCategory.message,
          visibility: NotificationVisibility.private,
          groupKey: groupKey,
          groupAlertBehavior: GroupAlertBehavior.children,
          actions: actions ? shadeActions(chatId) : const [],
          styleInformation: InboxStyleInformation(
            lines.take(6).toList(),
            contentTitle: title,
            summaryText: '$count new messages',
          ),
        ),
        iOS: DarwinNotificationDetails(
          presentAlert: true,
          presentBadge: badgeEnabled,
          presentSound: sound,
          badgeNumber: badgeEnabled ? badgeCount : 0,
          threadIdentifier: chatId,
        ),
      ),
      payload: chatId,
    );
  }

  Future<void> cancelForChat(String chatId) async {
    _lines.remove(chatId);
    _lastAlertAt.remove(chatId);
    try {
      await saveLines?.call(chatId, const []);
    } catch (_) {}
    await cancelFcmFloor(chatId);
    try {
      await init();
      await _plugin.cancel(idForChat(chatId));
    } catch (_) {
      // Plugin unavailable in this isolate: the DB state
      // (read/muted) is already correct; alert clears on open.
    }
  }
}

abstract interface class PushService {
  Future<void> register();
  String get transportName;
}

class LocalOnlyPush implements PushService {
  @override
  Future<void> register() async {}
  @override
  String get transportName =>
      'Local only — closed-app push needs the Firebase project (not created yet)';
}
