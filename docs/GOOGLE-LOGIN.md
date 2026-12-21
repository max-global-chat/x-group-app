# Google login — owner setup (exact steps, ~15 min, free)

## Status (21 Dec 2026)

- ✅ Firebase Google provider **enabled** (project
  `x-group-c57f3`). Web client ID (public):
  `417257532249-gclrke1hh09vntrsde744j05q13293ee.apps.googleusercontent.com`
  — compiled into the app as the default
  `GOOGLE_WEB_CLIENT_ID` (dart-define overrides) and in
  `server/auth_phase2/config.php.example`.
- ✅ Stable native **upload keystore** generated (private,
  never in git; CI reads it from GitHub secrets — below).
  Release SHA-1: `BD:CB:4F:A9:D5:A1:36:5E:CB:52:47:1F:B9:DF:8A:58:E8:BF:9C:26`
  SHA-256: `2D:D8:33:C2:11:08:C8:A7:56:55:6E:30:B7:D0:07:8D:E0:12:F9:B7:C8:7B:4F:26:B3:FF:ED:1C:07:F7:F0:61`
  CI prints the fingerprint each build to catch key changes.
- ✅ **Android** OAuth client created for `dev.xgroup.app` +
  the upload SHA-1 above (public ID):
  `417257532249-e9mt9rmj5t7f9712rcv7ggc2cam4heff.apps.googleusercontent.com`
  — in `server/auth_phase2/config.php.example`, and the
  refreshed `android/app/google-services.json` (now carrying
  both Android + Web OAuth clients) is committed.
- ⏳ Still needed: (1) set the four GitHub secrets below so CI
  signs with this key (until then builds are debug-signed with
  an unstable SHA-1 and the Google picker fails);
  (2) server deploy with both client IDs in private
  `config.php`; (3) publish consent screen before launch.

GitHub repo → Settings → Secrets and variables → Actions:

| Secret | Value |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | base64 of the private upload keystore |
| `ANDROID_KEYSTORE_PASSWORD` | keystore password (private signing-info) |
| `ANDROID_KEY_ALIAS` | `xgroup-upload` |
| `ANDROID_KEY_PASSWORD` | key password (same private file) |

Note: switching from debug-signed test APKs to upload-signed
means existing installs must uninstall once (signature
change); identity restores via Google/email account backup.

Server code is ready (`server/auth_phase2/auth.php`,
`POST /auth/v2/google`). It stays **off** — answering
`503 google_not_configured` — until the client IDs below are in
the server's private `config.php`. No client **secret** is
needed or wanted anywhere: the server verifies ID tokens
against Google's public JWKS keys.

You need **two** OAuth clients in **one** Google Cloud project:

| Client | Type | Used for |
|---|---|---|
| Web | Web application | Audience (`aud`) of every ID token — the app passes it as `serverClientId`, so even Android tokens are addressed to this ID. Also the PWA. |
| Android | Android | Proves the app is really `dev.xgroup.app` signed with your key (package name + SHA-1). One Android client **per signing key** (see step 4). |

## 1. Pick the project

Use the **existing Firebase project `x-group-c57f3`** (a Firebase
project *is* a Google Cloud project; FCM already uses it), so
there is one project to manage:
<https://console.cloud.google.com/> → project picker →
`x-group-c57f3`. (A brand-new project also works, but then
Firebase and Google login live in different places.)

## 2. OAuth consent screen

APIs & Services → OAuth consent screen:

- User type: **External** → Create.
- App name: `X Group`; user support email: your email.
- App logo: optional (the X Group squircle).
- Authorized domains: add `x-group.is-a.dev`.
- Developer contact email: your email. Save and continue.
- Scopes: add only `openid`, `.../auth/userinfo.email`,
  `.../auth/userinfo.profile`. Nothing else — these basic
  scopes need no Google verification review.
- While the app is in **Testing**, only listed **test users**
  can sign in — add your own Google account there for the
  first test. Before launch: **Publish app** (Production), or
  real users will be blocked.

## 3. Web client ID

APIs & Services → Credentials → Create credentials →
OAuth client ID:

- Application type: **Web application**, name `X Group web`.
- Authorized JavaScript origins: `https://x-group.is-a.dev`
  (add `http://localhost` only if testing the PWA locally).
- Authorized redirect URIs: **leave empty** — the ID-token
  flow does not use redirects.
- Create → copy the client ID
  (`….apps.googleusercontent.com`). Ignore the client secret;
  do not put it in the app or the repo.

## 4. Android client ID(s) — package + SHA-1

Credentials → Create credentials → OAuth client ID →
**Android**, name `X Group Android`:

- Package name: `dev.xgroup.app`
- SHA-1 certificate fingerprint: from your signing key.

**Every signing key needs its own Android client** (same
package, different SHA-1), or sign-in fails on builds signed
with that key (`DEVELOPER_ERROR` / ApiException 10):

1. **Debug/test APKs** — the debug keystore that signed the
   test build. On a machine with the keystore:
   `keytool -list -v -keystore ~/.android/debug.keystore -alias androiddebugkey -storepass android`
   → copy the `SHA1:` line. (CI test builds sign with the CI
   runner's debug key — its SHA-1 is different again; get it
   from the build log / `gradlew signingReport` in CI, or move
   test builds to the upload key.)
2. **Upload key** (the key you sign release AABs with):
   `keytool -list -v -keystore <upload-keystore> -alias <alias>`.
3. **Play App Signing key** (what users' phones actually see
   after Play re-signs): Play Console → your app → Setup →
   App integrity → App signing key certificate → SHA-1.

Create one Android client per SHA-1 you actually ship. Only
the release Android client ID goes in server config (step 5);
the others just need to exist in Google Cloud.

## 5. Put the IDs in place

Server — private `public_html/api/config.php` only (template:
`server/auth_phase2/config.php.example`):

```php
'google_web_client_id'     => '417257532249-gclrke1hh09vntrsde744j05q13293ee.apps.googleusercontent.com',
'google_android_client_id' => '417257532249-e9mt9rmj5t7f9712rcv7ggc2cam4heff.apps.googleusercontent.com',
'google_ios_client_id'     => '', // later, with iOS
```

App build: the web client ID above is the compiled-in
default, so plain CI builds work. Override only to test a
different project:

```sh
--dart-define=GOOGLE_WEB_CLIENT_ID=….apps.googleusercontent.com
```

## 6. Verify

1. `GET /api/auth/v2/health` → `"google": true`
   (false = IDs missing/placeholder/mis-shaped in config).
2. Sign in with Google in the app as a test user. First time
   the server answers `needsUsername` with a
   `suggestedUsername` (from your Google name, checked free)
   plus `suggestions`; picking one creates the account, and
   the next Google sign-in goes straight in.
3. Troubleshooting:
   - `google_invalid` on the server / audience mismatch →
     the Web client ID in config ≠ the `GOOGLE_WEB_CLIENT_ID`
     the app was built with.
   - `DEVELOPER_ERROR` (10) on the phone → no Android client
     matches this build's package + SHA-1 (step 4).
   - "Access blocked / app not verified" → consent screen
     still in Testing and this account isn't a test user
     (step 2).

## What the server checks (for the record)

Every ID token: RS256 signature against Google's JWKS
(`https://www.googleapis.com/oauth2/v3/certs`, cached privately,
refetched on key rotation), `iss` is Google, `aud`/`azp` is one
of the client IDs above, `exp`/`iat`/`nbf` sane, `sub` present
(the stable account key), and a **verified** email
(`email_verified` strictly true) — an unverified email never
creates or links an account. Scopes requested: `openid email
profile` only; no phone number, no contacts, no Drive.
