/// E2EE facade. Sync/UI depend on this interface only; the Signal
/// implementation is [SignalCrypto] (signal_crypto.dart), speaking
/// the PWA protocol byte-for-byte:
///
/// - Signal Sender Keys in every room (groups and DMs alike),
///   ProtocolAddress(nostrPubHex64, 1), random UUID distribution
///   per room, rotated on join and every 24h, bounded archive
///   (30 entries / 30 days) shared for full history.
/// - Key bundle {nostrPub, deviceId, regId, identityKey,
///   signedPreKey{id:1,pub,sig}, preKeys:[], kyberPreKey{id:1,pub,
///   sig}} as a signed kind-1 event, tags g=room c=keybundle,
///   MQTT `<room>/keybundle`.
/// - Key distribution {to, from, type, body, dist, room}:
///   pairwise-session encryption of the raw distribution bytes,
///   MQTT `<room>/keydist` (the signed c=keydist event rides the
///   PWA's Nostr leg; native has no relay leg and the server
///   stores only c=messages, so key exchange is MQTT-only here).
/// - Envelope {v:2, enc:1, id, from, dist, room, skm, ts, push}.
/// - Key request: signed {type:keyreq, from, need, room, ts,
///   dist?}, MQTT `<room>/keyreq`.
///
/// Failure rule everywhere: never plaintext fallback. A send that
/// cannot encrypt stays in the outbox; an inbound envelope that
/// cannot decrypt files as a locked placeholder and asks for keys.
abstract interface class CryptoService {
  /// True once libsignal is initialised and identity/prekeys are
  /// loaded. Sends must be held while false.
  bool get isReady;
  bool get isSignalBacked;

  Future<bool> init();

  /// Publish my signed key bundle to [room] (MQTT keybundle).
  Future<bool> publishBundle(String room);

  /// Ingest a signed key-bundle event (MQTT payload / signed event
  /// JSON). Returns a short status string for tests/diagnostics.
  Future<String> ingestBundle(String room, Map<String, dynamic> event);

  /// Ingest a keydist object addressed (maybe) to me.
  Future<String> ingestKeyDist(
    String room,
    Map<String, dynamic> object, {
    String? authorPubkey,
  });

  /// Ingest a signed keyreq event; answers with bundle + the
  /// requested room distribution when the requester is plausible.
  Future<String> ingestKeyReq(String room, Map<String, dynamic> event);

  /// Ask [senderPub] for keys for [room] (signed keyreq). Debounced
  /// per room+sender+dist.
  Future<bool> requestKeys(String room, String senderPub, {String? dist});

  /// Encrypt one inner message object for [room]: fans my current
  /// distribution out to known members first, then returns the v2
  /// envelope. Null when encryption is unavailable (hold the send).
  Future<Map<String, dynamic>?> encryptObject(
    String room,
    Map<String, dynamic> object,
  );

  /// Decrypt a v2 envelope; returns the inner object or null.
  /// Null = locked placeholder + keyreq (caller's job).
  Future<Map<String, dynamic>?> decryptEnvelope(
    String room,
    Map<String, dynamic> envelope,
  );

  /// Room members (pubkeys) whose bundles we hold for [room].
  Future<List<String>> knownMembers(String room);

  /// Ban/remove: purge the member from the room key roster and
  /// rotate my sender key so they cannot read future messages.
  Future<void> purgeRoomMember(String room, {String? pubkey, String? deviceId});
}
