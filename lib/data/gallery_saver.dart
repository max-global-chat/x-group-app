import 'dart:io';

import 'package:flutter/services.dart';

import 'device_first.dart';

/// Save-to-Gallery via Android MediaStore (album "X Group").
///
/// Default ON: received photos/audio/video also land in the
/// phone's gallery (Pictures/X Group, Music/X Group,
/// Movies/X Group) like WhatsApp. OFF: media stays in private
/// app storage only — this class is simply never called.
/// Scoped storage: inserting our own media needs no permission
/// on Android 10+. Returns the MediaStore URI, or null when the
/// platform/channel is unavailable (private copy still saved).
class GallerySaver {
  GallerySaver([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel('dev.xgroup.app/gallery');
  final MethodChannel _channel;

  static const albumName = 'X Group';

  /// The gallery channel takes a whole-file byte copy (Dart RAM
  /// + platform-channel copy + native copy), so it is only for
  /// files up to this size. Larger media (chunked downloads)
  /// stays in private app storage only — never read a whole
  /// large file into RAM just to mirror it into the gallery.
  static const maxGalleryBytes = 25 * 1024 * 1024;

  static String mimeFor(String fileName, String? mimeType) {
    if (mimeType != null && mimeType.contains('/')) return mimeType;
    final ext = fileName.toLowerCase().split('.').last;
    return switch (ext) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'mp4' => 'video/mp4',
      'mov' => 'video/quicktime',
      'webm' => 'video/webm',
      'mp3' => 'audio/mpeg',
      'm4a' => 'audio/mp4',
      'aac' => 'audio/aac',
      'ogg' || 'opus' => 'audio/ogg',
      'wav' => 'audio/wav',
      _ => 'application/octet-stream',
    };
  }

  /// Only photo/audio/video belong in the gallery; documents
  /// stay in private app storage regardless of the toggle.
  static bool galleryEligible(MediaKind kind) => kind != MediaKind.document;

  Future<String?> saveBytes({
    required List<int> bytes,
    required String fileName,
    String? mimeType,
  }) async {
    final kind = mediaKindOf(mimeType: mimeType, fileName: fileName);
    if (!galleryEligible(kind)) return null;
    // Byte-copy ceiling (see maxGalleryBytes): refuse rather
    // than push an unbounded copy across the channel.
    if (bytes.length > maxGalleryBytes) return null;
    try {
      return await _channel.invokeMethod<String>('saveToGallery', {
        'bytes': Uint8List.fromList(bytes),
        'fileName': fileName,
        'mimeType': mimeFor(fileName, mimeType),
        'album': albumName,
        'kind': kind.name,
      });
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// Gallery-copy an already-stored file. Size is checked from
  /// the filesystem BEFORE any read: a file over
  /// [maxGalleryBytes] is skipped without touching its bytes
  /// (chunked downloads can be gigabytes; the private copy is
  /// already complete and stays the chat's copy).
  Future<String?> saveFile(
    File file, {
    String? mimeType,
    String? fileName,
  }) async {
    final name = fileName ?? file.uri.pathSegments.last;
    if (!galleryEligible(mediaKindOf(mimeType: mimeType, fileName: name))) {
      return null;
    }
    final int size;
    try {
      size = await file.length();
    } catch (_) {
      return null;
    }
    if (size > maxGalleryBytes) return null;
    return saveBytes(
      bytes: await file.readAsBytes(),
      fileName: name,
      mimeType: mimeType,
    );
  }
}
