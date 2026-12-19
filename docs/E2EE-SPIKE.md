# E2EE spike — unofficial libsignal FFI (evaluation only, NOT integrated)

Status 19 Dec 2026: **integrated** (`libsignal: 9.0.1` exact pin,
durable SQLite stores, keybundle/keydist/keyreq over MQTT,
group+DM v2 sends, DM un-held; golden-vector interop with the
PWA proven both directions — see docs/TRANSPORT.md). The
licensing section below remains the owner/client decision record
for distribution; release hygiene (AGPL LICENSE + source offer)
is still owed before store release. The rest of this doc is the
original evaluation.

## Candidate

- `libsignal` on pub.dev (unofficial, djx-y-z/libsignal_dart):
  Dart bindings over Signal's Rust libsignal via Flutter Rust
  Bridge. Latest seen at evaluation: **9.0.1**, bundling
  **libsignal v0.109.3**. Requires Dart ≥3.10 / Flutter ≥3.38 —
  matches this repo (Flutter 3.38.5, sdk ^3.10.4).
- Platforms: Android SDK 24+ (arm64/armv7/x64), iOS 13+, desktop,
  WASM web. Native libs are **downloaded at build time** by Dart
  build hooks from GitHub Releases, SHA256-verified, fail-closed;
  or built from source with Rust (`make build`).
- API surface needed by us is present: `GroupCipher`
  (createDistributionMessage / processDistributionMessage /
  encrypt / decrypt), `SenderKeyMessage`,
  `SenderKeyDistributionMessage`, `SessionCipher` (Double Ratchet
  / X3DH for pairwise key distribution), pre-keys (incl. Kyber),
  fingerprints/safety numbers, 6 store interfaces with in-memory
  implementations. zkgroup is **not** wrapped (we don't use it).

## The gate: licensing (owner/client decision, not engineering)

- Binding and bundled libsignal are **AGPL-3.0**. Distributing the
  app then requires offering complete corresponding source under
  AGPL. The binding adds an app-store exception for *its own* code;
  it explicitly does **not** extend to Signal's libsignal in the
  prebuilt binaries (upstream permission tracked in
  signalapp/libsignal#684).
- X Group client code is already public on GitHub, which makes
  AGPL compliance practical — but it is still a deliberate,
  client-visible decision. **Do not add the dependency before
  that decision is recorded.**

## Interop unknowns (must be proven, not assumed)

1. **Version skew**: PWA uses self-built signal_wasm (libsignal
   ~v0.101-era, per project records); binding bundles v0.109.3.
   SenderKey wire format is protobuf and expected stable, but
   newer libsignal tightens validation (e.g. reflected pre-key
   refusal, Kyber coefficient checks) — old PWA payloads must be
   tested against the new core, both directions.
2. **Distribution-id / address mapping**: PWA derives SenderKey
   distribution from room + identity; native must reproduce the
   exact `dist` value and `ProtocolAddress` naming the PWA uses,
   or distributions won't match. Extract from PWA source, don't
   invent.
3. **Channels**: keybundle / keydist / keyreq event shapes,
   pairwise session establishment, archive-key sharing for new
   members, rotation on join/leave + 24h epoch — all PWA-defined;
   native must speak them byte-compatibly.
4. **Identity binding**: Signal identity keypair is separate from
   the secp256k1 Nostr identity; PWA binds them via signed
   key-bundle events. Native must generate/store its Signal
   identity in platform keystore and publish the same bundle.

## Exact integration steps (after AGPL decision)

1. Pin exact version (`libsignal: 9.0.1`, no caret) + commit
   pubspec.lock; record bundled libsignal version in docs.
   Verify build-hook download works in CI (network + SHA check)
   and APK size delta per ABI (split-per-abi already in CI).
2. Implement durable stores (SQLite tables + keystore for identity
   private key): IdentityKeyStore, SessionStore, PreKeyStore,
   SignedPreKeyStore, KyberPreKeyStore, SenderKeyStore. In-memory
   stores are test-only — never ship them.
3. Golden-vector interop harness: capture real PWA
   SenderKeyDistributionMessage + SenderKeyMessage fixtures
   (throwaway room/identities), decrypt in Dart; encrypt in Dart,
   decrypt in PWA harness. Both directions green = spike passed.
   Include old-iteration / archived-key and malformed-input cases.
4. Wire keybundle publish/fetch + pairwise sessions; keydist
   send/receive + keyreq answering from archive (bounded
   30 entries/30 days, matching PWA).
5. Replace `PendingSignalCrypto` behind existing `CryptoService`
   facade; un-hold DM sends only after step 3+4 pass live
   native↔PWA on throwaway identities; remove plaintext group
   banner only when group sends are v2.
6. Rotation: join/leave, 24h epoch, on boot — mirror PWA rules.
   Safety number UI in DM info from fingerprint API.
7. Failure behaviour: undecryptable = locked placeholder +
   keyreq retry, never plaintext fallback, never drop.
8. Release hygiene: AGPL LICENSE + source offer in repo/app
   About, third-party notices, corresponding-source link for the
   exact shipped build.

## Risks

- **Supply chain**: prebuilt Rust binaries downloaded at build
  time from a third-party GitHub repo. Mitigations: SHA256
  fail-closed hook, pin version, consider building from source in
  CI (Rust toolchain, longer builds) for releases.
- **Single-maintainer unofficial binding**: API churn across major
  versions (already at v9), bus factor, no Signal endorsement.
  Mitigation: keep everything behind `CryptoService` facade;
  budget upgrade+interop retest per bump.
- **AGPL + app stores**: exception gap for upstream libsignal
  (above); free stores/direct APK are fine with source offer,
  Play/App Store need the recorded decision first.
- **Crypto correctness is ours**: stores, rotation, distribution
  and identity binding are app code — the library being Signal's
  does not make our protocol usage correct. Interop harness +
  negative tests are mandatory, not optional.
- **Metadata unchanged**: E2EE hides content, not who/when/how
  much; names remain untrusted. Don't oversell in UI copy.

## Alternatives rejected

- `libsignal_protocol_dart`: GPL, old wire format, no interop.
- `dart_signal_protocol`: permissive license but
  libsignal-incompatible and unaudited.
- Hand-rolled Sender Keys: never — unaudited crypto.

## Decision needed

Owner/client: accept AGPL-3.0 for the native app (source public,
already the case) → proceed steps 1–3 as spike branch, report
interop result before any user-facing change.
