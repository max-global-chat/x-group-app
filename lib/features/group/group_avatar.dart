import 'dart:convert';

import 'package:flutter/material.dart';

/// Group/member avatar: data-URL logo when present (PWA shape,
/// <=200k chars), otherwise initials. Never fetches a remote
/// picture — a peer-chosen URL would ping that host.
class GroupAvatar extends StatelessWidget {
  const GroupAvatar({
    super.key,
    required this.name,
    this.logo,
    this.radius = 26,
  });

  final String name;
  final String? logo;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final dataUrl = logo;
    if (dataUrl != null && dataUrl.startsWith('data:image/')) {
      final comma = dataUrl.indexOf(',');
      if (comma > 0) {
        try {
          final bytes = base64Decode(dataUrl.substring(comma + 1));
          return CircleAvatar(
            radius: radius,
            backgroundImage: MemoryImage(bytes),
          );
        } catch (_) {
          // Fall through to initials on a corrupt logo.
        }
      }
    }
    return CircleAvatar(
      radius: radius,
      backgroundColor: Theme.of(context).colorScheme.primaryContainer,
      child: Text(
        name.isEmpty ? '?' : name.characters.first.toUpperCase(),
        style: TextStyle(fontSize: radius * 0.8),
      ),
    );
  }
}
