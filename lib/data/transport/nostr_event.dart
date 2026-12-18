import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import 'secp256k1.dart';

/// A signed Nostr kind-1 event — the one envelope every X Group
/// transport carries (MQTT payload is the inner object; Nostr relays
/// and the server store carry this signed wrapper). Byte-compatible
/// with the PWA's buildNostrMessageEvent: tags [['g',room],
/// ['c',chan], ['push','1'|'0']?, ['expiration',secs]?], content =
/// JSON of the message object / v2 envelope.
class NostrEvent {
  const NostrEvent({
    required this.id,
    required this.pubkey,
    required this.createdAt,
    required this.kind,
    required this.tags,
    required this.content,
    required this.sig,
  });

  final String id;
  final String pubkey;
  final int createdAt; // seconds
  final int kind;
  final List<List<String>> tags;
  final String content;
  final String sig;

  Map<String, dynamic> toJson() => {
    'id': id,
    'pubkey': pubkey,
    'created_at': createdAt,
    'kind': kind,
    'tags': tags,
    'content': content,
    'sig': sig,
  };

  static NostrEvent? tryParse(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final pubkey = raw['pubkey'];
    final createdAt = raw['created_at'];
    final kind = raw['kind'];
    final tagsRaw = raw['tags'];
    final content = raw['content'];
    final sig = raw['sig'];
    if (id is! String ||
        pubkey is! String ||
        createdAt is! int ||
        kind is! int ||
        tagsRaw is! List ||
        content is! String ||
        sig is! String) {
      return null;
    }
    final tags = <List<String>>[];
    for (final t in tagsRaw) {
      if (t is! List) return null;
      tags.add(t.map((e) => e.toString()).toList());
    }
    return NostrEvent(
      id: id,
      pubkey: pubkey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content,
      sig: sig,
    );
  }

  String? tag(String name) {
    for (final t in tags) {
      if (t.length >= 2 && t[0] == name) return t[1];
    }
    return null;
  }

  /// NIP-01 id: sha256 of [0, pubkey, created_at, kind, tags, content].
  static Future<String> computeId({
    required String pubkey,
    required int createdAt,
    required int kind,
    required List<List<String>> tags,
    required String content,
  }) async {
    final serialized = jsonEncode([0, pubkey, createdAt, kind, tags, content]);
    final hash = await Sha256().hash(utf8.encode(serialized));
    return Secp256k1.hex(hash.bytes);
  }

  static Future<NostrEvent> sign({
    required List<int> secret,
    required int kind,
    required List<List<String>> tags,
    required String content,
    int? createdAtSeconds,
  }) async {
    final pubkey = Secp256k1.publicKeyHex(secret);
    final createdAt =
        createdAtSeconds ?? DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final id = await computeId(
      pubkey: pubkey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content,
    );
    final sig = await Secp256k1.sign(secret, Secp256k1.unhex(id));
    return NostrEvent(
      id: id,
      pubkey: pubkey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content,
      sig: Secp256k1.hex(sig),
    );
  }

  /// Recompute id + verify BIP340 signature. False on any mismatch.
  Future<bool> verify() async {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(pubkey)) return false;
    if (!RegExp(r'^[0-9a-f]{128}$').hasMatch(sig)) return false;
    final expected = await computeId(
      pubkey: pubkey,
      createdAt: createdAt,
      kind: kind,
      tags: tags,
      content: content,
    );
    if (expected != id) return false;
    return Secp256k1.verify(
      Secp256k1.unhex(pubkey),
      Secp256k1.unhex(id),
      Secp256k1.unhex(sig),
    );
  }
}

/// Room id helpers shared with the PWA.
abstract final class Rooms {
  static bool isGroup(String id) => RegExp(r'^gc-[a-z0-9]{10}$').hasMatch(id);

  static bool isDm(String id) =>
      RegExp(r'^dm-[0-9a-f]{24}-[0-9a-f]{24}$').hasMatch(id);

  static bool isValid(String id) => isGroup(id) || isDm(id);

  /// Deterministic DM room from both pubkeys (PWA dmRoomId):
  /// sorted, first 24 hex chars of each.
  static String? dmRoomId(String a, String b) {
    final hex64 = RegExp(r'^[0-9a-f]{64}$');
    if (!hex64.hasMatch(a) || !hex64.hasMatch(b) || a == b) return null;
    final sorted = [a, b]..sort();
    return 'dm-${sorted[0].substring(0, 24)}-${sorted[1].substring(0, 24)}';
  }

  static bool dmParty(String room, String pubkey) {
    if (!isDm(room) || pubkey.length < 24) return false;
    final trunc = pubkey.substring(0, 24);
    final parts = room.split('-');
    return parts.length == 3 && (parts[1] == trunc || parts[2] == trunc);
  }
}
