# Transport & sync (native slice 2)

## Wire format (byte-compatible with the PWA)

- Identity: secp256k1 keypair, x-only pubkey hex, secret in platform
  keystore. DM room = `dm-<sorted pubkey trunc24>-<trunc24>`.
- Plain message object (v1): `{v:1,id,type:'text',text,fromId,name,
  code,country,ts,_room}` — MQTT payload on `<room>/messages`, and
  content of a signed Nostr kind-1 event (tags `g`=room, `c`=
  messages, `push`=1/0) for server/Nostr legs. BIP340 signing is
  pure Dart (`lib/data/transport/secp256k1.dart`), tested against
  official BIP340 vectors; server `schnorr.php` verifies it.
  Live proof 19 Dec 2026: native-signed event published to a
  throwaway room on the production API → 201, pull returned it.
- Encrypted envelope (v2): `{v:2,enc:1,id,from,dist,room,skm,ts,
  push}` Signal SenderKeyMessage. Not decryptable in this build.

## Legs

1. **Server publish/pull** (durable): POST /api/messages with the
   signed event + pushPreview; GET /api/messages?room&since=cursor
   per room (cursor in settings, advances after ingest). Poll
   every 15 s foreground + on open/send/bootstrap.
2. **MQTT wss QoS 1** (instant): mqtt_client to the PWA brokers
   (EMQX, iotbhai), subscribe `<room>/messages` for every known
   room, PUBACK via `published` stream.
First confirmation wins the outbox row; both legs keep running so
the durable copy lands. Inbound dedupes by message id in SQLite;
own signed echo confirms, never unreads/notifies; unread +
local notification (preview toggle, muted, open-chat aware) on
genuinely new inbound. Failed flush: exponential backoff in outbox.

## E2EE — honest status + spike plan

PWA: Signal Sender Keys (libsignal WASM), DMs always encrypted,
groups from birth. Native today:
- inbound v2 → locked placeholder (unread + generic notification),
- DM sends **held** in outbox, never plaintext,
- group sends v1 plaintext; PWA marks them plain-in-encrypted-room
  and the native UI banner says not encrypted.

Only Dart binding speaking modern libsignal wire format:
unofficial `libsignal` FFI package (Rust core, prebuilt Android
arm64, Sender Keys supported) — **AGPL-3.0**: distributing the app
requires publishing complete app source under AGPL. Alternatives
(`libsignal_protocol_dart` GPL + old wire format,
`dart_signal_protocol` Apache but libsignal-incompatible/unaudited)
do not interop. Decision needed from owner/client before
integrating. Spike after decision: pin exact version, implement
durable stores, prove JS↔Dart SenderKey distribution + message
golden vectors both ways, keybundle/keydist/keyreq channels,
rotation on join/leave, then un-hold DM sends.

## Gaps

- No Nostr relay leg yet (server+MQTT cover delivery; relays are
  redundancy/history for PWA-only rooms).
- Presence/typing/profile/meta/key channels not synced; group
  title for a room discovered via inbound is generic until meta sync.
- Media/polls/reactions inbound file as labelled placeholders.
- FCM closed-app push still pending Firebase project; foreground
  poll + MQTT only.
- MQTT inbound is unsigned (public broker): v1 sender name is
  claimed, v2 placeholder shows no content. Signed server copy is
  authoritative and dedupes the same id.
