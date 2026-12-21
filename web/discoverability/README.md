# Web mandatory-discoverability patch — STAGED, not deployed

`discoverability.js` is a pure-helper patch for the live PWA
(`~/workspace/global-chat/index.html`, outside this repo).
Nothing here is deployed; the live tree was not edited.
Merge the helpers into `index.html` (or ship as a script the
shell loads before the app script) at the anchors below,
bump the service-worker cache version, then retest as a
fresh visitor + existing user before calling it done.
Tests: `node web/discoverability/discoverability.test.js`.

## Policy (21 Dec 2026)

Once an ID/account is created, the profile is **always
discoverable** by searching its name or @username (exact
4-char code too). There is **no opt-out** and no "let people
find me" toggle. A profile is never shown in a public/
browsing list — it appears only when someone actually
searches for it. Restricting profile-photo access does not
hide the ID: name/@username/code stay visible and tappable
to the profile details. The only removal is deleting the
account (server: `DELETE /api/auth/account` deletes the
directory row; `DELETE /api/directory` alone is rejected
`403 directory_mandatory`).

## Merge anchors

1. **Remove the opt-out UI/copy.** Delete any findable/
   directory toggle and its copy wherever Settings/Privacy
   renders it; render `xgDiscoverabilityCopy(lang)` (title +
   body) in its place, and show the same disclaimer at ID
   creation / first profile save, before the ID is created.
   No switch, no "hide me", no greyed-out fake toggle.
2. **Legacy flag.** Where `gc_directory_findable_v1` is read,
   replace the value with `xgMigrateFindableFlag(stored)`
   and store it back; never branch publishing or search
   visibility on it again. Existing users who had opted out
   become searchable on next open (publish below) — that is
   the policy change, and the disclaimer in Settings is how
   they are told.
3. **Mandatory publish.** On identity creation, on profile
   name/code/country change, and on app open (throttled like
   other republishes), if `xgShouldPublishDirectory(profile)`
   then sign `xgDirectoryProofContent(profile)` with the
   device key (kind-1, tags `[['c','directory']]`,
   `created_at` seconds, server-offset adjusted) and
   `POST /api/directory` with `xgDirectoryPublishBody(profile,
   proof)`. Never send `findable:false`; never send
   `DELETE /api/directory` — any legacy unpublish call site
   is replaced by `xgDirectoryUnpublish()` + the disclaimer.
   A failed publish retries on next open; do not show a
   "not findable" state as if it were a user choice.
4. **Search-only people search.** Gate the search box with
   `xgPeopleSearchQuery` / `xgPeopleSearchPath` (minimum 3
   characters; below that show `searchTooShort`, send
   nothing). There is no list endpoint to call — do not
   prefetch or browse people. Render at most the rows
   `xgCleanPeopleResults` returns (server caps at 10);
   name/@username/code render and stay tappable even when
   the photo is restricted/absent.
5. **Account deletion copy** must say it also removes the
   profile from search (it is the only way out).

## Compatibility notes

- Old web builds against the new server: a toggle-off
  `DELETE /api/directory` gets `403 directory_mandatory`
  and the profile stays searchable — ship this patch with
  or before the server deploy so the UI never claims
  otherwise. A publish in the shipped native shape
  (`{proof, profile:{...}, findable:true}`) is also accepted
  by the server; new web code sends the canonical shape.
- 2-character people searches now return nothing (server
  minimum is 3; exact @username/code are unaffected). The
  search hint copy says so.
- Username-prefix + name-contains matching, exact-code
  only: searching a partial code or a username substring
  no longer matches. This is deliberate anti-enumeration.
