import 'package:flutter/material.dart';

import '../core/theme.dart';
import '../features/home/home_screen.dart';
import '../features/search/search_screen.dart';
import '../features/settings/settings_screen.dart';
import 'app_state.dart';

class XGroupApp extends StatelessWidget {
  const XGroupApp({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'X Group',
      debugShowCheckedModeBanner: false,
      theme: xGroupTheme(Brightness.light),
      darkTheme: xGroupTheme(Brightness.dark),
      home: _Root(state: state),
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

  @override
  void initState() {
    super.initState();
    widget.state.notifications.onTapChat = (chatId) async {
      final chat = await widget.state.db.chat(chatId);
      if (chat != null && mounted) await openChat(context, widget.state, chat);
    };
    Future<void>.delayed(const Duration(milliseconds: 900), () async {
      if (!mounted) return;
      setState(() => _splashDone = true);
      // First open: one system notification-permission ask (device-level).
      final asked = await widget.state.db.setting('notif_asked');
      if (asked == null) {
        await widget.state.db.setSetting('notif_asked', '1');
        await widget.state.notifications.requestPermission();
      }
      await _restoreLastChat();
    });
  }

  Future<void> _restoreLastChat() async {
    if (_restored) return;
    _restored = true;
    final id = widget.state.lastChatId;
    if (id == null) return;
    final chat = await widget.state.db.chat(id);
    if (chat != null && mounted) {
      await openChat(context, widget.state, chat);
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
          maxLength: 60,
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
          onPressed: _newGroup,
          tooltip: 'New group',
          child: const Icon(Icons.add),
        ),
      ),
    );
  }
}
