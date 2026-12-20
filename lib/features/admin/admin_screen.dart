import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../../data/device_first.dart';
import '../../data/media_store.dart';

/// Super Admin (owner) dashboard.
///
/// Owner-only: the password is checked server-side against a
/// hash in server config; the returned token lives in this
/// screen's memory only and is never persisted. Stats and
/// moderation are METADATA ONLY — messages are end-to-end
/// encrypted, so nobody, including the owner, can read content
/// here. Monetization hooks stay OFF; no payments exist.
class AdminScreen extends StatefulWidget {
  const AdminScreen({super.key, required this.state});
  final AppState state;

  @override
  State<AdminScreen> createState() => _AdminScreenState();
}

class _AdminScreenState extends State<AdminScreen> {
  final _password = TextEditingController();
  final _target = TextEditingController();
  final _broadcast = TextEditingController();
  String? _token;
  OwnerAdminStats? _stats;
  bool _busy = false;
  String? _message;

  @override
  void dispose() {
    _password.dispose();
    _target.dispose();
    _broadcast.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() work) async {
    setState(() {
      _busy = true;
      _message = null;
    });
    try {
      await work();
    } catch (e) {
      if (mounted) setState(() => _message = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _login() => _run(() async {
    final token = await widget.state.api.ownerLogin(_password.text);
    _password.clear();
    final stats = await widget.state.api.ownerStats(token);
    if (!mounted) return;
    setState(() {
      _token = token;
      _stats = stats;
    });
  });

  Future<void> _refresh() => _run(() async {
    final stats = await widget.state.api.ownerStats(_token!);
    if (mounted) setState(() => _stats = stats);
  });

  Future<void> _action(String action, Map<String, dynamic> payload) =>
      _run(() async {
        final result = await widget.state.api.ownerAction(
          _token!,
          action,
          payload,
        );
        if (mounted) {
          setState(() => _message = '${result['message'] ?? 'Done.'}');
        }
        await _refresh();
      });

  @override
  Widget build(BuildContext context) {
    final stats = _stats;
    return Scaffold(
      appBar: AppBar(title: const Text('Owner dashboard')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Card(
            child: Padding(
              padding: EdgeInsets.all(12),
              child: Text(
                'End-to-end encrypted: this dashboard shows counts '
                'and metadata only. Nobody — including the owner — '
                'can read message content.',
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (_token == null) ...[
            TextField(
              controller: _password,
              obscureText: true,
              decoration: const InputDecoration(
                labelText: 'Owner password',
                helperText: 'Checked on the server. Never stored in the app.',
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _login(),
            ),
            const SizedBox(height: 12),
            FilledButton(
              onPressed: _busy || _password.text.isEmpty ? null : _login,
              child: const Text('Sign in'),
            ),
          ] else if (stats != null) ...[
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                _stat('Daily active', '${stats.dau}'),
                _stat('Monthly active', '${stats.mau}'),
                _stat('Groups', '${stats.groups}'),
                _stat('Public groups', '${stats.publicGroups}'),
                _stat('Relay copies waiting', '${stats.relayMessages}'),
                _stat('Media chunks waiting', '${stats.relayChunks}'),
                _stat('Server disk', MediaStore.formatBytes(stats.diskBytes)),
                _stat('Open reports', '${stats.openReports}'),
                _stat(
                  'Monetization hooks',
                  stats.monetization.enabled ? 'On (explore only)' : 'Off',
                ),
              ],
            ),
            const SizedBox(height: 16),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton(
                  onPressed: _busy ? null : _refresh,
                  child: const Text('Refresh'),
                ),
                OutlinedButton(
                  onPressed: _busy ? null : () => _action('cleanup', const {}),
                  child: const Text('Run cleanup now'),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _token = null;
                    _stats = null;
                  }),
                  child: const Text('Sign out'),
                ),
              ],
            ),
            const Divider(height: 32),
            const Text(
              'Moderation (metadata only)',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            TextField(
              controller: _target,
              decoration: const InputDecoration(
                labelText: 'Group room (gc-…) or user pubkey',
              ),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              children: [
                for (final action in [
                  'verify_group',
                  'suspend_group',
                  'ban_pubkey',
                  'unban_pubkey',
                ])
                  OutlinedButton(
                    onPressed: _busy || _target.text.trim().isEmpty
                        ? null
                        : () =>
                              _action(action, {'target': _target.text.trim()}),
                    child: Text(action.replaceAll('_', ' ')),
                  ),
              ],
            ),
            const Divider(height: 32),
            const Text(
              'Announcement broadcast',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            TextField(
              controller: _broadcast,
              maxLength: 280,
              decoration: const InputDecoration(
                labelText: 'Announcement (plain text, clearly from X Group)',
              ),
              onChanged: (_) => setState(() {}),
            ),
            FilledButton(
              onPressed: _busy || _broadcast.text.trim().isEmpty
                  ? null
                  : () =>
                        _action('broadcast', {'text': _broadcast.text.trim()}),
              child: const Text('Send announcement'),
            ),
          ],
          if (_busy) const LinearProgressIndicator(),
          if (_message != null) ...[
            const SizedBox(height: 12),
            Text(_message!),
          ],
        ],
      ),
    );
  }

  Widget _stat(String label, String value) => Semantics(
    label: '$label: $value',
    excludeSemantics: true,
    child: Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(value, style: Theme.of(context).textTheme.titleLarge),
            Text(label),
          ],
        ),
      ),
    ),
  );
}
