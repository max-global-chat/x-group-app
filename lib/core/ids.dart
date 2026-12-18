import 'dart:math';

/// Client-generated ids (idempotency keys for the durable outbox).
abstract final class Ids {
  static final Random _rng = Random.secure();

  static String newId([String prefix = 'id']) {
    final bytes = List<int>.generate(16, (_) => _rng.nextInt(256));
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '$prefix-$hex';
  }

  /// Group room id in the same shape the web app uses: gc- + 10 base36.
  static String newGroupRoomId() {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return 'gc-${List.generate(10, (_) => chars[_rng.nextInt(chars.length)]).join()}';
  }
}
