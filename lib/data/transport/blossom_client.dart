import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;

import '../hardening.dart';
import 'nostr_event.dart';

/// Blossom (BUD-01) upload: file bytes go straight from the
/// sender's phone to a free Blossom host; our server stores no
/// media. Receivers download onto their own storage. The URL is
/// the file's SHA-256, verified before it is trusted/shared.
class BlossomClient {
  BlossomClient({http.Client? client}) : _client = client ?? http.Client();
  final http.Client _client;

  /// Default download ceiling when a caller passes no cap: the
  /// whole body is buffered in RAM, so an uncapped default is
  /// an OOM waiting for a hostile URL. 25 MB plaintext + the
  /// 16-byte AES-GCM tag; large files must ride chunked
  /// downloads (per-chunk caps), never one giant blob.
  static const defaultMaxDownloadBytes = 25 * 1024 * 1024 + 16;
  static const servers = [
    'https://blossom.primal.net',
    'https://blossom.band',
    'https://nostr.download',
  ];

  Future<String?> upload({
    required File file,
    required List<int> secret,
    required String contentType,
  }) async => uploadBytes(
    bytes: await file.readAsBytes(),
    secret: secret,
    contentType: contentType,
  );

  /// Upload raw bytes (already AES-GCM ciphertext for hosted
  /// media). Content-Type is generic for ciphertext so hosts and
  /// observers learn nothing about the real file type.
  Future<String?> uploadBytes({
    required List<int> bytes,
    required List<int> secret,
    required String contentType,
  }) async {
    final hash = await Sha256().hash(bytes);
    final hex = hash.bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final auth = await NostrEvent.sign(
      secret: secret,
      kind: 24242,
      tags: [
        ['t', 'upload'],
        ['x', hex],
        ['expiration', '${now + 300}'],
      ],
      content: 'Upload $hex',
    );
    final header =
        'Nostr ${base64Encode(utf8.encode(jsonEncode(auth.toJson())))}';
    for (final server in servers) {
      try {
        final res = await _client
            .put(
              Uri.parse('$server/upload'),
              headers: {'Authorization': header, 'Content-Type': contentType},
              body: bytes,
            )
            .timeout(const Duration(seconds: 120));
        if (res.statusCode < 200 || res.statusCode >= 300) continue;
        final decoded = jsonDecode(res.body);
        final url = decoded is Map ? decoded['url'] as String? : null;
        if (url != null && url.contains(hex) && mediaUrlAllowed(url)) {
          return url;
        }
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  /// Download with URL guard (https, no IP-literal/private host),
  /// STREAMED size cap (abort mid-body, never buffer an unbounded
  /// response), redirect re-validation per hop, and optional
  /// sha256 verification.
  Future<List<int>?> download(
    String url, {
    String? expectedSha256Hex,
    int maxBytes = defaultMaxDownloadBytes,
  }) async {
    var current = url;
    for (var hop = 0; hop <= 3; hop++) {
      if (!mediaUrlAllowed(current)) return null;
      try {
        final request = http.Request('GET', Uri.parse(current))
          ..followRedirects = false;
        final res = await _client
            .send(request)
            .timeout(const Duration(seconds: 120));
        if (res.statusCode >= 300 && res.statusCode < 400) {
          final location = res.headers['location'];
          await res.stream.drain<void>().catchError((_) {});
          if (location == null || hop == 3) return null;
          current = Uri.parse(current).resolve(location).toString();
          continue; // revalidated at loop top
        }
        if (res.statusCode != 200) {
          await res.stream.drain<void>().catchError((_) {});
          return null;
        }
        final declared = res.contentLength;
        if (declared != null && declared > maxBytes) {
          await res.stream.drain<void>().catchError((_) {});
          return null;
        }
        final bytes = <int>[];
        await for (final chunk in res.stream) {
          bytes.addAll(chunk);
          if (bytes.length > maxBytes) return null; // streamed cap
        }
        if (expectedSha256Hex != null) {
          final hash = await Sha256().hash(bytes);
          final hex = hash.bytes
              .map((b) => b.toRadixString(16).padLeft(2, '0'))
              .join();
          if (!checksumMatches(expectedSha256Hex, hex)) return null;
        }
        return bytes;
      } catch (_) {
        return null;
      }
    }
    return null;
  }
}
