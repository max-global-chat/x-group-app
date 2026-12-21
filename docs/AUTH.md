# X Group auth — phase 2 design

Status: **implemented on branch `feat/auth-phase2`, server staged
(not deployed)**. Native falls back to the legacy username login
while the server module is undeployed, so nothing breaks before
deploy. No secrets are in this repo; every credential lives in
the server's private `config.php` or build-time `--dart-define`s.

## Principles

- **No phone number, ever.** Google first, or username/email +
  password. An account stays optional for chatting; it exists to
  restore identity on a new phone.
- **Auth ≠ identity.** Signing in/out, resetting a password, or
  deactivating never replaces, deletes, or re-keys the on-device
  E2EE identity. The encrypted backup is applied only when it
  decrypts on the device (password, recovery code, or opt-in
  Google wrap). If it cannot be opened, the current identity is
  untouched and auto-backup is blocked so the stored backup is
  never overwritten.
- **Server stores ciphertext + hashes only**: Argon2id password
  hashes (bcrypt-12 fallback), SHA-256 token hashes, HMAC OTP
  hashes, opaque identity bundle.

## The E2EE recovery matrix (critical)

The bundle key is wrapped client-side (envelope v4) under up to
three independent secrets. Each wrap is AES-256-GCM with a
PBKDF2-HMAC-SHA256-600k KEK and wrap-specific AAD
(`x-group-recovery-wrap:v4:<name>`):

| Path | Opens backup? | Why |
|---|---|---|
| Password (remembered) | ✅ | `password` wrap |
| Recovery code (shown once) | ✅ | `recovery` wrap |
| Google sign-in + Google recovery **on** | ✅ | `google` wrap (opt-in, see below) |
| Google sign-in, Google recovery off | ❌ | Google proves account ownership, not key possession |
| Email reset link / 6-digit code | ❌ by itself | Changes the password hash only; `bundle_password_stale=1` marks the old password wrap stale. Bundle is **not** deleted/replaced. |
| Email reset + recovery code / Google wrap / still-signed-in device | ✅ | Unwrap with that secret, rewrap under the new password, upload |
| Lose password + code, no Google wrap | ❌ forever | Backup stays ciphertext; account can still sign in, identity starts fresh. This is the E2EE guarantee, stated in-app before it happens. |

### Google-wrapped key (opt-in, off by default)

There is no way for "Sign in with Google" alone to unwrap a key
the server cannot also unwrap — Google's `sub` is known to the
server, and ID tokens rotate. So Google recovery is an explicit,
labelled trade-off:

1. User signs in with password on a device holding the bundle
   key, reads the trade-off dialog, opts in.
2. Server generates a random pepper, stores it AES-256-GCM-
   encrypted under `auth_wrap_master_key` (private config), and
   returns it once to that authenticated session.
3. Client wraps the bundle key under `pepper + "." + google_sub`
   locally and uploads the rewrapped envelope. The server never
   receives the bundle key or plaintext in the protocol.
4. On a new phone, Google sign-in (JWKS-verified) releases the
   pepper to that session; the client unwraps locally.

Honest limit, shown to the user before enabling: a server
operator with DB + config could derive the pepper and open the
backup. Password/recovery-code-only users keep the full
"server cannot read it" guarantee. Disabling deletes the pepper
server-side and re-uploads the envelope without the google wrap.
Auto-backup preserves existing recovery/google wraps, so they
are never silently dropped.

## Flows

- **Google (primary)**: native picker behind
  `GoogleSignInGateway` (plugin wiring pending owner client IDs);
  ID token → `POST /auth/v2/google` → JWKS RS256 verification
  (iss/aud/exp/email_verified), link by `google_sub` then
  verified email, else `needsUsername` (with DB-checked
  `suggestedUsername` from the Google name/email + `suggestions`)
  → pick username → create.
  Scopes: `openid email profile` only.
- **Register**: realtime username availability (400 ms debounce)
  + suggestion chips; email format checked live (existence never
  confirmed — anti-enumeration); password strength meter +
  show/hide; server floor 8+ chars / 2+ classes / not common /
  not containing username. Verification email carries link +
  6-digit code (15 min, 5 tries, 60 s resend cooldown, spam-
  folder note). Recovery code shown once.
- **Login**: username **or** email. 5 failures → 10-minute
  lockout with countdown (per identifier and per IP+identifier,
  HMAC keys). Dummy-hash verify keeps timing flat; friendly
  errors only, never raw codes.
- **Sessions**: 1-hour access token (existing `account_tokens`,
  so legacy routes keep working) + 90-day **rotating** refresh
  token in platform secure storage. Every refresh invalidates
  the previous refresh token; replaying an old one revokes the
  whole family. Active-devices list, sign-out-others, per-device
  revoke. Password change/reset revokes other sessions.
- **Forgot password**: generic response either way; 15-minute
  link + code by email, or recovery-code flow (existing). See
  matrix above for what it can/can't open.
- **Forgot username**: generic response; username emailed if the
  address has an account.
- **Change password/email**: current password required; email
  switches only after the new address is verified; old address
  gets a security notice.
- **Onboarding**: photo or avatar colour/initials, bio (≤160),
  invite link `https://x-group.is-a.dev/u/<username>` + QR +
  share. Link contains only the username. All skippable.
- **Help**: searchable FAQ; bug report with optional screenshot
  (≤2 MB, server sniffs PNG/JPEG/WebP) → ticket `XG-XXXXXXXX`,
  admin emailed via queue, reporter acked.
- **Deactivate / delete**: deactivate hides profile, sign-in
  reactivates. Delete starts a **7-day grace** (sign-in cancels,
  email notice sent); cron then purges account + bundle +
  sessions. Chats on the phone are never touched.

## Server (`server/auth_phase2/`, staged)

`auth.php` is a self-contained module for the existing
Hostinger PHP/MySQL API: prepared statements everywhere, rate
limits per route/IP, CSRF double-submit for cookie-carrying web
calls (bearer calls are not cookie-authenticated), SMTP client
for Hostinger (465 SSL / 587 STARTTLS) behind an `email_outbox`
queue (bodies scrubbed after send, cron drains retries).
Migrations: `schema-auth-phase2.sql`, or opportunistic creation
in `xg_auth2_ensure_schema()`.

### Deploy order (when approved — not done by this branch)

1. Back up the API database.
2. Add config keys from `server/auth_phase2/config.php.example`
   to private `config.php` (SMTP mailbox, admin email, HMAC
   secret; Google client IDs + wrap master key when ready).
3. Upload `auth.php` beside `api.php`; add the two-line hook
   before api.php's final 404 (see auth.php header) and call
   `xg_auth2_cron()` from the existing cron route.
4. `php -l` everything, hit `GET /api/auth/v2/health`, then
   register/verify/login/refresh/reset with a throwaway account
   before announcing. Parse-check before every upload (18 Dec
   lesson).

## Google setup (owner action needed)

Exact step-by-step: **docs/GOOGLE-LOGIN.md** (consent screen,
Web + Android clients, SHA-1 per signing key, config keys,
verify/troubleshoot). Summary:

1. Google Cloud Console → create project (free) → OAuth consent
   screen (External, app name X Group, support email; scopes
   openid/email/profile only — no verification review needed for
   these basic scopes).
2. Credentials → OAuth client ID: **Web** (for server audience +
   PWA), **Android** (package `dev.xgroup.app` + signing SHA-1),
   iOS later (bundle id).
3. Put client IDs in private server `config.php`
   (`google_*_client_id`) and build the app with
   `--dart-define=GOOGLE_WEB_CLIENT_ID=...`
   `--dart-define=GOOGLE_ANDROID_CLIENT_ID=...`.
4. Wire the platform picker plugin behind `GoogleSignInGateway`
   (google_sign_in / Credential Manager) — deliberately not
   added yet so the build stays green offline; the gateway,
   PKCE/state/nonce helpers, server verification, and UI are
   already in place. Until then the button explains setup is
   pending and username/email works fully.

## Phase 5 additions

- **Username change**: warning first; old handle stays a
  30-day alias (availability reserved, login + `/u/<old>`
  redirect), 14-day cooldown between changes, server-enforced
  (`username_aliases`, `accounts.username_changed_at`).
- **Discovery**: handle QR card (photo/initials, @handle, QR,
  copy/share) in onboarding + Account; invite link contains
  only the username, no phone/email/code.
- **Recovery errors stay generic** (anti-enumeration);
  Google-only accounts get explicit guidance to set a password
  + recovery code (`hasPassword` flag).
- **Lockout/token/clock**: server `retryAfterSec` drives the
  countdown; access 1 h + rotating refresh; `serverTime` in
  responses drives a clock-skew warning (>5 min) instead of
  mysterious session failures; logout-others in Account.
- **DP**: centre square-crop, WebP 512 (up to 1024), optimistic
  initials while processing/uploading with restore-on-failure,
  5 changes/hour client + server (`/auth/v2/profile/photo`).

## Web/PWA notes

`/u/<username>` invite landing and `/auth/verify|reset?token=`
email-link landing pages belong to the web repo; the API routes
here accept the same tokens. Web cookie sessions must use
`GET /auth/v2/csrf` + `X-CSRF-Token` on state-changing calls.
