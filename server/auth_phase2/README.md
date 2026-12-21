# Auth phase 2 — staged server module

Not deployed by this branch. See `docs/AUTH.md` for design and
the E2EE recovery matrix, `docs/GOOGLE-LOGIN.md` for the
exact Google owner setup, and AUTH.md for deploy order.

- `auth.php` — `/auth/v2/*` + `/support/bug-report` module for
  the existing Hostinger PHP/MySQL API (prepared SQL, Argon2id/
  bcrypt, rotating refresh sessions, lockout, OTP/link email
  via Hostinger SMTP queue, Google JWKS verification, CSRF
  double-submit for web cookie calls, 7-day deletion grace).
- `schema-auth-phase2.sql` — migrations (also created
  opportunistically by `xg_auth2_ensure_schema()`).
- `config.php.example` — keys to add to the **private** server
  `config.php`. Placeholders only; never commit real values.
- `tests/run.php` — pure-function tests, no DB/network:
  `php server/auth_phase2/tests/run.php`
