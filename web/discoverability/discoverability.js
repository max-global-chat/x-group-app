/* X Group PWA — mandatory discoverability patch (STAGED, not deployed).
 *
 * Policy (21 Dec 2026, supersedes the opt-in directory): once an
 * ID/account is created, the profile is ALWAYS discoverable by
 * searching its name or @username (exact code too). There is no
 * opt-out / "let people find me" toggle, and no browsing list —
 * a profile appears only when someone actually searches for it.
 * Even when profile-photo access is restricted, the ID stays
 * visible and tappable to the profile details.
 *
 * Pure helpers to merge into index.html (anchors in README.md):
 *  1. Disclaimer copy (EN/HI) shown instead of any toggle, at ID
 *     creation and in Settings/Privacy.
 *  2. Search gate mirroring the server: minimum 3 characters,
 *     search-only (never call a list endpoint — none exists).
 *  3. Mandatory directory publish: canonical POST /api/directory
 *     body + signed-proof content builder. Publishing is not
 *     conditional on any stored findable flag; a legacy
 *     gc_directory_findable_v1='0' is migrated away and ignored.
 *  4. Unpublish is refused client-side too: DELETE /api/directory
 *     is never sent (the server rejects it 403
 *     directory_mandatory); removal is account deletion only.
 *
 * No network, no storage, no DOM in this file.
 */
'use strict';

/* ---------- 1. disclaimer copy (replaces the opt-out toggle) ---------- */
const XG_DISCOVERABILITY_COPY = {
  en: {
    title: 'People can find you by search',
    body: 'Your name, @username and ID code are always searchable '
      + 'on X Group, so people who know them can find you and '
      + 'start a chat. There is no option to hide your profile '
      + 'from search. Your profile is never shown in a public '
      + 'list — it appears only when someone searches for your '
      + 'name, @username or code. Restricting your profile photo '
      + 'does not hide your ID. To be removed from search, delete '
      + 'your account.',
    searchHint: 'Search by name, @username or code (at least 3 characters)',
    searchTooShort: 'Type at least 3 characters to search people.',
  },
  hi: {
    title: 'लोग आपको खोजकर ढूँढ सकते हैं',
    body: 'आपका नाम, @username और ID कोड X Group पर हमेशा खोजे जा '
      + 'सकते हैं, ताकि जिन्हें ये पता हैं वे आपको ढूँढकर चैट शुरू '
      + 'कर सकें। अपनी प्रोफ़ाइल को खोज से छिपाने का कोई विकल्प '
      + 'नहीं है। आपकी प्रोफ़ाइल किसी सार्वजनिक सूची में नहीं '
      + 'दिखती — वह तभी दिखती है जब कोई आपका नाम, @username या '
      + 'कोड खोजता है। प्रोफ़ाइल फ़ोटो सीमित करने से आपकी ID नहीं '
      + 'छिपती। खोज से हटने के लिए अपना खाता हटाएँ।',
    searchHint: 'नाम, @username या कोड से खोजें (कम से कम 3 अक्षर)',
    searchTooShort: 'लोगों को खोजने के लिए कम से कम 3 अक्षर लिखें।',
  },
};
function xgDiscoverabilityCopy(lang) {
  return XG_DISCOVERABILITY_COPY[lang] || XG_DISCOVERABILITY_COPY.en;
}

/* ---------- 2. search gate (mirrors the server contract) ---------- */
const XG_PEOPLE_SEARCH_MIN = 3;
const XG_PEOPLE_SEARCH_MAX_Q = 30;
const XG_PEOPLE_SEARCH_CAP = 10;

/* Normalize a people-search query the way the server does:
   collapse whitespace, trim, drop leading '@'s for the length
   check. Returns the query to send, or '' when it must not be
   sent at all (below the minimum — search-only, no browsing). */
function xgPeopleSearchQuery(raw) {
  const q = String(raw == null ? '' : raw).replace(/\s+/g, ' ').trim();
  const bare = q.replace(/^@+/, '');
  if (bare.length < XG_PEOPLE_SEARCH_MIN || bare.length > XG_PEOPLE_SEARCH_MAX_Q) return '';
  return q;
}
function xgPeopleSearchPath(raw) {
  const q = xgPeopleSearchQuery(raw);
  return q === '' ? '' : '/people/search?q=' + encodeURIComponent(q);
}
/* Cap/shape a server answer defensively: at most 10 rows, each
   with a pubkey; name/username/code stay visible even when the
   photo is restricted (photo access never hides the ID). */
function xgCleanPeopleResults(raw) {
  if (!Array.isArray(raw)) return [];
  const out = [];
  for (const r of raw) {
    if (!r || typeof r !== 'object') continue;
    const pubkey = typeof r.pubkey === 'string' ? r.pubkey.toLowerCase() : '';
    if (!/^[0-9a-f]{64}$/.test(pubkey)) continue;
    const username = typeof r.username === 'string'
      && /^[a-z0-9._]{3,20}$/.test(r.username) ? r.username : null;
    const code = typeof r.code === 'string'
      && /^[0-9A-Z]{4}$/.test(r.code) ? r.code : null;
    const name = typeof r.name === 'string' && r.name.trim() !== ''
      ? r.name.trim().slice(0, 30) : null;
    const country = typeof r.country === 'string'
      && /^[A-Za-z]{2}$/.test(r.country) ? r.country.toUpperCase() : '';
    out.push({ pubkey, name, username, code, country });
    if (out.length >= XG_PEOPLE_SEARCH_CAP) break;
  }
  return out;
}

/* ---------- 3. mandatory publish ---------- */
/* Legacy opt-in flag migration: whatever was stored, the answer
   is always publish. Returns the value to store back ('1') so a
   stale '0' never resurrects a toggle or skips a publish. */
function xgMigrateFindableFlag(_stored) {
  return '1';
}
function xgShouldPublishDirectory(profile) {
  return !!(profile
    && typeof profile.code === 'string' && /^[0-9A-Z]{4}$/.test(profile.code)
    && typeof profile.pubkey === 'string' && /^[0-9a-f]{64}$/.test(profile.pubkey));
}
/* Canonical POST /api/directory body. `proof` is the signed
   kind-1 event (tags [['c','directory']]) over
   xgDirectoryProofContent(profile) — sign with the device key
   like meta-actor proofs, created_at in seconds, adjusted by
   the server-time offset. Never send findable:false. */
function xgDirectoryProofContent(profile) {
  return {
    channel: 'directory',
    content: {
      type: 'directory',
      code: profile.code,
      pubkey: profile.pubkey,
      name: String(profile.name == null ? '' : profile.name).trim().slice(0, 30),
    },
  };
}
function xgDirectoryPublishBody(profile, proof) {
  if (!xgShouldPublishDirectory(profile) || !proof) return null;
  const body = {
    code: profile.code,
    pubkey: profile.pubkey,
    name: String(profile.name == null ? '' : profile.name).trim().slice(0, 30),
    country: typeof profile.country === 'string'
      && /^[A-Za-z]{2}$/.test(profile.country)
      ? profile.country.toUpperCase() : '',
    proof,
  };
  return body;
}

/* ---------- 4. no unpublish ---------- */
/* There is deliberately no delete/unpublish builder. Any legacy
   code path that tries to turn findability off gets this
   refusal instead of a request; the UI shows the disclaimer
   (section 1) and points at account deletion. */
function xgDirectoryUnpublish() {
  return {
    ok: false,
    error: 'directory_mandatory',
    message: 'Profiles are searchable by name, @username and code; '
      + 'there is no opt-out — delete the account to be removed.',
  };
}

if (typeof module !== 'undefined') {
  module.exports = {
    XG_DISCOVERABILITY_COPY, XG_PEOPLE_SEARCH_MIN,
    XG_PEOPLE_SEARCH_MAX_Q, XG_PEOPLE_SEARCH_CAP,
    xgDiscoverabilityCopy, xgPeopleSearchQuery, xgPeopleSearchPath,
    xgCleanPeopleResults, xgMigrateFindableFlag,
    xgShouldPublishDirectory, xgDirectoryProofContent,
    xgDirectoryPublishBody, xgDirectoryUnpublish,
  };
}
