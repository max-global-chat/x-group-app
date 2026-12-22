import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../core/theme.dart';
import '../data/notification_service.dart';
import '../data/group_meta.dart';
import '../data/models.dart';
import '../features/auth/sign_in_screen.dart';
import '../features/auth/welcome_screen.dart';
import '../features/explore/explore_screen.dart';
import '../features/group/join_screen.dart';
import '../features/home/home_screen.dart';
import '../features/privacy/discoverability_disclaimer.dart';
import '../features/privacy/lock_screen.dart';
import '../features/updates/channel_screen.dart';
import '../features/updates/updates_screen.dart';
import '../features/permissions/permission_flow_screen.dart';
import '../features/search/search_screen.dart';
import '../features/settings/settings_screen.dart';
import '../features/tools/tools_screen.dart';
import '../core/strings.dart' show appLanguages;
import 'app_state.dart';
import 'deep_link.dart';

class XGroupApp extends StatelessWidget {
  const XGroupApp({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) => MaterialApp(
        title: 'X Group',
        locale: Locale(state.effectiveLanguage),
        supportedLocales: [for (final l in appLanguages) Locale(l.code)],
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        // Accessibility: app text-size setting multiplies the
        // phone's own scale (clamped so layouts never break).
        builder: (context, child) {
          final media = MediaQuery.of(context);
          final system = media.textScaler.scale(1);
          return MediaQuery(
            data: media.copyWith(
              textScaler: TextScaler.linear(
                (system * state.textScale).clamp(0.85, 2.0),
              ),
              // Animations setting: off/reduced also honours the
              // phone's own reduce-motion (never re-enable what
              // the system disabled).
              disableAnimations:
                  media.disableAnimations || state.p6.animations != 'on',
            ),
            // App lock overlays the Navigator itself, so an open
            // chat route is covered too, not just Home.
            child: state.ready && state.appLock.locked
                ? LockScreen(state: state, onUnlocked: state.appUnlocked)
                : child ?? const SizedBox.shrink(),
          );
        },
        debugShowCheckedModeBanner: false,
        theme: xGroupTheme(
          Brightness.light,
          accent: state.p6.accent,
          highContrast: state.p6.highContrast,
          fontFamily: state.p6.fontFamily,
          animations: state.p6.animations == 'on',
        ),
        darkTheme: xGroupTheme(
          Brightness.dark,
          accent: state.p6.accent,
          highContrast: state.p6.highContrast,
          fontFamily: state.p6.fontFamily,
          animations: state.p6.animations == 'on',
        ),
        themeMode: switch (state.themeMode) {
          'light' => ThemeMode.light,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.system,
        },
        home: _Root(state: state),
      ),
    );
  }
}

class _Root extends StatefulWidget {
  const _Root({required this.state});
  final AppState state;

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> with WidgetsBindingObserver {
  bool _splashDone = false;
  bool _restored = false;
  bool? _needsPermissions;
  bool _setupDone = false;
  int _tab = 0; // 0 chats, 1 updates, 2 tools
  static const _deepLinkChannel = MethodChannel('dev.xgroup.app/deep_link');
  DeepLink? _pendingLink;
  bool _handlingLink = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final lock = widget.state.appLock;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      lock.onBackgrounded();
    } else if (state == AppLifecycleState.resumed) {
      if (lock.onResumed() && mounted) setState(() {});
      widget.state.onAppResumed();
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.state.addListener(_onStateForLock);
    widget.state.notifications.onTapChat = (chatId) async {
      // Signed out (explicit Logout): a stale shade alert must
      // never open a chat over Welcome.
      if (widget.state.signedOut && widget.state.signedOutExplicit) {
        return;
      }
      // Summary / generic payload: Home, never a phantom
      // chat (and never Saved messages).
      if (chatId == NotificationService.homePayload) {
        if (!mounted) return;
        Navigator.of(context).popUntil((r) => r.isFirst);
        setState(() => _tab = 0);
        return;
      }
      final chat = await widget.state.db.chat(chatId);
      if (chat == null ||
          !mounted ||
          (widget.state.signedOut && widget.state.signedOutExplicit)) {
        return;
      }
      if (chat.lockedChat) {
        await openLockedChats(
          context,
          widget.state,
          (c) => openChat(context, widget.state, c),
        );
      } else {
        await _openChatOrChannel(chat);
      }
    };
    // Warm deep links (onNewIntent) queue until the app is
    // past permissions/setup/unlock, then open.
    _deepLinkChannel.setMethodCallHandler((call) async {
      if (call.method == 'onLink' && call.arguments is String) {
        _queueLink(call.arguments as String);
      }
    });
    // No artificial splash delay: bootstrap runs behind the
    // splash and Home appears the moment it is ready.
    Future<void>(() async {
      if (!mounted) return;
      final needs = await widget.state.needsPermissionFlow;
      if (!mounted) return;
      setState(() {
        _splashDone = true;
        _needsPermissions = needs;
      });
      _wasLocked = widget.state.appLock.locked;
      // Cold link: Android intent first, route name fallback.
      String? cold;
      try {
        cold = await _deepLinkChannel.invokeMethod<String>('getInitialLink');
      } catch (_) {}
      cold ??= WidgetsBinding.instance.platformDispatcher.defaultRouteName;
      final link = DeepLinks.parse(cold);
      if (link != null) {
        _pendingLink = link;
      }
      await _maybeHandlePending();
    });
  }

  void _queueLink(String raw) {
    final link = DeepLinks.parse(raw);
    if (link == null) return;
    _pendingLink = link;
    unawaited(_maybeHandlePending());
  }

  bool get _gatesClear =>
      _splashDone &&
      widget.state.ready &&
      _needsPermissions == false &&
      (_setupDone || !widget.state.needsIdentitySetup) &&
      !widget.state.needsDiscoverabilityNotice &&
      !widget.state.appLock.locked;

  /// Deep link wins over last-chat restore, but only after
  /// permissions, first-open ID setup and app unlock.
  Future<void> _maybeHandlePending() async {
    if (!_gatesClear || _handlingLink || !mounted) return;
    final link = _pendingLink;
    if (link == null) {
      await _restoreLastChat();
      return;
    }
    _pendingLink = null;
    _handlingLink = true;
    // The link wins: last-chat/notification restore must not
    // also fire on a later state change and stack a second
    // chat over the invite.
    _restored = true;
    widget.state.notifications.takeLaunchChatId();
    try {
      await openDeepLink(context, widget.state, link);
    } finally {
      _handlingLink = false;
    }
  }

  bool _pendingCheckScheduled = false;

  /// Re-check pending work after the current frame. State
  /// notifications can arrive mid-build; navigation must not.
  void _schedulePendingCheck() {
    if (_pendingCheckScheduled) return;
    _pendingCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingCheckScheduled = false;
      if (mounted) unawaited(_maybeHandlePending());
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  bool _wasLocked = false;
  void _onStateForLock() {
    if (widget.state.signedOut && (_setupDone || _restored)) {
      _setupDone = false;
      _restored = false;
      if (mounted) setState(() {});
    }
    final locked = widget.state.appLock.locked;
    if (_wasLocked && !locked && _splashDone) {
      // Just unlocked: now deep-link/last-chat restore may run.
      unawaited(_maybeHandlePending());
    }
    _wasLocked = locked;
    // Cold start: bootstrap (state.ready) usually flips AFTER
    // the initState future already queued the invite link /
    // checked restore and found the gates shut. Nothing
    // retried then, so the invite and last chat were dropped.
    // Any state change that leaves the gates clear with work
    // pending retries it (ready flip, sign-in, disclaimer
    // ack, unlock…). _restored/_pendingLink make it one-shot.
    if (_gatesClear && (_pendingLink != null || !_restored)) {
      _schedulePendingCheck();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.state.removeListener(_onStateForLock);
    super.dispose();
  }

  Future<void> _restoreLastChat() async {
    if (_restored || widget.state.appLock.locked) return;
    _restored = true;
    // Notification tap (cold start) wins over last-chat restore.
    final launchId = widget.state.notifications.takeLaunchChatId();
    if (launchId == NotificationService.homePayload) {
      return; // summary tap: stay on Home
    }
    final id = launchId ?? widget.state.lastChatId;
    if (id == null) return;
    final chat = await widget.state.db.chat(id);
    if (chat == null || !mounted) return;
    if (chat.lockedChat) {
      // A cold notification tap on a locked chat routes to
      // the unlock flow, then opens that chat. A plain
      // last-chat restore never does (stay on Home).
      if (launchId != null) {
        await openLockedChats(
          context,
          widget.state,
          (c) => openChat(context, widget.state, c),
        );
      }
      return;
    }
    await _openChatOrChannel(chat);
  }

  /// Channel rooms open in the Updates channel feed, never as
  /// a group chat (notification tap / last-chat restore).
  Future<void> _openChatOrChannel(Chat chat) async {
    if (!mounted) return;
    if (widget.state.isChannelRoom(chat.id)) {
      setState(() => _tab = 1);
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => ChannelScreen(state: widget.state, chat: chat),
        ),
      );
    } else {
      await openChat(context, widget.state, chat);
    }
  }

  Future<void> _newChatSheet() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.person_search),
              title: const Text('New message'),
              subtitle: const Text('Find a person by name, @username or code'),
              onTap: () => Navigator.pop(context, 'message'),
            ),
            ListTile(
              leading: const Icon(Icons.group_add),
              title: Text(widget.state.strings.newGroup),
              onTap: () => Navigator.pop(context, 'new'),
            ),
            ListTile(
              leading: const Icon(Icons.link),
              title: Text(widget.state.strings.joinWithLink),
              onTap: () => Navigator.pop(context, 'join'),
            ),
          ],
        ),
      ),
    );
    if (!mounted) return;
    if (choice == 'message') {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => SearchScreen(state: widget.state),
        ),
      );
    } else if (choice == 'new') {
      await _newGroup();
    } else if (choice == 'join' && mounted) {
      await showJoinWithLinkDialog(context, widget.state);
    }
  }

  Future<void> _newGroup() async {
    final controller = TextEditingController();
    String? error;
    final name = await showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: Text(widget.state.strings.newGroup),
          content: TextField(
            controller: controller,
            autofocus: true,
            maxLength: 40,
            decoration: InputDecoration(
              hintText: widget.state.strings.groupName,
              errorText: error,
            ),
            onChanged: (_) => setState(() => error = null),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(widget.state.strings.cancel),
            ),
            FilledButton(
              onPressed: () {
                final clean = GroupMetaProtocol.cleanName(controller.text);
                if (clean.isEmpty) {
                  setState(
                    () =>
                        error = 'Give the group a name (up to 40 characters).',
                  );
                } else {
                  Navigator.pop(context, clean);
                }
              },
              child: Text(widget.state.strings.create),
            ),
          ],
        ),
      ),
    );
    if (name == null || !mounted) return;
    try {
      final chat = await widget.state.createGroup(name);
      if (mounted) await openChat(context, widget.state, chat);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('$e'.replaceFirst('Invalid argument(s): ', '')),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Rebuild when bootstrap finishes behind the splash.
    return AnimatedBuilder(
      animation: widget.state,
      builder: (context, _) => _buildRoot(context),
    );
  }

  Widget _buildRoot(BuildContext context) {
    if (widget.state.bootstrapError != null) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Image.asset('assets/logo.png', width: 96, height: 96),
                const SizedBox(height: 16),
                Text(
                  'X Group could not start',
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 12),
                Text(widget.state.bootstrapError!, textAlign: TextAlign.center),
                const SizedBox(height: 20),
                FilledButton(
                  onPressed: () => widget.state.bootstrap(),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (widget.state.identityRestoreRequired) {
      final hindi = widget.state.effectiveLanguage == 'hi';
      return Scaffold(
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Image.asset('assets/logo.png', width: 96, height: 96),
                const SizedBox(height: 20),
                Text(
                  hindi
                      ? 'अपनी पुरानी ID वापस लाएँ'
                      : 'Restore your existing ID',
                  style: Theme.of(context).textTheme.headlineSmall,
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 12),
                Text(
                  hindi
                      ? 'इस फ़ोन पर पुराने चैट/अकाउंट के संकेत मिले, लेकिन आपकी ID की कुंजी नहीं मिली। नई ID नहीं बनाई गई है। साइन इन करके अपनी पुरानी ID वापस लाएँ।'
                      : 'This phone has signs of your existing chats/account, but your ID key was not found. No new ID has been created. Sign in to restore your existing ID.',
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 24),
                FilledButton(
                  key: const Key('identity-restore-signin'),
                  onPressed: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => SignInScreen(state: widget.state),
                      ),
                    );
                    await widget.state.resumeAfterIdentityRestore();
                    if (mounted) setState(() {});
                  },
                  child: Text(
                    hindi ? 'साइन इन करके वापस लाएँ' : 'Sign in to restore',
                  ),
                ),
                const SizedBox(height: 8),
                TextButton(
                  key: const Key('identity-create-new'),
                  onPressed: () async {
                    final confirmed = await showDialog<bool>(
                      context: context,
                      builder: (context) => AlertDialog(
                        title: Text(
                          hindi ? 'नई ID बनाएँ?' : 'Create a new ID?',
                        ),
                        content: Text(
                          hindi
                              ? 'पुरानी ID और उससे जुड़े चैट इस नई ID में नहीं आएँगे।'
                              : 'Your old ID and chats tied to it will not move to this new ID.',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(context, false),
                            child: Text(hindi ? 'रद्द करें' : 'Cancel'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(context, true),
                            child: Text(
                              hindi ? 'नई ID बनाएँ' : 'Create new ID',
                            ),
                          ),
                        ],
                      ),
                    );
                    if (confirmed == true) {
                      await widget.state
                          .createFreshIdentityAfterRestorePrompt();
                      if (mounted) setState(() {});
                    }
                  },
                  child: Text(
                    hindi ? 'नई ID बनाएँ' : 'Create a new ID instead',
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (!_splashDone || !widget.state.ready) {
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ExcludeSemantics(
                child: Image.asset('assets/logo.png', width: 140, height: 140),
              ),
              const SizedBox(height: 16),
              Text(
                'X Group',
                style: Theme.of(context).textTheme.headlineMedium,
              ),
            ],
          ),
        ),
      );
    }
    if (!_setupDone && widget.state.needsIdentitySetup) {
      return WelcomeScreen(
        state: widget.state,
        onDone: () {
          if (!mounted) return;
          // Login first, permissions after: the permission
          // flow below runs only once welcome is done.
          setState(() => _setupDone = true);
          if (_needsPermissions != true) {
            unawaited(_maybeHandlePending());
          }
        },
      );
    }
    if (_needsPermissions == true) {
      return PermissionFlowScreen(
        state: widget.state,
        onDone: () async {
          if (!mounted) return;
          setState(() => _needsPermissions = false);
          await _maybeHandlePending();
        },
      );
    }
    // Existing users who predate mandatory discoverability:
    // one-time disclaimer notice, then never again.
    if (widget.state.needsDiscoverabilityNotice) {
      return DiscoverabilityNoticeScreen(
        state: widget.state,
        onDone: () {
          if (!mounted) return;
          setState(() {});
          unawaited(_maybeHandlePending());
        },
      );
    }
    return AnimatedBuilder(
      animation: widget.state,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: Row(
            children: [
              ExcludeSemantics(
                child: Image.asset('assets/logo.png', width: 36, height: 36),
              ),
              const SizedBox(width: 10),
              Text(switch (_tab) {
                1 => widget.state.strings.updates,
                2 => widget.state.strings.tools,
                _ => 'X Group',
              }),
            ],
          ),
          actions: [
            IconButton(
              icon: const Icon(Icons.explore),
              tooltip: 'Explore groups',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => ExploreScreen(state: widget.state),
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.search),
              tooltip: widget.state.strings.findPeople,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SearchScreen(state: widget.state),
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.settings),
              tooltip: widget.state.strings.settings,
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SettingsScreen(state: widget.state),
                ),
              ),
            ),
          ],
        ),
        body: switch (_tab) {
          1 => UpdatesScreen(state: widget.state),
          // Single Tools route: bottom tab and Account >
          // Business Platform both land on this same screen.
          2 => ToolsScreen(state: widget.state, embedded: true),
          _ => HomeScreen(
            state: widget.state,
            onOpenChat: (chat) => openChat(context, widget.state, chat),
          ),
        },
        bottomNavigationBar: NavigationBar(
          selectedIndex: _tab,
          onDestinationSelected: (i) => setState(() => _tab = i),
          destinations: [
            NavigationDestination(
              icon: Badge(
                isLabelVisible: widget.state.visibleChats.any(
                  (c) => c.unread > 0,
                ),
                label: Text(
                  '${widget.state.visibleChats.fold<int>(0, (a, c) => a + c.unread)}',
                ),
                child: const Icon(Icons.chat_bubble_outline),
              ),
              selectedIcon: const Icon(Icons.chat_bubble),
              label: widget.state.strings.chats,
            ),
            NavigationDestination(
              icon: Badge(
                isLabelVisible: widget.state.statusUpdates.any(
                  (s) => !s.mine && !s.viewed,
                ),
                child: const Icon(Icons.donut_large_outlined),
              ),
              selectedIcon: const Icon(Icons.donut_large),
              label: widget.state.strings.updates,
            ),
            NavigationDestination(
              icon: const Icon(Icons.storefront_outlined),
              selectedIcon: const Icon(Icons.storefront),
              label: widget.state.strings.tools,
            ),
          ],
        ),
        floatingActionButton: _tab != 0
            ? null
            : FloatingActionButton(
                onPressed: _newChatSheet,
                tooltip: 'New message',
                child: const Icon(Icons.chat, size: 26),
              ),
      ),
    );
  }
}
