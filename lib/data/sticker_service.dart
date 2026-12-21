import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show compute;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../core/ids.dart';
import 'database.dart';
import 'hardening.dart';
import 'models.dart';

/// Sticker creation, on-device only (no cloud AI / background
/// removal service): center-crop square, resize to 512, optional
/// white outline, WebP-compress until the data URL fits the web
/// sticker cap (<=120k chars => <=~86 KB bytes), so a native
/// sticker renders as a sticker on the web app too.
abstract final class StickerMaker {
  static const maxBytes = 80000;
  static const size = 512;

  /// [make] on a background isolate (pure-Dart decode/crop/WebP
  /// encode froze the UI). Batch import runs the whole pack in
  /// ONE isolate instead of spawning per sticker.
  static Future<Uint8List?> makeAsync(List<int> input, {bool outline = true}) =>
      compute(_stickerJob, (Uint8List.fromList(input), outline));

  static Future<List<Uint8List?>> makeManyAsync(
    List<List<int>> inputs, {
    bool outline = true,
  }) => compute(_stickerBatchJob, (
    inputs.map(Uint8List.fromList).toList(),
    outline,
  ));

  /// Returns WebP bytes, or null when [input] is not a decodable
  /// image. [outline] adds the WhatsApp-style white border:
  /// alpha dilation for transparent sources, a rounded white
  /// frame for opaque photos.
  static Uint8List? make(List<int> input, {bool outline = true}) {
    // Dimension precheck before decode (decompression bomb) +
    // input byte cap.
    if (input.length > 16 * 1024 * 1024) return null;
    if (!imageDimensionsSafe(input, maxSide: 4096, maxPixels: 16000000)) {
      return null;
    }
    final decoded = img.decodeImage(Uint8List.fromList(input));
    if (decoded == null) return null;
    var image = img.bakeOrientation(decoded);
    // Center-crop square.
    final side = math.min(image.width, image.height);
    image = img.copyCrop(
      image,
      x: (image.width - side) ~/ 2,
      y: (image.height - side) ~/ 2,
      width: side,
      height: side,
    );
    for (final dim in const [512, 448, 384, 320]) {
      var canvas = img.copyResize(
        image,
        width: dim,
        height: dim,
        interpolation: img.Interpolation.average,
      );
      if (outline) canvas = _withOutline(canvas);
      for (final quality in const [82, 72, 62, 52, 42]) {
        final bytes = img.encodeWebP(
          canvas,
          lossless: false,
          quality: quality,
          method: 4,
        );
        if (bytes.length <= maxBytes) return bytes;
      }
    }
    // Last resort: smallest attempt still returned (never reject
    // a photo the user picked); send path inlines it regardless.
    final small = img.copyResize(image, width: 256, height: 256);
    return img.encodeWebP(
      outline ? _withOutline(small) : small,
      lossless: false,
      quality: 36,
      method: 4,
    );
  }

  static bool _hasTransparency(img.Image image) {
    if (!image.hasAlpha) return false;
    for (var y = 0; y < image.height; y += 4) {
      for (var x = 0; x < image.width; x += 4) {
        if (image.getPixel(x, y).a < 250) return true;
      }
    }
    return false;
  }

  static img.Image _withOutline(img.Image src) {
    final dim = src.width;
    final out = img.Image(width: dim, height: dim, numChannels: 4);
    if (_hasTransparency(src)) {
      // Dilate the alpha mask by ~2% of size, paint white there,
      // then composite the original on top.
      final radius = math.max(3, (dim * 0.02).round());
      final mask = List<bool>.filled(dim * dim, false);
      for (var y = 0; y < dim; y++) {
        for (var x = 0; x < dim; x++) {
          if (src.getPixel(x, y).a > 16) mask[y * dim + x] = true;
        }
      }
      for (var y = 0; y < dim; y++) {
        for (var x = 0; x < dim; x++) {
          if (!mask[y * dim + x]) continue;
          for (var dy = -radius; dy <= radius; dy++) {
            for (var dx = -radius; dx <= radius; dx++) {
              if (dx * dx + dy * dy > radius * radius) continue;
              final nx = x + dx, ny = y + dy;
              if (nx < 0 || ny < 0 || nx >= dim || ny >= dim) continue;
              out.setPixelRgba(nx, ny, 255, 255, 255, 255);
            }
          }
        }
      }
      img.compositeImage(out, src);
      // Re-assert pure white where the source was transparent:
      // lossy WebP chroma bleed otherwise tints the halo.
      for (var y = 0; y < dim; y++) {
        for (var x = 0; x < dim; x++) {
          final px = out.getPixel(x, y);
          if (px.a > 200 && src.getPixel(x, y).a <= 16) {
            out.setPixelRgba(x, y, 255, 255, 255, 255);
          }
        }
      }
      return out;
    }
    // Opaque photo: rounded-corner content inside a white frame,
    // transparent outside — reads as a sticker, not a photo tile.
    final border = math.max(8, (dim * 0.035).round());
    final inner = dim - border * 2;
    final content = img.copyResize(src, width: inner, height: inner);
    final radius = dim * 0.09;
    for (var y = 0; y < dim; y++) {
      for (var x = 0; x < dim; x++) {
        if (!_insideRounded(x, y, dim, radius)) continue;
        out.setPixelRgba(x, y, 255, 255, 255, 255);
      }
    }
    for (var y = 0; y < inner; y++) {
      for (var x = 0; x < inner; x++) {
        if (!_insideRounded(x, y, inner, radius * 0.85)) continue;
        final px = content.getPixel(x, y);
        out.setPixelRgba(x + border, y + border, px.r, px.g, px.b, 255);
      }
    }
    return out;
  }

  static bool _insideRounded(int x, int y, int dim, double radius) {
    final cx = x < radius
        ? radius
        : x >= dim - radius
        ? dim - radius - 1
        : x.toDouble();
    final cy = y < radius
        ? radius
        : y >= dim - radius
        ? dim - radius - 1
        : y.toDouble();
    final dx = x - cx, dy = y - cy;
    return dx * dx + dy * dy <= radius * radius;
  }
}

/// Minimal, bounded ZIP reader for sticker-pack import (store +
/// deflate). Entry names are NEVER used as paths (zip-slip safe);
/// caps stop zip bombs. No new dependency.
abstract final class StickerZip {
  static const maxZipBytes = 25 * 1024 * 1024;
  static const maxEntries = 60;
  static const maxEntryBytes = 5 * 1024 * 1024;
  static const maxTotalBytes = 30 * 1024 * 1024;
  static const imageExts = {'.png', '.jpg', '.jpeg', '.webp', '.gif'};

  /// Image entries as (name, bytes). Throws FormatException with
  /// a user-readable reason on anything malformed/oversized.
  static List<(String, Uint8List)> images(Uint8List zip) {
    if (zip.length > maxZipBytes) {
      throw const FormatException('That pack is over 25 MB.');
    }
    final data = ByteData.sublistView(zip);
    // Find End Of Central Directory (scan last 64k + comment).
    var eocd = -1;
    final start = math.max(0, zip.length - 65557);
    for (var i = zip.length - 22; i >= start; i--) {
      if (data.getUint32(i, Endian.little) == 0x06054b50) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) throw const FormatException('That is not a zip file.');
    final count = data.getUint16(eocd + 10, Endian.little);
    var offset = data.getUint32(eocd + 16, Endian.little);
    if (count > 500) {
      throw const FormatException('That pack has too many files.');
    }
    final out = <(String, Uint8List)>[];
    var total = 0;
    for (var n = 0; n < count; n++) {
      if (offset + 46 > zip.length ||
          data.getUint32(offset, Endian.little) != 0x02014b50) {
        throw const FormatException('That zip file is damaged.');
      }
      final method = data.getUint16(offset + 10, Endian.little);
      final compSize = data.getUint32(offset + 20, Endian.little);
      final rawSize = data.getUint32(offset + 24, Endian.little);
      final nameLen = data.getUint16(offset + 28, Endian.little);
      final extraLen = data.getUint16(offset + 30, Endian.little);
      final commentLen = data.getUint16(offset + 32, Endian.little);
      final localOffset = data.getUint32(offset + 42, Endian.little);
      final name = utf8.decode(
        zip.sublist(offset + 46, offset + 46 + nameLen),
        allowMalformed: true,
      );
      offset += 46 + nameLen + extraLen + commentLen;
      final lower = name.toLowerCase();
      if (name.endsWith('/') ||
          lower.contains('__macosx') ||
          !imageExts.any(lower.endsWith)) {
        continue;
      }
      if (out.length >= maxEntries) {
        throw const FormatException('A pack can hold at most 60 stickers.');
      }
      if (rawSize > maxEntryBytes) {
        throw FormatException('One sticker in the pack is over 5 MB: $name');
      }
      total += rawSize;
      if (total > maxTotalBytes) {
        throw const FormatException('That pack expands to over 30 MB.');
      }
      // Local header: skip its own name/extra to reach the data.
      if (localOffset + 30 > zip.length ||
          data.getUint32(localOffset, Endian.little) != 0x04034b50) {
        throw const FormatException('That zip file is damaged.');
      }
      final lName = data.getUint16(localOffset + 26, Endian.little);
      final lExtra = data.getUint16(localOffset + 28, Endian.little);
      final dataStart = localOffset + 30 + lName + lExtra;
      if (dataStart + compSize > zip.length) {
        throw const FormatException('That zip file is damaged.');
      }
      final comp = zip.sublist(dataStart, dataStart + compSize);
      final Uint8List bytes;
      if (method == 0) {
        bytes = Uint8List.fromList(comp);
      } else if (method == 8) {
        try {
          // Streaming inflate with a hard cap: a lying header
          // must not expand unbounded in memory (zip bomb).
          final out = <int>[];
          final sink = ZLibCodec(
            raw: true,
          ).decoder.startChunkedConversion(_CappedSink(out, maxEntryBytes));
          const step = 64 * 1024;
          for (var i = 0; i < comp.length; i += step) {
            sink.add(comp.sublist(i, math.min(i + step, comp.length)));
          }
          sink.close();
          bytes = Uint8List.fromList(out);
        } on FormatException {
          rethrow;
        } catch (_) {
          throw const FormatException('That zip file is damaged.');
        }
      } else {
        throw const FormatException(
          'That zip uses a compression this app cannot read. '
          'Re-zip it with standard compression.',
        );
      }
      if (bytes.length > maxEntryBytes) {
        throw const FormatException('A sticker in the pack is too large.');
      }
      if (!imageDimensionsSafe(bytes, maxSide: 4096, maxPixels: 16000000)) {
        throw const FormatException('A sticker image is too large.');
      }
      out.add((p.basename(name), bytes));
    }
    if (out.isEmpty) {
      throw const FormatException(
        'No sticker images (PNG/JPG/WebP/GIF) found in that zip.',
      );
    }
    return out;
  }
}

/// On-device sticker library: files in app storage + SQLite rows.
class StickerService {
  StickerService(this.db, [Directory? rootOverride])
    : _rootOverride = rootOverride;
  final AppDatabase db;
  final Directory? _rootOverride;
  Directory? _root;

  Future<Directory> _dir() async {
    if (_root != null) return _root!;
    final base = _rootOverride ?? await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(base.path, 'stickers'));
    await dir.create(recursive: true);
    return _root = dir;
  }

  Future<List<Sticker>> all() async {
    final rows = await db.stickers();
    // Prune rows whose file vanished (storage cleared externally).
    final alive = <Sticker>[];
    for (final st in rows) {
      if (await File(st.path).exists()) {
        alive.add(st);
      } else {
        await db.deleteStickerRow(st.id);
      }
    }
    return alive;
  }

  Future<Sticker> _save(
    Uint8List webp, {
    required String pack,
    required String source,
    bool favorite = false,
  }) async {
    final id = Ids.newId('stk');
    final file = File(p.join((await _dir()).path, '$id.webp'));
    await file.writeAsBytes(webp, flush: true);
    final now = DateTime.now().millisecondsSinceEpoch;
    final sticker = Sticker(
      id: id,
      path: file.path,
      pack: pack,
      favorite: favorite,
      createdAt: now,
      lastUsedAt: now,
      source: source,
    );
    await db.saveSticker(sticker);
    return sticker;
  }

  /// Create from photo bytes (crop square + outline + compress).
  Future<Sticker> createFromPhoto(
    List<int> bytes, {
    bool outline = true,
  }) async {
    final webp = await StickerMaker.makeAsync(bytes, outline: outline);
    if (webp == null) {
      throw const FormatException('That photo could not be read as an image.');
    }
    return _save(webp, pack: 'My stickers', source: 'created');
  }

  /// Import loose image files as one pack.
  Future<List<Sticker>> importImages(
    List<(String, List<int>)> images, {
    String pack = 'Imported',
  }) async {
    if (images.length > StickerZip.maxEntries) {
      throw const FormatException('Pick at most 60 sticker images at once.');
    }
    final made = await StickerMaker.makeManyAsync([
      for (final (_, bytes) in images) bytes,
    ]);
    final saved = <Sticker>[];
    for (final webp in made) {
      if (webp == null) continue; // skip unreadable, keep the rest
      saved.add(await _save(webp, pack: pack, source: 'imported'));
    }
    if (saved.isEmpty) {
      throw const FormatException(
        'None of those files could be read as images.',
      );
    }
    return saved;
  }

  /// Import a .zip sticker pack.
  Future<List<Sticker>> importZip(Uint8List zip, {required String pack}) =>
      importImages(StickerZip.images(zip), pack: pack);

  /// Favourite a received sticker message: copy its on-device
  /// image (or inline data) into the library.
  Future<Sticker> favouriteReceived(Message message) async {
    if (message.viewOnce || message.expiresAt != null || message.locked) {
      throw const FormatException(
        'View-once and disappearing media cannot be saved.',
      );
    }
    List<int>? bytes;
    if (message.mediaPath != null) {
      final f = File(message.mediaPath!);
      if (await f.exists()) bytes = await f.readAsBytes();
    }
    if (bytes == null && message.mediaData != null) {
      final comma = message.mediaData!.indexOf(',');
      if (comma > 0) {
        try {
          bytes = base64Decode(message.mediaData!.substring(comma + 1));
        } catch (_) {}
      }
    }
    if (bytes == null) {
      throw const FormatException(
        'Download that sticker first, then add it to favourites.',
      );
    }
    // Already a sticker shape: keep as-is when small, else remake.
    final webp = bytes.length <= StickerMaker.maxBytes
        ? Uint8List.fromList(bytes)
        : await StickerMaker.makeAsync(bytes, outline: false);
    if (webp == null) {
      throw const FormatException('That sticker could not be read.');
    }
    return _save(webp, pack: 'Favourites', source: 'received', favorite: true);
  }

  Future<void> setFavorite(Sticker sticker, bool favorite) =>
      db.setStickerFavorite(sticker.id, favorite);

  Future<void> delete(Sticker sticker) async {
    await db.deleteStickerRow(sticker.id);
    try {
      await File(sticker.path).delete();
    } catch (_) {}
  }
}

class _CappedSink implements Sink<List<int>> {
  _CappedSink(this.out, this.cap);
  final List<int> out;
  final int cap;
  @override
  void add(List<int> chunk) {
    if (out.length + chunk.length > cap) {
      throw const FormatException('A sticker in the pack is too large.');
    }
    out.addAll(chunk);
  }

  @override
  void close() {}
}

// Isolate entry points for compute().
Uint8List? _stickerJob((Uint8List, bool) args) =>
    StickerMaker.make(args.$1, outline: args.$2);

List<Uint8List?> _stickerBatchJob((List<Uint8List>, bool) args) => [
  for (final input in args.$1) StickerMaker.make(input, outline: args.$2),
];
