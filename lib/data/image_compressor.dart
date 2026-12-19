import 'dart:convert';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'device_first.dart';

/// WhatsApp-style image sizing: the user picks ANY photo; the app
/// resizes + compresses it automatically to the target below and
/// tells them the resulting size. Nothing is rejected for being
/// "too large" — quality/dimensions step down until it fits.
abstract final class ImageTargets {
  /// Profile photo: small square, data URL must stay <=30k chars.
  static const profile = ImageTarget(maxDimension: 256, maxBytes: 21000);
  static const profileGuidance =
      'Any photo works — we shrink it to 256×256, under ~21 KB, '
      'automatically.';

  /// Group photo: data URL <=200k chars (PWA cap).
  static const group = ImageTarget(maxDimension: 384, maxBytes: 145000);
  static const groupGuidance =
      'Any photo works — we shrink it to 384×384, under ~145 KB, '
      'automatically.';

  /// Chat photo: readable but light on data/storage.
  static const media = ImageTarget(maxDimension: 1600, maxBytes: 900000);

  /// 4G/3G adaptive WebP caps (see AdaptiveQuality).
  static ImageTarget adaptive(AdaptiveQuality q) =>
      ImageTarget(maxDimension: q.maxDimension, maxBytes: q.maxBytes);
  static const mediaGuidance =
      'Photos are resized to at most 1600px and ~900 KB before '
      'sending, like WhatsApp. Files are sent as-is.';
}

class ImageTarget {
  const ImageTarget({required this.maxDimension, required this.maxBytes});
  final int maxDimension;
  final int maxBytes;
}

class CompressedImage {
  const CompressedImage({
    required this.bytes,
    required this.width,
    required this.height,
    required this.originalBytes,
    this.mimeType = 'image/jpeg',
  });
  final Uint8List bytes;
  final int width;
  final int height;
  final int originalBytes;
  final String mimeType;
  bool get isWebP => mimeType == 'image/webp';
  String get dataUrl => 'data:$mimeType;base64,${base64Encode(bytes)}';
  String get sizeLabel => formatSize(bytes.length);
  static String formatSize(int bytes) => bytes < 1024
      ? '$bytes B'
      : bytes < 1024 * 1024
      ? '${(bytes / 1024).toStringAsFixed(0)} KB'
      : '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

abstract final class ImageCompressor {
  /// Decode, bake orientation, resize + JPEG-compress until the
  /// result fits [target]. Returns null only when the bytes are
  /// not a decodable image (caller then explains, never silent).
  static CompressedImage? compress(List<int> input, ImageTarget target) {
    final decoded = img.decodeImage(Uint8List.fromList(input));
    if (decoded == null) return null;
    var image = img.bakeOrientation(decoded);
    var dimension = target.maxDimension;
    // Step dimensions down only if quality alone cannot fit.
    for (var round = 0; round < 6; round++) {
      final resized = (image.width > dimension || image.height > dimension)
          ? img.copyResize(
              image,
              width: image.width >= image.height ? dimension : null,
              height: image.height > image.width ? dimension : null,
              interpolation: img.Interpolation.average,
            )
          : image;
      for (final quality in const [82, 72, 62, 52, 42, 32]) {
        final bytes = img.encodeJpg(resized, quality: quality);
        if (bytes.length <= target.maxBytes) {
          return CompressedImage(
            bytes: bytes,
            width: resized.width,
            height: resized.height,
            originalBytes: input.length,
          );
        }
      }
      dimension = (dimension * 0.75).round();
      image = resized;
    }
    // Last resort: smallest attempt, still returned (never reject).
    final bytes = img.encodeJpg(image, quality: 28);
    return CompressedImage(
      bytes: bytes,
      width: image.width,
      height: image.height,
      originalBytes: input.length,
    );
  }

  /// WebP compression with a hard byte cap (adaptive 4G/3G):
  /// quality steps down, then dimensions, until it fits. Falls
  /// back to JPEG only if WebP encoding itself fails.
  static CompressedImage? compressWebP(
    List<int> input,
    AdaptiveQuality quality,
  ) {
    final decoded = img.decodeImage(Uint8List.fromList(input));
    if (decoded == null) return null;
    var image = img.bakeOrientation(decoded);
    var dimension = quality.maxDimension;
    for (var round = 0; round < 6; round++) {
      final resized = (image.width > dimension || image.height > dimension)
          ? img.copyResize(
              image,
              width: image.width >= image.height ? dimension : null,
              height: image.height > image.width ? dimension : null,
              interpolation: img.Interpolation.average,
            )
          : image;
      for (final q in [quality.webpQuality, 68, 58, 48, 38, 28]) {
        if (q > quality.webpQuality) continue;
        try {
          final bytes = img.encodeWebP(
            resized,
            lossless: false,
            quality: q,
            method: 4,
          );
          if (bytes.length <= quality.maxBytes) {
            return CompressedImage(
              bytes: bytes,
              width: resized.width,
              height: resized.height,
              originalBytes: input.length,
              mimeType: 'image/webp',
            );
          }
        } catch (_) {
          return compress(input, ImageTargets.adaptive(quality));
        }
      }
      dimension = (dimension * 0.75).round();
      image = resized;
    }
    final bytes = img.encodeWebP(image, lossless: false, quality: 24);
    return CompressedImage(
      bytes: bytes,
      width: image.width,
      height: image.height,
      originalBytes: input.length,
      mimeType: 'image/webp',
    );
  }
}
