/* X Group PWA — QA interop patch (STAGED, not deployed).
 *
 * Pure helpers to merge into index.html so the web client
 * stops dropping / misreading what the native app sends:
 *
 * 1. Sanitizer fields: url (hosted media), chunks manifest,
 *    contact card, username, quiz poll fields — all capped
 *    and shape-checked, mirroring native Envelope/PollData/
 *    ContactCard/ChunkManifest validation exactly.
 * 2. Hosted media types: native sends image/video/audio/file
 *    + https url (+ mediaKey/Iv/Tag/Hash); older hosted-*
 *    type names normalize onto the same kinds.
 * 3. Side channels receipts/status/privacy/reports (+ the
 *    checklist channel web already has): MQTT topic names,
 *    Nostr c-tag names, E2EE-only rule, payload cleaners.
 * 4. Meta/safety preservation: unknown fields (roles, audit,
 *    removed, banned, automod, grandfathered, future fields)
 *    survive a web saveMetaLocal/publishMeta round-trip
 *    instead of being wiped by the whitelist.
 * 5. Moderator semantics: role/perm checks matching native
 *    GroupRoles (moderator deletes/approves/pins, never
 *    manages roles/safety; owner untouchable).
 * 6. /u/<username> and /join/<slug> landing parsing.
 * 7. Signed-proof content builders for relay ACK / pub proof
 *    / group visibility / leave (server now requires them).
 *
 * No network, no storage, no DOM. Integration anchors are in
 * README.md beside this file. Checklist rendering/ticking
 * already exists on web — only its channel mapping is listed
 * here for completeness; do not rebuild it.
 */
'use strict';

/* ---------- small cleaners (mirror index.html helpers) ---------- */
function xgQaCleanCtl(v, max) {
  return String(v == null ? '' : v)
    .replace(/[\u0000-\u001f\u007f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufeff]/g, '')
    .slice(0, max || 4000);
}
function xgQaIsSafeIdKey(v) {
  return typeof v === 'string' && v !== '' && v !== '__proto__'
    && v !== 'constructor' && v !== 'prototype';
}
function xgQaBoundedNum(v, min, max, def) {
  const n = Number(v);
  if (!isFinite(n)) return def;
  return Math.max(min, Math.min(max, n));
}
function xgQaHttpsUrl(v, maxLen) {
  if (typeof v !== 'string' || !v || v.length > (maxLen || 2048)) return '';
  try {
    const u = new URL(v);
    if (u.protocol !== 'https:' || u.username || u.password) return '';
    const host = u.hostname.toLowerCase();
    if (!host || host === 'localhost' || host.endsWith('.localhost')
      || host.endsWith('.local') || host.endsWith('.internal')) return '';
    if (/^\d{1,3}(\.\d{1,3}){3}$/.test(host) || host.includes(':')) return '';
    return host.includes('.') ? u.href : '';
  } catch (_) { return ''; }
}
function xgQaCleanUsername(v) {
  let u = xgQaCleanCtl(v, 32).trim().toLowerCase();
  if (u.startsWith('@')) u = u.slice(1);
  return /^[a-z0-9._]{3,20}$/.test(u) ? u : '';
}

/* ---------- 1+2. message sanitizer fields ---------- */
/* Add these to sanitizeMessage's keep-list, add the hosted-*
   names to its types list, then call xgQaApplyMessageFields(o, m)
   just before `return o`. Deleted tombstones must NOT get
   these fields back (the tombstone branch returns earlier). */
const XG_QA_KEEP_FIELDS = [
  'username', 'chunks', 'contact',
  'quizCorrect', 'quizExplanation', 'endedTs', 'cancelledTs',
];
const XG_QA_HOSTED_TYPES = {
  'hosted-image': 'image',
  'hosted-video': 'video',
  'hosted-audio': 'audio',
  'hosted-file': 'file',
  'hosted-document': 'file',
};
const XG_QA_MEDIA_TYPES = ['image', 'video', 'audio', 'file', 'document',
  'sticker', 'hosted-video', 'hosted-video-pending',
  ...Object.keys(XG_QA_HOSTED_TYPES)];

function xgQaCleanContact(raw) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const name = xgQaCleanCtl(raw.name, 60).trim();
  if (!name) return null;
  const out = { name };
  const username = xgQaCleanUsername(raw.username);
  if (username) out.username = username;
  const code = xgQaCleanCtl(raw.code, 8).trim().toUpperCase();
  if (/^[A-Z0-9]{4}$/.test(code)) out.code = code;
  if (typeof raw.pubkey === 'string' && /^[0-9a-f]{64}$/.test(raw.pubkey)) {
    out.pubkey = raw.pubkey;
  }
  const country = xgQaCleanCtl(raw.country, 2).trim().toUpperCase();
  if (/^[A-Z]{2}$/.test(country)) out.country = country;
  return out;
}

/* Chunk manifest: {v:1, fileSize, chunkSize, chunks:[{i,size,
   url,k,iv,tag,hash}]} — caps mirror native ChunkManifest
   (512 x 4MB = 2GB ceiling, https chunk urls, exact index
   sequence, sizes summing to fileSize). Any defect drops the
   whole manifest: a half-valid manifest must never drive a
   download. */
function xgQaCleanChunks(raw) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return null;
  const fileSize = Number(raw.fileSize);
  const chunkSize = Number(raw.chunkSize) || 4 * 1024 * 1024;
  if (!isFinite(fileSize) || fileSize <= 0 || fileSize > 512 * 4 * 1024 * 1024) return null;
  if (chunkSize <= 0 || chunkSize > 16 * 1024 * 1024) return null;
  if (!Array.isArray(raw.chunks) || !raw.chunks.length || raw.chunks.length > 512) return null;
  const expectCount = Math.ceil(fileSize / chunkSize);
  if (raw.chunks.length !== expectCount) return null;
  const chunks = [];
  let sum = 0;
  for (let idx = 0; idx < raw.chunks.length; idx++) {
    const c = raw.chunks[idx];
    if (!c || typeof c !== 'object') return null;
    if (Number(c.i) !== idx) return null;
    const size = Number(c.size);
    const expectSize = Math.min(chunkSize, fileSize - idx * chunkSize);
    if (!isFinite(size) || size !== expectSize) return null;
    sum += size;
    const chunk = { i: idx, size };
    if (c.url != null) {
      const url = xgQaHttpsUrl(c.url, 512);
      if (!url) return null;
      chunk.url = url;
    }
    const b64 = (v, max) => (typeof v === 'string' && v && v.length <= max
      && /^[A-Za-z0-9+/=]+$/.test(v)) ? v : null;
    if (c.k != null) { const k = b64(c.k, 44); if (!k) return null; chunk.k = k; }
    if (c.iv != null) { const iv = b64(c.iv, 16); if (!iv) return null; chunk.iv = iv; }
    if (c.tag != null) { const tag = b64(c.tag, 24); if (!tag) return null; chunk.tag = tag; }
    if (c.hash != null) {
      if (typeof c.hash !== 'string' || !/^[0-9a-f]{64}$/.test(c.hash)) return null;
      chunk.hash = c.hash;
    }
    chunks.push(chunk);
  }
  if (sum !== fileSize) return null;
  return { v: 1, fileSize, chunkSize, chunks };
}

function xgQaApplyMessageFields(o, m) {
  if (!o || !m || o.deleted) return o;
  /* Hosted type names normalize to the base media kind; the
     url is what makes it hosted. Native hosted media already
     arrives as image/video/audio/file + url — the old
     sanitizer kept url ONLY for hosted-video, so a native
     hosted photo/voice/file lost its download entirely. */
  if (XG_QA_HOSTED_TYPES[m.type]) {
    o.type = XG_QA_HOSTED_TYPES[m.type];
    o.hosted = true;
  }
  const isMedia = XG_QA_MEDIA_TYPES.includes(m.type)
    || XG_QA_MEDIA_TYPES.includes(o.type);
  o.url = isMedia ? xgQaHttpsUrl(m.url, 2048) : '';
  if (o.url && !o.data) o.hosted = true;
  if (!o.hosted) delete o.hosted;

  const username = xgQaCleanUsername(m.username);
  if (username) o.username = username; else delete o.username;

  const contact = (m.type === 'text' || m.type === 'contact')
    ? xgQaCleanContact(m.contact) : null;
  if (contact) {
    o.contact = contact;
    if (o.type === 'contact') o.type = 'text';
    if (!o.text) {
      o.text = '👤 ' + contact.name
        + (contact.username ? ' (@' + contact.username : '')
        + (contact.code ? (contact.username ? ' · ' : ' (') + contact.code : '')
        + (contact.username || contact.code ? ')' : '');
    }
  } else {
    delete o.contact;
    if (o.type === 'contact') o.type = 'text';
  }

  const chunks = isMedia ? xgQaCleanChunks(m.chunks) : null;
  if (chunks) { o.chunks = chunks; o.hosted = true; } else delete o.chunks;

  /* Quiz poll fields (native PollData): quizCorrect indexes
     options, single-answer, explanation capped 500. Without
     these a native quiz rendered as a plain poll and the
     answer/reveal never worked on web. */
  if (m.type === 'poll' && Array.isArray(o.options) && o.options.length >= 2) {
    const qc = Number(m.quizCorrect);
    if (isFinite(qc) && Number.isInteger(qc) && qc >= 0 && qc < o.options.length) {
      o.quizCorrect = qc;
      o.allowMultiple = false;
      const expl = xgQaCleanCtl(m.quizExplanation, 500).trim();
      if (expl) o.quizExplanation = expl; else delete o.quizExplanation;
    } else {
      delete o.quizCorrect;
      delete o.quizExplanation;
    }
    o.ended = m.ended === true;
    const endedTs = Number(m.endedTs);
    if (isFinite(endedTs) && endedTs > 0) {
      o.endedTs = xgQaBoundedNum(endedTs, 0, 4102444800000, 0);
    } else delete o.endedTs;
    if (!['everyone', 'onlyme', 'nobody'].includes(o.voterVis)) {
      o.voterVis = m.anonymous === true ? 'nobody'
        : (m.hideVoters === true ? 'onlyme' : 'everyone');
    }
    o.anonymous = o.voterVis === 'nobody';
    o.hideVoters = o.voterVis !== 'everyone';
  } else {
    delete o.quizCorrect;
    delete o.quizExplanation;
    delete o.endedTs;
  }
  if (m.type === 'event') {
    const cancelledTs = Number(m.cancelledTs);
    if (m.cancelled === true && isFinite(cancelledTs) && cancelledTs > 0) {
      o.cancelledTs = xgQaBoundedNum(cancelledTs, 0, 4102444800000, 0);
    } else delete o.cancelledTs;
  } else delete o.cancelledTs;
  return o;
}

/* ---------- 3. side channels ---------- */
/* MQTT topic suffix <-> Nostr c-tag. Web already subscribes
   messages/meta/presence/typing/profile/reactions/edits/
   deletes/votes/pins/rsvps/checklists; receipts/status/
   privacy/reports were missing, so native ticks, status,
   disappearing-timer and report events never reached web. */
const XG_QA_CHANNELS = {
  messages: 'messages', meta: 'meta', presence: 'presence',
  typing: 'typing', profile: 'profile', reactions: 'reaction',
  edits: 'edit', deletes: 'delete', votes: 'vote', pins: 'pin',
  rsvps: 'rsvp', checklists: 'checklist', receipts: 'receipt',
  status: 'status', privacy: 'privacy', reports: 'reports',
  joinreq: 'joinreq', keybundle: 'keybundle', keydist: 'keydist',
  keyreq: 'keyreq', dmhello: 'dmhello',
};
const XG_QA_NOSTR_TO_MQTT = Object.fromEntries(
  Object.entries(XG_QA_CHANNELS).map(([mqtt, nostr]) => [nostr, mqtt]));
/* These four are E2EE-only on native: a plaintext (v1) event
   on them is never accepted, in any room. Web must apply the
   same rule or it becomes the downgrade path. */
const XG_QA_E2EE_ONLY_CHANNELS = ['receipts', 'status', 'privacy', 'reports'];
function xgQaChannelAccepted(channel, isEncryptedEnvelope) {
  if (!XG_QA_CHANNELS[channel]) return false;
  if (XG_QA_E2EE_ONLY_CHANNELS.includes(channel)) return isEncryptedEnvelope === true;
  return true;
}

function xgQaCleanReceipt(e) {
  if (!e || typeof e !== 'object') return null;
  const kind = e.receipt || e.kind;
  if (!['delivered', 'read', 'played', 'viewonce-opened'].includes(kind)) return null;
  if (!xgQaIsSafeIdKey(e.targetId) || e.targetId.length > 128) return null;
  if (!xgQaIsSafeIdKey(e.byId) || e.byId.length > 128) return null;
  const now = Date.now();
  return {
    kind, receipt: kind, targetId: e.targetId, byId: e.byId,
    byName: xgQaCleanCtl(e.byName, 60).trim() || 'Someone',
    ts: xgQaBoundedNum(e.ts, now - 30 * 86400000, now + 3600000, now),
  };
}
function xgQaCleanStatusEvent(e) {
  if (!e || typeof e !== 'object') return null;
  if (!xgQaIsSafeIdKey(e.statusId) || e.statusId.length > 128) return null;
  if (!xgQaIsSafeIdKey(e.byId) || e.byId.length > 128) return null;
  const now = Date.now();
  if (e.kind === 'status-view') {
    return { kind: 'status-view', statusId: e.statusId, byId: e.byId,
      byName: xgQaCleanCtl(e.byName, 60).trim() || 'Someone',
      ts: xgQaBoundedNum(e.ts, now - 86400000, now + 3600000, now) };
  }
  if (e.kind !== 'status') return null;
  const ts = xgQaBoundedNum(e.ts, now - 86400000, now + 3600000, now);
  const expiresAt = xgQaBoundedNum(e.expiresAt, ts, ts + 25 * 3600000, ts + 86400000);
  if (expiresAt <= now) return null; /* 24h status, already gone */
  const out = {
    kind: 'status', statusId: e.statusId,
    statusKind: e.statusKind === 'image' ? 'image' : 'text',
    text: xgQaCleanCtl(e.text, 700),
    bg: xgQaCleanCtl(e.bg, 32), theme: xgQaCleanCtl(e.theme, 32),
    byId: e.byId, byName: xgQaCleanCtl(e.byName, 60).trim() || 'Someone',
    ts, expiresAt,
  };
  if (typeof e.authorPub === 'string' && /^[0-9a-f]{64}$/.test(e.authorPub)) {
    out.authorPub = e.authorPub;
  }
  const url = xgQaHttpsUrl(e.url, 2048);
  if (url) out.url = url;
  if (typeof e.data === 'string' && e.data.length <= 250000
    && /^data:image\/(jpeg|png|gif|webp);base64,[A-Za-z0-9+/=]+$/.test(e.data)) {
    out.data = e.data;
  }
  for (const [k, max] of [['mediaKey', 44], ['mediaIv', 16], ['mediaTag', 24]]) {
    if (typeof e[k] === 'string' && e[k].length <= max
      && /^[A-Za-z0-9+/=]+$/.test(e[k])) out[k] = e[k];
  }
  const dur = Number(e.durationMs);
  if (isFinite(dur) && dur > 0) out.durationMs = Math.min(Math.floor(dur), 86400000);
  if (typeof e.mediaHash === 'string' && /^[0-9a-f]{64}$/.test(e.mediaHash)) {
    out.mediaHash = e.mediaHash;
  }
  return out;
}
function xgQaCleanPrivacyEvent(e) {
  if (!e || typeof e !== 'object' || e.kind !== 'disappear') return null;
  if (!xgQaIsSafeIdKey(e.byId) || e.byId.length > 128) return null;
  const allowed = [0, 86400000, 604800000, 7776000000];
  if (!allowed.includes(Number(e.ms))) return null;
  return { kind: 'disappear', ms: Number(e.ms), byId: e.byId,
    ts: xgQaBoundedNum(e.ts, 0, 4102444800000, Date.now()) };
}
function xgQaCleanReportEvent(e) {
  if (!e || typeof e !== 'object' || e.kind !== 'report') return null;
  if (!xgQaIsSafeIdKey(e.byId) || e.byId.length > 128) return null;
  const out = {
    kind: 'report',
    reportId: xgQaCleanCtl(e.reportId, 128),
    targetName: xgQaCleanCtl(e.targetName, 60).trim(),
    reason: xgQaCleanCtl(e.reason, 280).trim(),
    details: xgQaCleanCtl(e.details, 1000).trim(),
    snippet: xgQaCleanCtl(e.snippet, 240).trim(),
    byId: e.byId,
    ts: xgQaBoundedNum(e.ts, 0, 4102444800000, Date.now()),
  };
  if (typeof e.targetPub === 'string' && /^[0-9a-f]{64}$/.test(e.targetPub)) {
    out.targetPub = e.targetPub;
  }
  if (xgQaIsSafeIdKey(e.messageId) && e.messageId.length <= 128) {
    out.messageId = e.messageId;
  }
  return out;
}

/* ---------- 4+5. meta / safety / roles preservation ---------- */
const XG_QA_ROLE_RANK = { member: 0, moderator: 1, 'co-admin': 2, owner: 3 };
const XG_QA_PERMS = ['manageRoles', 'manageGroup', 'manageTopics',
  'manageAutomod', 'deleteMessages', 'removeMembers', 'banMembers',
  'approveMembers', 'approveHeld', 'pinMessages', 'mentionAll', 'viewAudit'];
const XG_QA_ROLE_DEFAULT_PERMS = {
  owner: XG_QA_PERMS,
  'co-admin': XG_QA_PERMS,
  moderator: ['deleteMessages', 'approveMembers', 'approveHeld',
    'pinMessages', 'mentionAll', 'viewAudit'],
  member: [],
};
function xgQaCleanRoles(value) {
  const byId = new Map();
  if (Array.isArray(value)) {
    for (const entry of value) {
      if (!entry || typeof entry !== 'object') continue;
      const id = xgQaCleanCtl(entry.id, 128);
      if (!id || !xgQaIsSafeIdKey(id)) continue;
      let role = entry.role;
      if (role === 'coadmin' || role === 'admin') role = 'co-admin';
      if (role === 'mod') role = 'moderator';
      if (!XG_QA_ROLE_RANK.hasOwnProperty(role)) role = 'member';
      const clean = {
        id, role,
        name: xgQaCleanCtl(entry.name, 30).trim() || 'Someone',
      };
      if (Array.isArray(entry.perms)) {
        clean.perms = entry.perms.filter(p => XG_QA_PERMS.includes(p));
      }
      const by = xgQaCleanCtl(entry.by, 128);
      if (by) clean.by = by;
      const at = Number(entry.at);
      if (isFinite(at) && at > 0) clean.at = Math.floor(at);
      const old = byId.get(id);
      if (!old || XG_QA_ROLE_RANK[role] > XG_QA_ROLE_RANK[old.role]) byId.set(id, clean);
    }
  }
  const out = [];
  let ownerSeen = false;
  for (const entry of byId.values()) {
    if (entry.role === 'member') continue;
    if (entry.role === 'owner') {
      if (ownerSeen) { out.push({ ...entry, role: 'co-admin', perms: undefined }); continue; }
      ownerSeen = true;
    }
    out.push(entry);
    if (out.length >= 200) break;
  }
  for (const e of out) if (e.perms === undefined) delete e.perms;
  return out;
}
function xgQaRoleOf(meta, id) {
  const roles = xgQaCleanRoles(meta && meta.roles);
  const hit = roles.find(r => r.id === id);
  if (hit) return hit;
  /* Legacy derivation: first admin = owner, rest co-admins. */
  const admins = Array.isArray(meta && meta.admins) ? meta.admins : [];
  const idx = admins.findIndex(a => a && a.id === id);
  if (idx === 0) return { id, role: 'owner', name: admins[0].name || 'Someone' };
  if (idx > 0) return { id, role: 'co-admin', name: admins[idx].name || 'Someone' };
  return { id, role: 'member', name: '' };
}
function xgQaCan(meta, id, perm) {
  const entry = xgQaRoleOf(meta, id);
  if (entry.role === 'owner') return true;
  if (entry.role === 'member') return false;
  const perms = Array.isArray(entry.perms)
    ? entry.perms : XG_QA_ROLE_DEFAULT_PERMS[entry.role];
  return perms.includes(perm);
}
/* Moderator delete semantics, matching native: author or a
   deleteMessages holder (owner/co-admin/moderator by default)
   within 2 days. A moderator is NOT a full admin: no role/
   safety/group management unless explicitly granted perms,
   and moderators never appear in the legacy admins mirror. */
function xgQaCanDeleteForEveryone(meta, myId, message, nowMs) {
  if (!message || message.deleted) return false;
  const ts = Number(message.ts);
  if (!isFinite(ts) || (nowMs - ts) > 2 * 86400000) return false;
  if (message.fromId === myId) return true;
  return xgQaCan(meta, myId, 'deleteMessages');
}
function xgQaCanModerateMember(meta, actorId, targetId, perm) {
  if (actorId === targetId) return false;
  const actor = xgQaRoleOf(meta, actorId);
  const target = xgQaRoleOf(meta, targetId);
  if (target.role === 'owner') return false;
  return xgQaCan(meta, actorId, perm)
    && XG_QA_ROLE_RANK[actor.role] > XG_QA_ROLE_RANK[target.role];
}

function xgQaCleanDecisionList(list, cap) {
  const byId = new Map();
  if (Array.isArray(list)) {
    for (const e of list) {
      if (!Array.isArray(e) || e.length < 2) continue;
      const id = xgQaCleanCtl(e[0], 128);
      const at = Number(e[1]);
      if (!id || !xgQaIsSafeIdKey(id) || !isFinite(at) || at <= 0) continue;
      const pub = (typeof e[2] === 'string' && /^[0-9a-f]{64}$/.test(e[2])) ? e[2] : '';
      const old = byId.get(id);
      if (!old || at > old.at || (at === old.at && pub && !old.pub)) {
        byId.set(id, { at: Math.floor(at), pub });
      }
    }
  }
  return [...byId.entries()]
    .map(([id, v]) => (v.pub ? [id, v.at, v.pub] : [id, v.at]))
    .sort((a, b) => a[1] - b[1] || (a[0] < b[0] ? -1 : 1))
    .slice(-(cap || 5000));
}
function xgQaCleanAutomod(raw) {
  const v = (raw && typeof raw === 'object' && !Array.isArray(raw)) ? raw : {};
  const intOf = (k, def, lo, hi) => {
    const n = Number(v[k]);
    return isFinite(n) ? Math.max(lo, Math.min(hi, Math.floor(n))) : def;
  };
  return {
    enabled: v.enabled === true,
    maxPerMinute: intOf('maxPerMinute', 0, 0, 120),
    maxLinks: intOf('maxLinks', -1, -1, 50),
    newMemberMinutes: intOf('newMemberMinutes', 0, 0, 10080),
    newMemberLinks: v.newMemberLinks !== false,
    action: v.action === 'block' ? 'block' : 'hold',
  };
}
/* Safety cleaner that PRESERVES fields web does not edit.
   The old cleanGroupSafety rebuilt from defaults and dropped
   removed/banned/automod/grandfathered, so one web admin
   save silently unbanned everyone native had banned. */
function xgQaCleanSafetyPreserving(v, knownCleaner) {
  const base = (v && typeof v === 'object' && !Array.isArray(v))
    ? xgQaPreserveUnknown(v, {}) : {};
  const known = typeof knownCleaner === 'function' ? knownCleaner(v) : {};
  const out = { ...base, ...known };
  out.removed = xgQaCleanDecisionList(v && v.removed, 5000);
  out.banned = xgQaCleanDecisionList(v && v.banned, 5000);
  out.automod = xgQaCleanAutomod(v && v.automod);
  if (v && v.grandfathered && typeof v.grandfathered === 'object'
    && !Array.isArray(v.grandfathered)) {
    const gf = {};
    for (const [k, val] of Object.entries(v.grandfathered).slice(0, 5000)) {
      if (xgQaIsSafeIdKey(k) && k.length <= 128) gf[k] = val === true ? true : Number(val) || 0;
    }
    out.grandfathered = gf;
  }
  return out;
}
/* Deep-preserve unknown JSON fields with hard bounds (key
   count, depth, string size, no prototype keys) so a future
   native field survives web republication without becoming
   an unbounded storage / pollution vector. */
function xgQaPreserveUnknown(value, fallback) {
  const clean = (v, depth) => {
    if (v === null || typeof v === 'boolean') return v;
    if (typeof v === 'number') return isFinite(v) ? v : null;
    if (typeof v === 'string') return v.slice(0, 200000);
    if (depth >= 6) return null;
    if (Array.isArray(v)) return v.slice(0, 5000).map(x => clean(x, depth + 1));
    if (typeof v === 'object') {
      const out = {};
      for (const [k, val] of Object.entries(v).slice(0, 200)) {
        if (!xgQaIsSafeIdKey(k) || k.length > 128) continue;
        out[k] = clean(val, depth + 1);
      }
      return out;
    }
    return null;
  };
  const cleaned = clean(value, 0);
  return cleaned == null ? fallback : cleaned;
}
/* saveMetaLocal/publishMeta merge: stored meta (with every
   unknown/native field) under the fields web is writing.
   roles/rolesTs/rolesBy/audit* are cleaned, never dropped;
   META_VALUE_FIELDS must gain rolesTs:'roles' + auditTs:'audit'
   so their actor proofs verify (native already binds them). */
function xgQaMergeMetaPreserving(storedMeta, patch) {
  const base = (storedMeta && typeof storedMeta === 'object')
    ? xgQaPreserveUnknown(storedMeta, {}) : {};
  const out = { ...base, ...(patch || {}) };
  if ('roles' in out) out.roles = xgQaCleanRoles(out.roles);
  if (out.safety && typeof out.safety === 'object') {
    out.safety = xgQaCleanSafetyPreserving(out.safety, s => s);
  }
  return out;
}

/* ---------- 6. /u/ + /join/ landing ---------- */
/* Share links are path links (x-group.is-a.dev/u/<username>,
   /join/<slug>); the PWA only understood #g=/#d= hashes, so
   both landed on Home. Parse the path at boot BEFORE the
   hash router: /u -> DM invite preview by username lookup,
   /join -> invite landing by slug (GET /api/invite/<slug>).
   Reserved/invalid names return null (Home), never a phantom
   chat. Query/hash forms keep working unchanged. */
function xgQaParseLandingPath(pathname) {
  if (typeof pathname !== 'string') return null;
  const parts = pathname.split('/').filter(Boolean);
  if (parts.length !== 2) return null;
  let value = '';
  try { value = decodeURIComponent(parts[1]); } catch (_) { return null; }
  if (parts[0] === 'u') {
    const username = xgQaCleanUsername(value);
    return username ? { kind: 'user', username } : null;
  }
  if (parts[0] === 'join') {
    const slug = value.toLowerCase();
    if (!/^[a-z0-9](?:[a-z0-9-]{1,38}[a-z0-9])?$/.test(slug)) return null;
    if (['admin', 'api', 'explore', 'join', 'x-group', 'support', 'official']
      .includes(slug)) return null;
    return { kind: 'join', slug };
  }
  return null;
}

/* ---------- 7. signed-proof content builders ---------- */
/* The server now requires these exact contents inside the
   signed kind-1 proof event (tags g=room, c=<channel>).
   Sign with the device key the same way meta-actor proofs
   are signed; created_at in SECONDS, server-adjusted. */
function xgQaRelayAckProofContent(room, pub, deviceId, messageIds, idsHash) {
  return {
    channel: 'relayack',
    content: {
      type: 'relay-ack', room, pub, deviceId,
      /* idsHash = sha256hex(JSON.stringify(sortedUniqueIds)) —
         computed by the caller's existing SHA-256 helper. */
      idsHash,
      ids: [...new Set(messageIds)].sort(),
    },
  };
}
function xgQaPubProofContent(room, pub) {
  return { channel: 'messages', content: { type: 'pub-proof', room, pub } };
}
function xgQaVisibilityProofContent(room, visibility, category, slug, description) {
  return {
    channel: 'explore',
    content: {
      type: 'group-visibility', room, visibility, category,
      slug: slug || null, description: description || '',
    },
  };
}
function xgQaLeaveProofContent(room, pub) {
  return { channel: 'leave', content: { type: 'group-leave', room, pub } };
}

if (typeof module !== 'undefined') {
  module.exports = {
    XG_QA_KEEP_FIELDS, XG_QA_HOSTED_TYPES, XG_QA_MEDIA_TYPES,
    XG_QA_CHANNELS, XG_QA_NOSTR_TO_MQTT, XG_QA_E2EE_ONLY_CHANNELS,
    xgQaCleanUsername, xgQaCleanContact, xgQaCleanChunks,
    xgQaApplyMessageFields, xgQaChannelAccepted,
    xgQaCleanReceipt, xgQaCleanStatusEvent, xgQaCleanPrivacyEvent,
    xgQaCleanReportEvent, xgQaCleanRoles, xgQaRoleOf, xgQaCan,
    xgQaCanDeleteForEveryone, xgQaCanModerateMember,
    xgQaCleanDecisionList, xgQaCleanAutomod,
    xgQaCleanSafetyPreserving, xgQaPreserveUnknown,
    xgQaMergeMetaPreserving, xgQaParseLandingPath,
    xgQaRelayAckProofContent, xgQaPubProofContent,
    xgQaVisibilityProofContent, xgQaLeaveProofContent,
  };
}
