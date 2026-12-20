# Phase 6 integration report

Base: `main` 2141952 (v1.1.2+12). Integrated branch:
`feat/p6-integrated`, version **1.2.0+13**
(`pubspec.yaml` + `lib/app/app_version.dart` in step).

## Branches merged (all six, --no-ff)

| Branch | Head | What it brought |
|---|---|---|
| feat/p6-group-info | e0f4b30 | Group info parity: `X / 5,000` header, lists, settings rows, overflow |
| feat/p6-account | 8dec5b4 | Account hub: profile QR/reserve @username, linked devices, passkey capability probe, security prefs, info export |
| feat/p6-settings | cd9b5e9 | Privacy audiences/checkup, Chats, Appearance (icon variants/accent), Notifications extras, Storage extras |
| feat/p6-updates | d0a34c4 | Updates tab: Status row + privacy lock, Channels, Events |
| feat/p6-tools | acb141e | Business/creator tools + Help Center (orders/payments UI only, no gateway) |
| feat/p6-arch | 9cbfaa9 | Staged server `server/phase6/` (channels/business/profile/privacy/passkey), architecture map, dead-button audit |

## Merge conflicts (3, all union-resolved, QA security kept)

1. `MainActivity.kt` (account × settings): both method channels kept —
   `dev.xgroup.app/passkeys` (capability probe only, no credential
   created) and `dev.xgroup.app/app_icon` (launcher-alias switch).
   Manifest aliases `.IconDefault/.IconMarigold/.IconPlum/.IconDark`
   verified against the channel map; exactly one enabled, default on.
2. `lib/app/app_state.dart` (settings × updates): presence reciprocity
   (`_hidePresenceBothWays`) kept alongside channel room sets;
   `visibleChats` excludes locked chats **and** channels.
3. `lib/data/auth/auth_models.dart` (account × tools): both FAQ sets
   kept (passkey/security/business-label/info-export + tools/payments/
   report).

No other conflicts. No calls/WebRTC/TURN and no payment gateway or
money movement anywhere in the merged diff (grep-verified; payments
copy explicitly says display-only UPI QR + manual order notes).
Strict 5,000 cap untouched in client and staged server
(`cap refuses at 5000` in the PHP suite).

## Integration wiring done in this pass

- **Settings navigation unified** (`settings_screen.dart`): one list —
  profile, account sign-in, Account hub, (password / recovery code /
  delete quick tiles when signed in), Privacy, Chats, Notifications,
  Appearance, Permissions, Storage, **Updates** (new tile → Status/
  Channels/Events), Explore groups, Business & creator tools, Owner
  dashboard, Diagnostics, Encryption, Help, About. Removed the two
  duplicate tiles that both opened the Account hub
  ("Account, devices & email", "Profile, bio & invite link") — the hub
  itself carries those sections.
- **Locked chats tile fix** (dead-button audit item 2 in
  `docs/PHASE6.md`): Privacy → Locked chats now has a chevron and
  opens the same PIN-gated locked folder as Home
  (`openLockedChats`), with the honest "Set an app PIN first" hint
  when no PIN exists. Never a dead tile.
- **Scam alert in-thread** (`chat_screen.dart`): DM-only, warn-only
  banner driven by the existing `ScamAlertPolicy` and the
  Settings > Account > Scam alerts toggle. Computed on-device from
  loaded incoming text (locked/deleted bodies excluded): identity-key
  changed, asks-for-code, asks-for-money, first-contact link (only
  when full history is loaded, so it never mislabels; earliest-message
  pass contributes only its first-contact warning, never stale
  code/money warnings). Dismissible per chat visit; never blocks.
- **Version bump** 1.2.0+13.

## Verification

- `flutter analyze`: **No issues found.**
- `flutter test --concurrency=1` (full suite, serial):
  **405 passed, 0 failed** (one flaky test-harness race in the new
  locked-tile test — async screen load vs db.close — fixed and the
  full suite re-run green).
- `php -l`: clean on every staged PHP file (auth_phase2,
  device-first, phase6, tools-server-api).
- `php server/phase6/tests/run.php`: **ALL PASS** (45 checks incl.
  5,000 cap boundary, payment-field guard, WebAuthn clientData,
  CBOR/COSE parse, ES256 sign/verify round-trip + tamper rejection).
- New `test/p6_integration_test.dart` (3 widget tests): unified
  settings navigation + Updates tile opens Updates screen + no
  duplicate hub tiles; Privacy Locked chats tile tappable with PIN
  hint; scam banner shows in DM and dismisses.

## Gaps / not done (honest)

- **Nothing deployed.** `server/phase6/` (and the earlier staged
  auth/device-first modules) remain staged only; no server, config or
  cron was touched. Passkey enrolment, channel server routes,
  business/catalog sync and privacy server sync stay pending until
  the staged deploy + owner inputs (OAuth IDs, SMTP mailbox, Super
  Admin hash, cron secret, passkey RP/assetlinks) land.
- **Not phone-proven.** App-icon alias switching, passkey capability
  probe, scam banner, locked-folder-from-Privacy and the Updates tab
  need a real-phone pass on the 1.2.0 build; closed-app notification
  proof is still outstanding from Phase 1–5 and is not claimed here.
- Scam banner covers DMs only (policy is DM-shaped); group scam
  warnings are a later slice. Dismissal is per-visit, not persisted.
- Hindi long-tail strings for new Phase 6 surfaces remain English,
  SQLCipher at-rest still open, debug-signed test APKs still not
  production — all carried over, unchanged by this integration.
