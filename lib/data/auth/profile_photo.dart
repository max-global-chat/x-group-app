import 'dart:convert';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Profile photo (DP) processing, phase 5: centre square-crop,
/// resize to 512–1024 px, encode WebP stepping quality down to a
/// sane upload size. Pure + unit-tested; callers show initials
/// optimistically while this runs / uploads.

class ProcessedPhoto {
  const ProcessedPhoto({
    required this.bytes,
    required this.width,
    required this.height,
  });
  final Uint8List bytes;
  final int width;
  final int height;
  String get dataUrl => 'data:image/webp;base64,${base64Encode(bytes)}';
  bool get isWebP =>
      bytes.length > 12 &&
      String.fromCharCodes(bytes.sublist(0, 4)) == 'RIFF' &&
      String.fromCharCodes(bytes.sublist(8, 12)) == 'WEBP';
}

abstract final class ProfilePhotoProcessor {
  static const minSize = 512;
  static const maxSize = 1024;
  static const maxBytes = 180 * 1024;

  /// Returns null for undecodable input. [size] is clamped to
  /// 512–1024; smaller sources are upscaled only to 512 max so a
  /// tiny avatar is never blown up to 1024.
  static ProcessedPhoto? process(List<int> input, {int size = 512}) {
    final decoded = img.decodeImage(Uint8List.fromList(input));
    if (decoded == null) return null;
    final image = img.bakeOrientation(decoded);
    final side = image.width < image.height ? image.width : image.height;
    final cropped = img.copyCrop(
      image,
      x: (image.width - side) ~/ 2,
      y: (image.height - side) ~/ 2,
      width: side,
      height: side,
    );
    var target = size.clamp(minSize, maxSize);
    if (side < target) target = side < minSize ? side : minSize;
    // Never emit below 512 unless the source itself is smaller.
    final resized = img.copyResize(
      cropped,
      width: target,
      height: target,
      interpolation: img.Interpolation.average,
    );
    for (final quality in const [82, 72, 62, 52, 42]) {
      final bytes = img.encodeWebP(resized, quality: quality);
      if (bytes.length <= maxBytes || quality == 42) {
        return ProcessedPhoto(
          bytes: bytes,
          width: resized.width,
          height: resized.height,
        );
      }
    }
    return null;
  }
}

/// Initials shown optimistically / when no photo is set.
String initialsFor({String? displayName, String? username}) {
  final name = (displayName ?? '').trim();
  if (name.isNotEmpty && name != 'You') {
    final parts = name.split(RegExp(r'\s+'));
    return parts.take(2).map((p) => p.substring(0, 1).toUpperCase()).join();
  }
  final u = (username ?? '').trim().replaceFirst('@', '');
  if (u.isNotEmpty) return u.substring(0, 1).toUpperCase();
  return 'X';
}

/// DP change rate limit: 5 per rolling hour (client mirror of
/// the server limit; timestamps persist via settings).
class PhotoChangeRateLimiter {
  PhotoChangeRateLimiter([List<DateTime>? history]) : _history = [...?history];
  final List<DateTime> _history;
  static const maxPerHour = 5;

  List<DateTime> get history => List.unmodifiable(_history);

  bool canChange([DateTime? now]) {
    final t = now ?? DateTime.now();
    _history.removeWhere((h) => t.difference(h).inMinutes >= 60);
    return _history.length < maxPerHour;
  }

  int remaining([DateTime? now]) {
    canChange(now);
    return maxPerHour - _history.length;
  }

  Duration? retryIn([DateTime? now]) {
    final t = now ?? DateTime.now();
    if (canChange(t)) return null;
    final oldest = _history.first;
    return const Duration(hours: 1) - t.difference(oldest);
  }

  void record([DateTime? now]) => _history.add(now ?? DateTime.now());

  String encode() => _history.map((h) => h.millisecondsSinceEpoch).join(',');

  static PhotoChangeRateLimiter decode(String? raw) {
    if (raw == null || raw.isEmpty) return PhotoChangeRateLimiter();
    return PhotoChangeRateLimiter([
      for (final part in raw.split(','))
        if (int.tryParse(part) != null)
          DateTime.fromMillisecondsSinceEpoch(int.parse(part)),
    ]);
  }
}

/// Username-change policy (phase 5): old handle stays as an
/// alias redirecting for 30 days; next change after a 14-day
/// cooldown. Server enforces; client mirrors for warnings.
abstract final class UsernameChangePolicy {
  static const aliasDays = 30;
  static const cooldownDays = 14;

  static bool canChange(DateTime? lastChangedAt, [DateTime? now]) {
    if (lastChangedAt == null) return true;
    return (now ?? DateTime.now()).difference(lastChangedAt).inDays >=
        cooldownDays;
  }

  static DateTime? nextChangeAt(DateTime? lastChangedAt) =>
      lastChangedAt?.add(const Duration(days: cooldownDays));

  static DateTime aliasExpiresAt([DateTime? now]) =>
      (now ?? DateTime.now()).add(const Duration(days: aliasDays));

  static String warning(String oldName, String newName) =>
      'Change @$oldName to @$newName?\n\n'
      '• Your old handle @$oldName keeps working as an alias '
      'for $aliasDays days (links and searches redirect).\n'
      '• After $aliasDays days anyone can claim @$oldName.\n'
      '• You cannot change again for $cooldownDays days.\n'
      '• Your chats, groups and encryption identity do not change.';
}

/// Device/server clock skew: token expiry and lockout countdowns
/// use server time; a skewed phone clock gets a friendly warning
/// instead of mysterious "session expired" loops.
class ClockSkew {
  const ClockSkew(this.offset);
  final Duration offset;
  static const warnThreshold = Duration(minutes: 5);

  factory ClockSkew.fromServerTime(int serverEpochSec, [DateTime? now]) {
    final local = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
    return ClockSkew(Duration(seconds: serverEpochSec - local));
  }

  bool get needsWarning => offset.abs() > warnThreshold;
  DateTime serverNow([DateTime? now]) => (now ?? DateTime.now()).add(offset);
  String get warning =>
      'Your phone clock looks off by '
      '${offset.abs().inMinutes} minutes. Sign-in codes and '
      'sessions use server time — set date & time to automatic '
      'if sign-in keeps failing.';
}
