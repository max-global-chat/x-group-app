import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:share_plus/share_plus.dart';

import '../../data/auth/auth_models.dart';
import '../../data/auth/profile_photo.dart';
import '../group/group_avatar.dart' show cachedDataUrlBytes;

/// Shareable handle QR card (phase 5): photo or initials,
/// display name, @handle, invite QR + link. Contains only the
/// username — no phone number, email, code or device id.
class HandleCard extends StatelessWidget {
  const HandleCard({
    super.key,
    required this.username,
    this.displayName,
    this.photoDataUrl,
    this.bio,
    this.showActions = true,
  });
  final String username;
  final String? displayName;
  final String? photoDataUrl;
  final String? bio;
  final bool showActions;

  @override
  Widget build(BuildContext context) {
    final invite = InviteLinks.forUsername(username);
    final photo = photoDataUrl;
    return Card(
      key: const Key('handle-card'),
      child: Padding(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircleAvatar(
              radius: 36,
              backgroundImage: photo == null
                  ? null
                  : MemoryImage(cachedDataUrlBytes(photo) ?? Uint8List(0)),
              child: photo == null
                  ? Text(
                      initialsFor(displayName: displayName, username: username),
                      style: const TextStyle(fontSize: 26),
                    )
                  : null,
            ),
            const SizedBox(height: 10),
            if (displayName != null && displayName!.trim().isNotEmpty)
              Text(
                displayName!,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            Text('@$username', style: Theme.of(context).textTheme.titleLarge),
            if (bio != null && bio!.trim().isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(bio!, textAlign: TextAlign.center),
            ],
            const SizedBox(height: 14),
            QrImageView(data: invite, size: 180, backgroundColor: Colors.white),
            const SizedBox(height: 8),
            SelectableText(invite, textAlign: TextAlign.center),
            const Text(
              'Scan or share to message me on X Group. '
              'No phone number needed.',
              textAlign: TextAlign.center,
            ),
            if (showActions)
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  TextButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: invite));
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Invite link copied')),
                        );
                      }
                    },
                    icon: const Icon(Icons.copy),
                    label: const Text('Copy link'),
                  ),
                  TextButton.icon(
                    onPressed: () => SharePlus.instance.share(
                      ShareParams(text: 'Message me on X Group: $invite'),
                    ),
                    icon: const Icon(Icons.share),
                    label: const Text('Share'),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}
