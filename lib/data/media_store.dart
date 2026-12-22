import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:path/path.dart' as p;
import 'package:image/image.dart' as img;
import 'package:path_provider/path_provider.dart';

import 'gallery_saver.dart';
import 'hardening.dart';

/// On-device media store — the WhatsApp model the user asked for:
/// chats and media live on the USER'S phone storage, not ours.
/// The server/Blossom only carry a delivery copy; once a file is
/// here it stays until the user deletes it. App-private storage
/// needs no permission (scoped storage); the media permissions
/// only govern picking from / saving to the shared gallery.
class MediaStore {
  MediaStore([Directory? rootOverride]) : _rootOverride = rootOverride;
  final Directory? _rootOverride;
  Directory? _root;

  Future<Directory> root() async {
    if (_root != null) return _root!;
    final base = _rootOverride ?? await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(base.path, 'media'));
    await dir.create(recursive: true);
    return _root = dir;
  }

  static String safeName(String name) {
    var cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
    cleaned = cleaned.trim();
    // Dot-names ('.', '..', '...', '.hidden') are path tricks /
    // hidden files, never legitimate media names.
    cleaned = cleaned.replaceFirst(RegExp(r'^\.+'), '');
    cleaned = cleaned.replaceFirst(RegExp(r'[. ]+$'), '');
    if (cleaned.isEmpty) return 'file';
    return cleaned.substring(0, cleaned.length.clamp(0, 120));
  }

  /// Copy a picked file into this chat's on-device folder.
  Future<File> importFile({
    required String chatId,
    required String messageId,
    required String sourcePath,
    required String fileName,
  }) async {
    final dir = Directory(
      p.join((await root()).path, MediaStore.safeName(chatId)),
    );
    await dir.create(recursive: true);
    final dest = File(
      p.join(
        dir.path,
        '${MediaStore.safeName(messageId)}-${MediaStore.safeName(fileName)}',
      ),
    );
    return File(sourcePath).copy(dest.path);
  }

  /// Save received bytes (inline data or downloaded hosted file).
  Future<File> saveBytes({
    required String chatId,
    required String messageId,
    required String fileName,
    required List<int> bytes,
  }) async {
    final dir = Directory(
      p.join((await root()).path, MediaStore.safeName(chatId)),
    );
    await dir.create(recursive: true);
    final dest = File(
      p.join(
        dir.path,
        '${MediaStore.safeName(messageId)}-${MediaStore.safeName(fileName)}',
      ),
    );
    await dest.writeAsBytes(bytes, flush: true);
    return dest;
  }

  Future<File?> saveDataUrl({
    required String chatId,
    required String messageId,
    required String fileName,
    required String dataUrl,
  }) async {
    final comma = dataUrl.indexOf(',');
    if (!dataUrl.startsWith('data:') || comma < 0) return null;
    try {
      final bytes = base64Decode(dataUrl.substring(comma + 1));
      return saveBytes(
        chatId: chatId,
        messageId: messageId,
        fileName: fileName,
        bytes: bytes,
      );
    } catch (_) {
      return null;
    }
  }

  /// Device-first save: private app storage ALWAYS (the chat's
  /// own copy), plus the gallery album when Save-to-Gallery is
  /// ON. OFF = private app storage only. Returns both locations.
  Future<({File file, String? galleryUri})> saveReceived({
    required String chatId,
    required String messageId,
    required String fileName,
    required List<int> bytes,
    String? mimeType,
    bool saveToGallery = true,
    GallerySaver? gallerySaver,
  }) async {
    final file = await saveBytes(
      chatId: chatId,
      messageId: messageId,
      fileName: fileName,
      bytes: bytes,
    );
    String? galleryUri;
    if (saveToGallery && bytes.length <= GallerySaver.maxGalleryBytes) {
      galleryUri = await (gallerySaver ?? GallerySaver()).saveBytes(
        bytes: bytes,
        fileName: fileName,
        mimeType: mimeType,
      );
    }
    return (file: file, galleryUri: galleryUri);
  }

  /// Gallery-mirror a file that is ALREADY in private storage
  /// (chunked download): no private re-save, and no whole-file
  /// read for large files — over [GallerySaver.maxGalleryBytes]
  /// the gallery copy is skipped and the private copy stands.
  Future<String?> saveExistingToGallery({
    required File file,
    required String fileName,
    String? mimeType,
    GallerySaver? gallerySaver,
  }) => (gallerySaver ?? GallerySaver()).saveFile(
    file,
    fileName: fileName,
    mimeType: mimeType,
  );

  /// Bytes per chat folder + total, for the storage dashboard.
  Future<({int totalBytes, Map<String, int> perChat})> usage() async {
    final base = await root();
    var total = 0;
    final perChat = <String, int>{};
    if (await base.exists()) {
      await for (final entity in base.list(recursive: true)) {
        if (entity is File) {
          final size = await entity.length();
          total += size;
          final rel = p.relative(entity.path, from: base.path);
          final chat = rel.split(p.separator).first;
          perChat[chat] = (perChat[chat] ?? 0) + size;
        }
      }
    }
    return (totalBytes: total, perChat: perChat);
  }

  /// Delete one chat's media files (messages stay, marked cleared
  /// by the caller in SQLite).
  Future<int> clearChat(String chatId) async {
    final dir = Directory(
      p.join((await root()).path, MediaStore.safeName(chatId)),
    );
    if (!await dir.exists()) return 0;
    var freed = 0;
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) freed += await entity.length();
    }
    await dir.delete(recursive: true);
    return freed;
  }

  /// Delete one on-device media file (view-once scrub, status
  /// expiry). Missing file is fine.
  Future<void> deleteFile(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}

extension MediaStoreThumbs on MediaStore {
  /// Lazy thumbnail: 320px JPEG beside the original, generated
  /// once. Returns null for non-images/undecodable bytes — the
  /// bubble then falls back to the file icon, never crashes.
  Future<File?> thumbnailFor({
    required String chatId,
    required String messageId,
    required String sourcePath,
  }) async {
    final dir = Directory(
      p.join((await root()).path, MediaStore.safeName(chatId), 'thumbs'),
    );
    await dir.create(recursive: true);
    final dest = File(
      p.join(dir.path, '${MediaStore.safeName(messageId)}.jpg'),
    );
    if (await dest.exists() && await dest.length() > 0) return dest;
    try {
      final source = File(sourcePath);
      // GIFs keep their animation: never flatten to a JPEG thumb.
      if (sourcePath.toLowerCase().endsWith('.gif')) return null;
      if (await source.length() > 32 * 1024 * 1024) return null;
      final bytes = await source.readAsBytes();
      if (bytes.length >= 4 &&
          bytes[0] == 0x47 &&
          bytes[1] == 0x49 &&
          bytes[2] == 0x46) {
        return null;
      }
      if (!imageDimensionsSafe(bytes)) return null;
      // Decode/resize/encode on a background isolate: thumbnails
      // are generated when media lands, often mid-scroll, and the
      // pure-Dart pipeline froze the UI for large photos.
      final thumbBytes = await compute(_thumbnailJob, bytes);
      if (thumbBytes == null) return null;
      await dest.writeAsBytes(thumbBytes, flush: true);
      return dest;
    } catch (_) {
      return null;
    }
  }

  /// Partial-download file for chunked transfers: verified
  /// plaintext chunks append here; renamed to the final media
  /// path only when the whole file is complete.
  Future<File> partFile({
    required String chatId,
    required String messageId,
    required String fileName,
  }) async {
    final dir = Directory(
      p.join((await root()).path, MediaStore.safeName(chatId)),
    );
    await dir.create(recursive: true);
    return File(
      p.join(
        dir.path,
        '${MediaStore.safeName(messageId)}-${MediaStore.safeName(fileName)}.part',
      ),
    );
  }

  Future<File> finalFile({
    required String chatId,
    required String messageId,
    required String fileName,
  }) async {
    final dir = Directory(
      p.join((await root()).path, MediaStore.safeName(chatId)),
    );
    await dir.create(recursive: true);
    return File(
      p.join(
        dir.path,
        '${MediaStore.safeName(messageId)}-${MediaStore.safeName(fileName)}',
      ),
    );
  }
}

/// Isolate entry point for [MediaStoreThumbs.thumbnailFor]:
/// 320px JPEG bytes, or null when undecodable.
Uint8List? _thumbnailJob(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) return null;
  final oriented = img.bakeOrientation(decoded);
  final thumb = oriented.width > 320
      ? img.copyResize(
          oriented,
          width: 320,
          interpolation: img.Interpolation.average,
        )
      : oriented;
  return img.encodeJpg(thumb, quality: 72);
}
