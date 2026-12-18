import 'package:flutter/material.dart';

import '../../app/app_state.dart';
import '../auth/sign_in_screen.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key, required this.state});
  final AppState state;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: AnimatedBuilder(
        animation: state,
        builder: (context, _) => ListView(
          children: [
            ListTile(
              leading: Image.asset('assets/logo.png', width: 52, height: 52),
              title: Text(state.profile.displayName),
              subtitle: Text(
                [
                  if (state.profile.username != null)
                    '@${state.profile.username}',
                  if (state.profile.code != null) state.profile.code!,
                  'ID ${state.identity.fingerprint}',
                ].join(' · '),
              ),
              trailing: const Icon(Icons.edit),
              onTap: () => _editName(context),
            ),
            const Divider(),
            ListTile(
              leading: const Icon(Icons.account_circle),
              title: Text(
                state.accountUsername == null
                    ? 'Account & recovery'
                    : 'Signed in as ${state.accountUsername}',
              ),
              subtitle: Text(
                state.accountUsername == null
                    ? 'Optional — restore your identity after deleting the app'
                    : 'Tap to sign out',
              ),
              onTap: () async {
                if (state.accountUsername == null) {
                  await Navigator.of(context).push<bool>(
                    MaterialPageRoute(
                      builder: (_) => SignInScreen(state: state),
                    ),
                  );
                } else {
                  await state.signOut();
                }
              },
            ),
            SwitchListTile(
              secondary: const Icon(Icons.notifications),
              title: const Text('Show message preview in notifications'),
              value: state.showPreview,
              onChanged: state.setShowPreview,
            ),
            ListTile(
              leading: const Icon(Icons.notification_add),
              title: const Text('Allow notifications'),
              subtitle: const Text(
                'System permission — change later in phone Settings',
              ),
              onTap: () async {
                final granted = await state.notifications.requestPermission();
                if (!context.mounted) return;
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      granted
                          ? 'Notifications allowed.'
                          : 'Notifications are off in phone Settings.',
                    ),
                  ),
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.send),
              title: const Text('Send test notification'),
              onTap: () => state.notifications.showMessage(
                chatId: 'saved',
                title: 'X Group',
                body: 'Preview test — this text shows in the notification.',
                showPreview: state.showPreview,
              ),
            ),
            const ListTile(
              leading: Icon(Icons.lock),
              title: Text('Encryption'),
              subtitle: Text(
                'Identity keys are stored in this phone\'s keystore. '
                'Signal end-to-end encryption is being wired next; '
                'this build does not claim it yet.',
              ),
            ),
            const ListTile(
              leading: Icon(Icons.info_outline),
              title: Text('About X Group'),
              subtitle: Text(
                'Unlimited messages. Chats stay on your phone, '
                'unlimited, until you delete them.',
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _editName(BuildContext context) async {
    final controller = TextEditingController(text: state.profile.displayName);
    final name = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Display name'),
        content: TextField(
          controller: controller,
          maxLength: 30,
          autofocus: true,
        ),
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
    if (name != null && name.trim().isNotEmpty) {
      await state.setDisplayName(name);
    }
  }
}
