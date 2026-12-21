import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:image/image.dart' as img;

import 'device_first.dart';

/// WhatsApp-style image sizing: the user picks ANY photo; the app
/// resizes + compresses it automatically to the target below and
/// tells them the resulting size. Nothing is rejected for being
/// "too large" — quality/dimensions step down until it fits.
abstract final class ImageTargets {
  /// Profile photo (DP): square crop, WebP 512-1024px, data
  /// URL must stay <=30k chars (PWA cap) so bytes <=21k.
  static const profile = ImageTarget(maxDimension: 1024, maxBytes: 21000);
  static const profileGuidance =
      'Any photo works — square-cropped and saved as WebP '
      '(512-1024px, under ~21 KB) automatically.';

  /// Group logo: square crop, WebP 512-1024px, data URL
  /// <=200k chars (PWA cap).
  static const group = ImageTarget(maxDimension: 1024, maxBytes: 145000);
  static const groupGuidance =
      'Any photo works — square-cropped and saved as WebP '
      '(512-1024px, under ~145 KB) automatically.';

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
  String get mime => mimeType;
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
  /// [compress] on a background isolate. The pure-Dart decode /
  /// resize / encode of a camera photo takes hundreds of ms to
  /// seconds on a low-end phone; on the UI isolate that is a
  /// frozen app. UI call sites must use the Async variants; the
  /// sync ones remain for tests and tiny inputs.
  static Future<CompressedImage?> compressAsync(
    List<int> input,
    ImageTarget target,
  ) => compute(_compressJob, (
    Uint8List.fromList(input),
    target.maxDimension,
    target.maxBytes,
  ));

  static Future<CompressedImage?> compressWebPAsync(
    List<int> input,
    AdaptiveQuality quality,
  ) => compute(_compressWebPJob, (
    Uint8List.fromList(input),
    quality.label,
    quality.maxDimension,
    quality.maxBytes,
    quality.webpQuality,
  ));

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

/// Square crop rectangle as fractions of the source image
/// (0..1), chosen in the crop UI; null = centre square.
class SquareCrop {
  const SquareCrop({this.left = 0.5, this.top = 0.5, this.zoom = 1});
  final double left; // centre x fraction
  final double top; // centre y fraction
  final double zoom; // 1 = largest square, >1 tighter
}

/// Avatar change rate limit: 5 per hour per scope (profile /
/// each group). Stops logo-flapping meta/preview spam; the
/// change itself stays silent (meta only, never a push).
abstract final class AvatarRateLimit {
  static const maxPerHour = 5;
  static const windowMs = 3600000;

  static List<int> prune(List<int> stamps, int nowMs) =>
      stamps.where((t) => nowMs - t < windowMs && t <= nowMs).toList()..sort();

  static bool canChange(List<int> stamps, int nowMs) =>
      prune(stamps, nowMs).length < maxPerHour;

  /// Minutes until the next change is allowed (0 = allowed).
  static int retryAfterMinutes(List<int> stamps, int nowMs) {
    final recent = prune(stamps, nowMs);
    if (recent.length < maxPerHour) return 0;
    final freesAt = recent[recent.length - maxPerHour] + windowMs;
    return ((freesAt - nowMs) / 60000).ceil().clamp(1, 60);
  }
}

extension AvatarCompressor on ImageCompressor {
  /// [squareAvatar] on a background isolate (see
  /// [ImageCompressor.compressAsync]).
  static Future<CompressedImage?> squareAvatarAsync(
    List<int> input, {
    required int maxBytes,
    SquareCrop crop = const SquareCrop(),
  }) => compute(_squareAvatarJob, (
    Uint8List.fromList(input),
    maxBytes,
    crop.left,
    crop.top,
    crop.zoom,
  ));

  /// DP/group logo pipeline: bake orientation, square crop,
  /// resize into 512..1024, WebP lossy stepping quality (then
  /// dimension toward 512) until [maxBytes] fits. Never rejects
  /// a decodable photo; returns null only when undecodable.
  static CompressedImage? squareAvatar(
    List<int> input, {
    required int maxBytes,
    SquareCrop crop = const SquareCrop(),
  }) {
    final decoded = img.decodeImage(Uint8List.fromList(input));
    if (decoded == null) return null;
    final image = img.bakeOrientation(decoded);
    final shortSide = image.width < image.height ? image.width : image.height;
    final side = (shortSide / crop.zoom.clamp(1, 4)).round().clamp(
      1,
      shortSide,
    );
    final cx = (image.width * crop.left.clamp(0, 1)).round();
    final cy = (image.height * crop.top.clamp(0, 1)).round();
    final x = (cx - side ~/ 2).clamp(0, image.width - side);
    final y = (cy - side ~/ 2).clamp(0, image.height - side);
    final cropped = img.copyCrop(image, x: x, y: y, width: side, height: side);
    var dimension = side.clamp(512, 1024);
    while (true) {
      final resized = dimension == side
          ? cropped
          : img.copyResize(
              cropped,
              width: dimension,
              height: dimension,
              interpolation: img.Interpolation.average,
            );
      for (final quality in const [82, 72, 62, 52, 42, 32, 24]) {
        final bytes = img.encodeWebP(
          resized,
          lossless: false,
          quality: quality,
        );
        if (bytes.length <= maxBytes) {
          return CompressedImage(
            bytes: bytes,
            width: dimension,
            height: dimension,
            originalBytes: input.length,
            mimeType: 'image/webp',
          );
        }
      }
      if (dimension <= 512) {
        final bytes = img.encodeWebP(resized, lossless: false, quality: 18);
        return CompressedImage(
          bytes: bytes,
          width: dimension,
          height: dimension,
          originalBytes: input.length,
          mimeType: 'image/webp',
        );
      }
      dimension = (dimension * 0.8).round().clamp(512, 1024);
    }
  }
}

// Isolate entry points for compute(): top-level, primitive args.
CompressedImage? _compressJob((Uint8List, int, int) args) =>
    ImageCompressor.compress(
      args.$1,
      ImageTarget(maxDimension: args.$2, maxBytes: args.$3),
    );

CompressedImage? _compressWebPJob((Uint8List, String, int, int, int) args) =>
    ImageCompressor.compressWebP(
      args.$1,
      AdaptiveQuality(
        label: args.$2,
        maxDimension: args.$3,
        maxBytes: args.$4,
        webpQuality: args.$5,
      ),
    );

CompressedImage? _squareAvatarJob(
  (Uint8List, int, double, double, double) args,
) => AvatarCompressor.squareAvatar(
  args.$1,
  maxBytes: args.$2,
  crop: SquareCrop(left: args.$3, top: args.$4, zoom: args.$5),
);
