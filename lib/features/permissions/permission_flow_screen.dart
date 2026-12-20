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
  bool _asked = false;
  String? _error;
  Map<AppPermission, PermissionState> _results = const {};

  bool get _anyDenied => _results.values.any((r) => !r.usable);

  Future<void> _allow() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final results = await widget.state.permissions.requestFirstOpen();
      // Explicit FCM permission ask on this user tap only —
      // fetchToken/tryInit/register never prompt, so without
      // this the Firebase side never got its permission ask
      // and closed-app push stayed unregistered.
      try {
        await widget.state.push?.requestPermission();
      } catch (_) {}
      await widget.state.completePermissionFlow(results);
      if (!mounted) return;
      setState(() {
        _results = results;
        _asked = true;
      });
      // Results are shown first; only auto-continue when
      // everything was allowed. Denials get honest guidance.
      if (!_anyDenied) widget.onDone();
    } catch (_) {
      if (mounted) {
        setState(
          () => _error =
              'Permissions could not be requested. You can allow '
              'them later in Settings > Permissions.',
        );
      }
      try {
        await widget.state.completePermissionFlow();
      } catch (_) {}
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _skip() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.state.completePermissionFlow();
    } catch (_) {
      // Never trap the user on this screen.
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        widget.onDone();
      }
    }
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
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              if (_asked && _anyDenied) ...[
                const SizedBox(height: 12),
                const Text(
                  'Some permissions are off. Chat still works — '
                  'without notifications, messages only alert you '
                  'when you open the app. You can change this any '
                  'time in Settings > Permissions or your phone '
                  'Settings.',
                  textAlign: TextAlign.center,
                ),
              ],
              const Spacer(),
              if (_asked && _anyDenied) ...[
                FilledButton(
                  onPressed: _busy ? null : widget.onDone,
                  child: const Text('Continue'),
                ),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => widget.state.permissions.openSettings(),
                  child: const Text('Open phone Settings'),
                ),
              ] else ...[
                FilledButton(
                  onPressed: _busy ? null : _allow,
                  child: Text(
                    _busy ? 'Asking…' : 'Allow notifications & media',
                  ),
                ),
                TextButton(
                  onPressed: _busy ? null : _skip,
                  child: const Text('Not now'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
