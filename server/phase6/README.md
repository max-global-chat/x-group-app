# Phase 6 — staged server module

Not deployed by this branch. Design, route/permission/edge
map, dead-button audit and deploy order: `docs/PHASE6.md`.

- `phase6.php` — `/phase6/*` module for the existing
  Hostinger PHP/MySQL API: channels (strict 5,000 cap,
  transactional; owner/admin post opaque E2EE envelopes),
  business profile + display-only catalog (**no payments** —
  payment-shaped fields rejected), public profile, privacy
  audiences with allow/deny exceptions, session rename
  (list/revoke stay in auth_phase2), and WebAuthn passkeys
  (real challenge/attestation-none/ES256+RS256 verification;
  `503` until RP config exists — never fake success).
- `schema-phase6.sql` — migrations (also created
  opportunistically by `xg_p6_ensure_schema()`).
- `config.php.example` — passkey keys for the **private**
  server `config.php`. Placeholders only.
- `tests/run.php` — pure-function tests, no DB/network:
  `php server/phase6/tests/run.php`
