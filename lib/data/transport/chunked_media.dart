import 'dart:convert';

/// Chunked large-file manifest. A file over [chunkedThreshold]
/// is split into [chunkSize] plaintext chunks; each chunk is
/// AES-256-GCM encrypted on-device BEFORE upload (MediaCrypto),
/// so hosts only ever see ciphertext. The manifest (per-chunk
/// url/key/iv/tag/hash/size) travels ONLY inside the Signal
/// E2EE envelope and in the local transfer row — that is what
/// makes pause/resume and restart-resume possible without
/// re-uploading finished chunks and without plaintext anywhere.
abstract final class ChunkedMedia {
  static const chunkSize = 4 * 1024 * 1024;
  static const chunkedThreshold = 8 * 1024 * 1024;
  static const maxChunks = 512; // 512 x 4MB = 2GB ceiling
  static const maxFileBytes = maxChunks * chunkSize;

  static bool shouldChunk(int size) => size > chunkedThreshold;
  static int chunkCount(int size) =>
      size <= 0 ? 0 : (size + chunkSize - 1) ~/ chunkSize;
  static int chunkLength(int size, int index) {
    final start = index * chunkSize;
    if (start >= size) return 0;
    final end = start + chunkSize;
    return (end > size ? size : end) - start;
  }
}

class MediaChunk {
  const MediaChunk({
    required this.index,
    required this.size,
    this.url,
    this.keyB64,
    this.ivB64,
    this.tagB64,
    this.hashHex,
  });
  final int index;

  /// Plaintext size of this chunk.
  final int size;
  final String? url;
  final String? keyB64;
  final String? ivB64;
  final String? tagB64;
  final String? hashHex;

  bool get uploaded =>
      url != null && keyB64 != null && ivB64 != null && hashHex != null;

  MediaChunk copyWith({
    String? url,
    String? keyB64,
    String? ivB64,
    String? tagB64,
    String? hashHex,
  }) => MediaChunk(
    index: index,
    size: size,
    url: url ?? this.url,
    keyB64: keyB64 ?? this.keyB64,
    ivB64: ivB64 ?? this.ivB64,
    tagB64: tagB64 ?? this.tagB64,
    hashHex: hashHex ?? this.hashHex,
  );

  Map<String, dynamic> toJson() => {
    'i': index,
    'size': size,
    'url': ?url,
    'k': ?keyB64,
    'iv': ?ivB64,
    'tag': ?tagB64,
    'hash': ?hashHex,
  };

  static MediaChunk? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final i = raw['i'];
    final size = raw['size'];
    if (i is! num || size is! num) return null;
    final idx = i.toInt();
    final sz = size.toInt();
    if (idx < 0 || idx >= ChunkedMedia.maxChunks) return null;
    if (sz <= 0 || sz > ChunkedMedia.chunkSize) return null;
    String? clean(Object? v, int max) =>
        v is String && v.isNotEmpty && v.length <= max ? v : null;
    final url = clean(raw['url'], 512);
    if (url != null && !url.startsWith('https://')) return null;
    final hash = clean(raw['hash'], 64);
    if (hash != null && !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
      return null;
    }
    return MediaChunk(
      index: idx,
      size: sz,
      url: url,
      keyB64: clean(raw['k'], 44),
      ivB64: clean(raw['iv'], 16),
      tagB64: clean(raw['tag'], 24),
      hashHex: hash,
    );
  }
}

class ChunkManifest {
  const ChunkManifest({
    required this.fileSize,
    required this.chunks,
    this.chunkSize = ChunkedMedia.chunkSize,
  });
  final int fileSize;
  final int chunkSize;
  final List<MediaChunk> chunks;

  int get uploadedCount => chunks.where((c) => c.uploaded).length;
  bool get complete =>
      chunks.isNotEmpty &&
      chunks.length == ChunkedMedia.chunkCount(fileSize) &&
      uploadedCount == chunks.length;

  /// Fresh manifest for a file about to upload (no urls yet).
  factory ChunkManifest.plan(int fileSize) {
    final n = ChunkedMedia.chunkCount(fileSize);
    return ChunkManifest(
      fileSize: fileSize,
      chunks: [
        for (var i = 0; i < n; i++)
          MediaChunk(index: i, size: ChunkedMedia.chunkLength(fileSize, i)),
      ],
    );
  }

  ChunkManifest withChunk(MediaChunk chunk) => ChunkManifest(
    fileSize: fileSize,
    chunkSize: chunkSize,
    chunks: [for (final c in chunks) c.index == chunk.index ? chunk : c],
  );

  Map<String, dynamic> toJson() => {
    'v': 1,
    'fileSize': fileSize,
    'chunkSize': chunkSize,
    'chunks': [for (final c in chunks) c.toJson()],
  };

  String encode() => jsonEncode(toJson());

  static ChunkManifest? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final fileSize = raw['fileSize'];
    final list = raw['chunks'];
    if (fileSize is! num || list is! List) return null;
    final size = fileSize.toInt();
    if (size <= 0 || size > ChunkedMedia.maxFileBytes) return null;
    if (list.isEmpty || list.length > ChunkedMedia.maxChunks) return null;
    final chunks = <MediaChunk>[];
    for (final entry in list) {
      final chunk = MediaChunk.fromJson(entry);
      if (chunk == null) return null;
      chunks.add(chunk);
    }
    chunks.sort((a, b) => a.index.compareTo(b.index));
    // Indexes must be 0..n-1 exactly and sizes must add up —
    // a hostile manifest must not assemble a different file.
    var sum = 0;
    for (var i = 0; i < chunks.length; i++) {
      if (chunks[i].index != i) return null;
      sum += chunks[i].size;
    }
    if (sum != size) return null;
    return ChunkManifest(fileSize: size, chunks: chunks);
  }

  static ChunkManifest? decode(String? text) {
    if (text == null || text.isEmpty) return null;
    try {
      return fromJson(jsonDecode(text));
    } catch (_) {
      return null;
    }
  }
}
