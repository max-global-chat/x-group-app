# Security decisions (OWASP MASVS-aligned)

Researched against OWASP MASVS v2.1 / MASTG and Android official
guidance before implementing (19 Dec 2026).

- **MASVS-STORAGE**: identity + Signal identity private keys in
  platform keystore (flutter_secure_storage); Signal records in
  app-private SQLite; no secrets in code, logs, or repo; signing
  secrets only via CI env. `allowBackup=false` +
  dataExtractionRules/backup_rules exclude everything from cloud
  backup and device transfer — migration is the encrypted
  account-recovery bundle, never plaintext extraction.
- **MASVS-NETWORK**: network_security_config TLS-only, system CAs
  only, cleartext off. Certificate pinning deliberately NOT used:
  free shared-hosting certificates rotate and a stale pin locks
  out every user; revisit with an owned domain + backup pin.
- **MASVS-CODE**: release R8 minify + shrinkResources; exact
  dependency pins for crypto (`libsignal: 9.0.1`), lockfile
  committed; build-hook native libs SHA256-verified fail-closed.
- **MASVS-PLATFORM**: least-privilege permissions, runtime asks
  at first use, exported components explicit (MainActivity only).
- **Crypto**: Signal Sender Keys (libsignal), never hand-rolled;
  undecryptable = locked placeholder + key request, never
  plaintext fallback; DM/group sends held if crypto not ready.
- Honest limits: metadata visible to relays/server; names
  untrusted; media blob encryption and safety-number UI pending
  (see docs/E2EE-SPIKE.md).
