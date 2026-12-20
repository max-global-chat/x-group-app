import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import '../core/theme.dart';
import '../data/group_meta.dart';
import '../features/explore/explore_screen.dart';
import '../features/group/join_screen.dart';
import '../features/home/home_screen.dart';
import '../features/privacy/lock_screen.dart';
import '../features/status/status_screen.dart';
import '../features/permissions/permission_flow_screen.dart';
import '../features/search/search_screen.dart';
import '../features/settings/settings_screen.dart';
import 'app_state.dart';

class XGroupApp extends StatelessWidget {
  const XGroupApp({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) => MaterialApp(
        title: 'X Group',
        locale: Locale(state.language),
        supportedLocales: const [Locale('en'), Locale('hi')],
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
            ),
            // App lock overlays the Navigator itself, so an open
            // chat route is covered too, not just Home.
            child: state.ready && state.appLock.locked
                ? LockScreen(state: state, onUnlocked: state.appUnlocked)
                : child ?? const SizedBox.shrink(),
          );
        },
        debugShowCheckedModeBanner: false,
        theme: xGroupTheme(Brightness.light),
        darkTheme: xGroupTheme(Brightness.dark),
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
  int _tab = 0; // 0 chats, 1 status

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final lock = widget.state.appLock;
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      lock.onBackgrounded();
    } else if (state == AppLifecycleState.resumed) {
      if (lock.onResumed() && mounted) setState(() {});
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.state.addListener(_onStateForLock);
    widget.state.notifications.onTapChat = (chatId) async {
      final chat = await widget.state.db.chat(chatId);
      if (chat == null || !mounted) return;
      if (chat.lockedChat) {
        await openLockedChats(
          context,
          widget.state,
          (c) => openChat(context, widget.state, c),
        );
      } else {
        await openChat(context, widget.state, chat);
      }
    };
    // No artificial splash delay: bootstrap runs behind the
    // splash and Home appears the moment it is ready.
    Future<void>(() async {
      if (!mounted) return;
      // v2 flow: explicit screen, user taps Allow, THEN Android
      // shows system dialogs. (v1 set its flag before a timer-fired
      // request; a swallowed request meant no prompt, ever.)
      final needs = await widget.state.needsPermissionFlow;
      if (!mounted) return;
      setState(() {
        _splashDone = true;
        _needsPermissions = needs;
      });
      _wasLocked = widget.state.appLock.locked;
      if (!needs && !widget.state.appLock.locked) {
        // Deep link (xgroup://join?g=… / https://x-group.is-a.dev/#g=…)
        // wins over last-chat restore. Fragment links only reach
        // the app when Android App Links verify; pasting the link
        // in Join-with-link always works.
        final route =
            WidgetsBinding.instance.platformDispatcher.defaultRouteName;
        final roomId = GroupMetaProtocol.parseInvite(route);
        if (roomId != null && mounted) {
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) =>
                  JoinGroupScreen(state: widget.state, roomId: roomId),
            ),
          );
        } else {
          await _restoreLastChat();
        }
      }
    });
  }

  bool _wasLocked = false;
  void _onStateForLock() {
    final locked = widget.state.appLock.locked;
    if (_wasLocked && !locked && _splashDone) {
      // Just unlocked: now deep-link/last-chat restore may run.
      _restoreLastChat();
    }
    _wasLocked = locked;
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
    final id =
        widget.state.notifications.takeLaunchChatId() ??
        widget.state.lastChatId;
    if (id == null) return;
    final chat = await widget.state.db.chat(id);
    // Never restore straight into a locked chat.
    if (chat != null && !chat.lockedChat && mounted) {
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
    if (choice == 'new') {
      await _newGroup();
    } else if (choice == 'join' && mounted) {
      await showJoinWithLinkDialog(context, widget.state);
    }
  }

  Future<void> _newGroup() async {
    final controller = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(widget.state.strings.newGroup),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 40,
          decoration: InputDecoration(hintText: widget.state.strings.groupName),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(widget.state.strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: Text(widget.state.strings.create),
          ),
        ],
      ),
    );
    if (name == null || name.trim().isEmpty || !mounted) return;
    final chat = await widget.state.createGroup(name);
    if (mounted) await openChat(context, widget.state, chat);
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
    if (_needsPermissions == true) {
      return PermissionFlowScreen(
        state: widget.state,
        onDone: () async {
          if (!mounted) return;
          setState(() => _needsPermissions = false);
          await _restoreLastChat();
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
              Text(_tab == 1 ? 'Status' : 'X Group'),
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
        body: _tab == 1
            ? StatusScreen(state: widget.state)
            : HomeScreen(
                state: widget.state,
                onOpenChat: (chat) => openChat(context, widget.state, chat),
              ),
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
              label: widget.state.strings.status,
            ),
          ],
        ),
        floatingActionButton: _tab == 1
            ? null
            : FloatingActionButton(
                onPressed: _newChatSheet,
                tooltip: widget.state.strings.newGroupOrJoin,
                child: const Icon(Icons.chat, size: 26),
              ),
      ),
    );
  }
}
