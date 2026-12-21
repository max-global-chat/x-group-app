# Mandatory discoverability (21 Dec 2026)

Supersedes the earlier opt-in directory. Once a user creates an
ID/account they are always discoverable by searching name or
@username (exact code too). There is no hide/opt-out option.

- Disclaimer (EN/HI) acknowledged at ID/account creation
  (form + Google); existing users get a one-time notice.
  Ack persists across settings reset and backup restore.
- Search-only: minimum 3 chars, max 10 results, no browsable
  list endpoint, server anti-enumeration rate limits.
- Name/@username/code always visible and tappable to a profile
  sheet (Message/Block/Report). Restricting profile photo
  shows initials; it never hides the ID.
- Removal only by deleting the account (directory row deleted);
  account-free identities age out after 180 days stale.
- Voice-guided account creation: Hindi/English chosen first,
  each step spoken (offline system TTS) with replay/mute/skip
  and written text; missing Hindi voice is stated honestly,
  never spoken in the wrong voice. Recovery code never spoken.

Limits: server/web are staged, not deployed; photo in people
search is fail-closed initials until an audience-filtered photo
source is wired; TTS needs phone proof; modified clients /
already-shared links are outside server control.
