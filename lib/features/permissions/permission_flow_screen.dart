import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/permission_service.dart';

/// First-open permission flow (once, user-tapped so Android
/// reliably shows the system dialogs). Explains the WhatsApp
/// model: chats/media live on the user's own phone storage.
/// Never blocks chat — "Not now" goes straight in, and every
/// permission can be changed later in Settings > Permissions.
class PermissionFlowScreen extends StatefulWidget {
  const PermissionFlowScreen({
    super.key,
    required this.state,
    required this.onDone,
  });
  final AppState state;
  final VoidCallback onDone;
  @override
  State<PermissionFlowScreen> createState() => _PermissionFlowScreenState();
}

class _PermissionFlowScreenState extends State<PermissionFlowScreen> {
  bool _busy = false;
  Map<AppPermission, PermissionState> _results = const {};

  Future<void> _allow() async {
    setState(() => _busy = true);
    final results = await widget.state.permissions.requestFirstOpen();
    await widget.state.completePermissionFlow();
    if (!mounted) return;
    setState(() {
      _results = results;
      _busy = false;
    });
    widget.onDone();
  }

  Future<void> _skip() async {
    await widget.state.completePermissionFlow();
    if (mounted) widget.onDone();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 24),
              Image.asset('assets/logo.png', width: 96, height: 96),
              const SizedBox(height: 20),
              Text(
                'Your chats stay on your phone',
                style: Theme.of(context).textTheme.headlineSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              const Text(
                'Like WhatsApp, X Group stores your chats and media '
                'on your own device — not on our storage. Allow '
                'notifications so messages alert you, and media '
                'access so you can send and save photos, videos '
                'and files from your phone.',
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              for (final p in PermissionFlow.firstOpen)
                ListTile(
                  leading: Icon(switch (p) {
                    AppPermission.notifications => Icons.notifications,
                    AppPermission.photos => Icons.photo,
                    AppPermission.videos => Icons.videocam,
                    _ => Icons.folder,
                  }),
                  title: Text(p.label),
                  subtitle: Text(_results[p]?.label ?? p.why),
                ),
              const Spacer(),
              FilledButton(
                onPressed: _busy ? null : _allow,
                child: Text(_busy ? 'Asking…' : 'Allow notifications & media'),
              ),
              TextButton(
                onPressed: _busy ? null : _skip,
                child: const Text('Not now'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
