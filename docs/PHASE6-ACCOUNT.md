# Phase 6 — Settings / Account / Linked devices (worker B)

Branch `feat/p6-account` off main `2141952`. Free auth only:
Google or username/email + password, recovery code, email
codes. **No phone number, no SMS anywhere.**

## What shipped (client)

- **Account hub** (`lib/features/account/account_hub_screen.dart`),
  reachable from Settings > Account whether signed in or not.
  Settings' old devices/QR tiles now land here too.
- **Profile QR + reserve/edit @username**: QR/invite card shows
  with a reserved username even without an account (contains
  only the username). Reserve dialog prefills the saved draft,
  persists as typed, live availability check, suggestions when
  taken, and honest states — pending (offline, saved on phone)
  is never shown as reserved; only server-confirmed is.
  Edit name/bio in-hub; photo/bio via existing onboarding.
- **Linked devices**: lists server sessions (this device
  first, linked/last-active times), revoke one, log out all
  others (two-step gate + confirm) via existing
  `/auth/v2/sessions*`. On 404/405 (staged server not
  deployed) it shows "server update pending", no invented
  list, logout-others disabled, and points at password change
  as the working way to sign out other devices.
- **Passkeys**: Android capability probe
  (`dev.xgroup.app/passkeys` channel in MainActivity:
  Credential Manager passkeys = API 34+ and secure screen
  lock) + server probe (`GET /auth/v2/passkeys`). States:
  unsupported / unknown / serverPending / ready. There is
  deliberately **no enrol button**: enrolment needs the
  WebAuthn relying-party server (challenge issue/verify,
  credential store, `assetlinks.json` for the app domain) and
  the Credential Manager create/get flow, neither of which
  exists yet. A button that cannot create a real passkey
  would be fake. `canEnrol` requires the server to report
  `enrolmentEnabled: true`.
- **Password / email / identifier**: set/change password
  (Google-only included, recovery code shown once when
  created, other devices signed out), recovery-code regen,
  change email (existing verified-code flow in AccountScreen),
  change identifier (new @username via existing
  `/auth/v2/username/change` with 30-day alias + 14-day
  cooldown copy, or new email routed to the verified flow).
  Sensitive actions are gated by two-step when enabled.
- **Two-step verification + app lock**: status tiles into the
  existing Privacy screen (PIN/TOTP, app lock). 2SV now also
  gates password change, identifier change, logout-others,
  recovery-code regen and info export in the hub.
- **Security notifications + scam alerts**: toggles, on by
  default, saved on-device first; server sync via
  `POST /auth/v2/preferences` when signed in, with an honest
  "saved on this phone, sync pending" state on 404/offline.
  `ScamAlertPolicy` (pure, tested) produces warnings for
  identity-key change, code/password requests, money
  requests, first-contact links.
- **Business / creator toggle**: one `accountKind` field
  (personal/business/creator), mutually exclusive, shown on
  the profile header; same local-first + pending-sync rules.
- **Request account info / export**: server request via
  `POST /auth/v2/account/info-export` (404 = honestly
  "not switched on yet, nothing was requested"); on-phone
  JSON export (profile, account, security, chat list) shared
  as a file, with secret-key redaction at any depth — no
  message contents, passwords, codes, tokens or keys.
- **Deactivate / delete**: tiles into the existing flow
  (password required, 7-day grace, chats on phone stay).

Domain logic is modular and pure in
`lib/data/account/account_prefs.dart`; AppState only holds
`accountPrefs` + load/save wiring. Tests:
`test/p6_account_test.dart`.

## Server contract needed (staged module, not deployed)

| Route | Purpose | Client behaviour until live |
|---|---|---|
| `GET /auth/v2/sessions`, `POST .../revoke`, `POST .../logout-others` | linked devices | pending banner, logout-others disabled |
| `POST /auth/v2/preferences` `{securityNotifications, scamAlerts, accountKind}` | sync toggles/kind; also drive security-alert emails + profile label | local value stands, sync-pending shown |
| `GET /auth/v2/passkeys` → `{passkeys:[...], enrolmentEnabled:bool}` + WebAuthn register/authenticate endpoints + `assetlinks.json` | passkey enrol/sign-in | capability shown, no enrol button |
| `POST /auth/v2/account/info-export` | email server-held account/session metadata | "not switched on yet" |
| security-event hooks (new sign-in/device, password/email/username change) | security notifications | toggle stored; no alerts sent yet |

## Gaps / not done

- Passkey enrolment + sign-in (needs server WebAuthn +
  Credential Manager flow + domain asset links; iOS later).
- Scam-alert warnings are policy + toggle only; rendering
  them inside DM threads is chat-surface work (other worker)
  to avoid conflicts — policy is ready to call.
- Business/creator label is local + profile header; showing
  it to other people needs the directory/profile payload to
  carry `accountKind` (server + directory publish).
- Security notifications have no sender until the server
  hooks above exist; the toggle must not be described as
  live alerting until then.
- Email change / Google recovery / deactivate / delete still
  live in `AccountScreen` (hub tiles route there) rather
  than being duplicated.
- Nothing here is phone-proven; the passkey probe in
  particular needs a real Android 14+ phone and an older
  phone to confirm both branches.
