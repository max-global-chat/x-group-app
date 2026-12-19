import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'gallery_saver.dart';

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
    final cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
    final trimmed = cleaned.trim();
    return trimmed.isEmpty
        ? 'file'
        : trimmed.substring(0, trimmed.length.clamp(0, 120));
  }

  /// Copy a picked file into this chat's on-device folder.
  Future<File> importFile({
    required String chatId,
    required String messageId,
    required String sourcePath,
    required String fileName,
  }) async {
    final dir = Directory(p.join((await root()).path, safeName(chatId)));
    await dir.create(recursive: true);
    final dest = File(
      p.join(dir.path, '${safeName(messageId)}-${safeName(fileName)}'),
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
    final dir = Directory(p.join((await root()).path, safeName(chatId)));
    await dir.create(recursive: true);
    final dest = File(
      p.join(dir.path, '${safeName(messageId)}-${safeName(fileName)}'),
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
    if (saveToGallery) {
      galleryUri = await (gallerySaver ?? GallerySaver()).saveBytes(
        bytes: bytes,
        fileName: fileName,
        mimeType: mimeType,
      );
    }
    return (file: file, galleryUri: galleryUri);
  }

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
    final dir = Directory(p.join((await root()).path, safeName(chatId)));
    if (!await dir.exists()) return 0;
    var freed = 0;
    await for (final entity in dir.list(recursive: true)) {
      if (entity is File) freed += await entity.length();
    }
    await dir.delete(recursive: true);
    return freed;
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
