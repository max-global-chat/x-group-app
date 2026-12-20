import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

/// Group/member avatar: data-URL logo when present (PWA shape,
/// <=200k chars), otherwise initials. Optimistic: initials paint
/// immediately and the photo fades in over them once decoded;
/// [pending] shows a small spinner while a change publishes.
/// Never fetches a remote picture — a peer-chosen URL would
/// ping that host. Decoded bytes are cached (bounded) so list
/// scrolling does not re-decode base64 every frame.
class GroupAvatar extends StatelessWidget {
  const GroupAvatar({
    super.key,
    required this.name,
    this.logo,
    this.radius = 26,
    this.pending = false,
  });

  final String name;
  final String? logo;
  final double radius;
  final bool pending;

  static final Map<String, Uint8List> _cache = {};

  static Uint8List? _bytesFor(String dataUrl) {
    final cached = _cache[dataUrl];
    if (cached != null) return cached;
    final comma = dataUrl.indexOf(',');
    if (comma <= 0) return null;
    try {
      final bytes = base64Decode(dataUrl.substring(comma + 1));
      if (_cache.length >= 64) _cache.clear();
      return _cache[dataUrl] = bytes;
    } catch (_) {
      return null;
    }
  }

  String get _initials {
    final parts = name.trim().split(RegExp(r'\s+')).where((p) => p.isNotEmpty);
    if (parts.isEmpty) return '?';
    return parts.take(2).map((p) => p.characters.first.toUpperCase()).join();
  }

  @override
  Widget build(BuildContext context) {
    final dataUrl = logo;
    final bytes = (dataUrl != null && dataUrl.startsWith('data:image/'))
        ? _bytesFor(dataUrl)
        : null;
    // Decorative: the surrounding row/tile names the person or
    // group; initials/photo must not be read out separately.
    return ExcludeSemantics(
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          CircleAvatar(
            radius: radius,
            backgroundColor: Theme.of(context).colorScheme.primaryContainer,
            child: Text(_initials, style: TextStyle(fontSize: radius * 0.72)),
          ),
          if (bytes != null)
            ClipOval(
              child: Image.memory(
                bytes,
                width: radius * 2,
                height: radius * 2,
                fit: BoxFit.cover,
                cacheWidth: (radius * 4).round(),
                frameBuilder: (context, child, frame, wasSync) =>
                    AnimatedOpacity(
                      opacity: frame == null ? 0 : 1,
                      duration: const Duration(milliseconds: 180),
                      child: child,
                    ),
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          if (pending)
            Positioned(
              right: -2,
              bottom: -2,
              child: SizedBox(
                width: 14,
                height: 14,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  backgroundColor: Theme.of(context).scaffoldBackgroundColor,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
