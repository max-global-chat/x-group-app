import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../data/group_meta.dart';
import '../features/group/join_screen.dart';
import '../features/home/home_screen.dart';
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

class _RootState extends State<_Root> {
  bool _splashDone = false;
  bool _restored = false;
  bool? _needsPermissions;

  @override
  void initState() {
    super.initState();
    widget.state.notifications.onTapChat = (chatId) async {
      final chat = await widget.state.db.chat(chatId);
      if (chat != null && mounted) await openChat(context, widget.state, chat);
    };
    Future<void>.delayed(const Duration(milliseconds: 900), () async {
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
      if (!needs) {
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

  Future<void> _restoreLastChat() async {
    if (_restored) return;
    _restored = true;
    // Notification tap (cold start) wins over last-chat restore.
    final id =
        widget.state.notifications.takeLaunchChatId() ??
        widget.state.lastChatId;
    if (id == null) return;
    final chat = await widget.state.db.chat(id);
    if (chat != null && mounted) {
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
              title: const Text('New group'),
              onTap: () => Navigator.pop(context, 'new'),
            ),
            ListTile(
              leading: const Icon(Icons.link),
              title: const Text('Join with invite link'),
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
        title: const Text('New group'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLength: 40,
          decoration: const InputDecoration(hintText: 'Group name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('Create'),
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
              Image.asset('assets/logo.png', width: 140, height: 140),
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
              Image.asset('assets/logo.png', width: 36, height: 36),
              const SizedBox(width: 10),
              const Text('X Group'),
            ],
          ),
          actions: [
            IconButton(
              icon: const Icon(Icons.search),
              tooltip: 'Find people',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SearchScreen(state: widget.state),
                ),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.settings),
              tooltip: 'Settings',
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => SettingsScreen(state: widget.state),
                ),
              ),
            ),
          ],
        ),
        body: HomeScreen(
          state: widget.state,
          onOpenChat: (chat) => openChat(context, widget.state, chat),
        ),
        floatingActionButton: FloatingActionButton(
          onPressed: _newChatSheet,
          tooltip: 'New group or join with invite link',
          child: const Icon(Icons.add),
        ),
      ),
    );
  }
}
