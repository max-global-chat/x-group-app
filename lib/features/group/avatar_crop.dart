import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../../data/image_compressor.dart';

/// Square-crop picker for DP/group logo: drag to position,
/// slider to zoom. Returns the chosen [SquareCrop] or null.
/// The actual crop+WebP encode happens in
/// [AvatarCompressor.squareAvatar] so UI and tests share it.
Future<SquareCrop?> showAvatarCrop(
  BuildContext context,
  Uint8List bytes, {
  String title = 'Crop photo',
}) {
  var crop = const SquareCrop();
  return showDialog<SquareCrop>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setLocal) => AlertDialog(
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: GestureDetector(
                onPanUpdate: (d) {
                  setLocal(() {
                    crop = SquareCrop(
                      left: (crop.left - d.delta.dx / 260).clamp(0.0, 1.0),
                      top: (crop.top - d.delta.dy / 260).clamp(0.0, 1.0),
                      zoom: crop.zoom,
                    );
                  });
                },
                child: SizedBox(
                  width: 260,
                  height: 260,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Image.memory(
                        bytes,
                        fit: BoxFit.cover,
                        cacheWidth: 780,
                        alignment: Alignment(
                          crop.left * 2 - 1,
                          crop.top * 2 - 1,
                        ),
                        scale: 1 / crop.zoom,
                      ),
                      const IgnorePointer(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border.fromBorderSide(
                              BorderSide(color: Colors.white70, width: 2),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Drag to position · saved as a square WebP (512-1024px)',
              style: TextStyle(fontSize: 12),
            ),
            Row(
              children: [
                const Icon(Icons.zoom_out, size: 18),
                Expanded(
                  child: Slider(
                    value: crop.zoom,
                    min: 1,
                    max: 3,
                    divisions: 20,
                    label: '${crop.zoom.toStringAsFixed(1)}x',
                    onChanged: (v) => setLocal(
                      () => crop = SquareCrop(
                        left: crop.left,
                        top: crop.top,
                        zoom: v,
                      ),
                    ),
                  ),
                ),
                const Icon(Icons.zoom_in, size: 18),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, crop),
            child: const Text('Use photo'),
          ),
        ],
      ),
    ),
  );
}
