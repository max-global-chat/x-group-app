// X Group web (PWA) phase-4 mirror — STAGED, NOT DEPLOYED.
// Pure helpers mirroring lib/data/hardening.dart so web and
// native render spoiler/checklist/digest/search identically.
// Integration: paste into index.html's script (or load as a
// module), then wire renderers per INTEGRATION.md. No network,
// no storage, no message content leaves the device.
'use strict';

function xgParseSpoilers(body) {
  const out = [];
  let rest = String(body || '');
  for (;;) {
    const open = rest.indexOf('||');
    if (open < 0) break;
    const close = rest.indexOf('||', open + 2);
    if (close < 0 || close === open + 2) break;
    if (open > 0) out.push({ text: rest.slice(0, open), spoiler: false });
    out.push({ text: rest.slice(open + 2, close), spoiler: true });
    rest = rest.slice(close + 2);
  }
  if (rest) out.push({ text: rest, spoiler: false });
  return out.length ? out : [{ text: String(body || ''), spoiler: false }];
}

function xgSpoilerSafeText(body) {
  return xgParseSpoilers(body)
    .map((s) => (s.spoiler ? '▓▓▓ spoiler' : s.text))
    .join('');
}

function xgParseChecklist(body) {
  const lines = String(body || '').split('\n').filter((l) => l.trim());
  if (!lines.length) return null;
  const re = /^\s*[-*]\s*\[([ xX])\]\s+(.+)$/;
  const items = [];
  for (const line of lines) {
    const m = re.exec(line);
    if (!m) continue;
    let text = m[2].trim();
    let assignee = null;
    const am = /\s@([a-z0-9_]{3,30})\s*$/.exec(text);
    if (am) { assignee = am[1]; text = text.slice(0, am.index).trim(); }
    if (text) items.push({ text: text.slice(0, 200), done: m[1].toLowerCase() === 'x', assignee });
  }
  if (!items.length || items.length * 2 < lines.length) return null;
  return items.slice(0, 50);
}

function xgForwardGuard(m) {
  if (!m || m.deleted) return { allowed: false, reason: 'Message was deleted.' };
  if (m.locked) return { allowed: false, reason: 'Locked messages cannot be forwarded.' };
  if (m.expiresAt) return { allowed: false, reason: 'Disappearing messages cannot be forwarded.' };
  if (m.poll) return { allowed: false, reason: 'Polls cannot be forwarded — create a new poll instead.' };
  return { allowed: true, reason: '' };
}

function xgParseSmartQuery(raw) {
  const q = { terms: [], from: null, hasMedia: false, hasLink: false,
    hasPoll: false, pinnedOnly: false, starredOnly: false,
    beforeMs: null, afterMs: null };
  for (const tok of String(raw || '').trim().split(/\s+/)) {
    if (!tok) continue;
    const lower = tok.toLowerCase();
    if (lower.startsWith('from:') && tok.length > 5) q.from = tok.slice(5).replace('@', '').toLowerCase();
    else if (lower === 'has:media' || lower === 'has:file') q.hasMedia = true;
    else if (lower === 'has:link') q.hasLink = true;
    else if (lower === 'has:poll') q.hasPoll = true;
    else if (lower === 'is:pinned') q.pinnedOnly = true;
    else if (lower === 'is:starred') q.starredOnly = true;
    else if (lower.startsWith('before:')) q.beforeMs = Date.parse(tok.slice(7)) || q.beforeMs;
    else if (lower.startsWith('after:')) q.afterMs = Date.parse(tok.slice(6)) || q.afterMs;
    else q.terms.push(lower);
  }
  return q;
}

function xgMediaUrlAllowed(url) {
  if (!url || url.length > 2048) return false;
  let u;
  try { u = new URL(url); } catch (_) { return false; }
  if (u.protocol !== 'https:' || u.username || u.password) return false;
  const host = u.hostname.toLowerCase();
  if (!host || host === 'localhost' || host.endsWith('.localhost')) return false;
  if (host.endsWith('.local') || host.endsWith('.internal')) return false;
  if (/^\d{1,3}(\.\d{1,3}){3}$/.test(host) || host.includes(':')) return false;
  return host.includes('.');
}

// Low-RAM (web): navigator.deviceMemory is Chromium-only; absent
// means "unknown" -> stay normal rather than degrade silently.
function xgLowRamSuggested() {
  const mem = navigator.deviceMemory;
  return typeof mem === 'number' && mem <= 2;
}

if (typeof module !== 'undefined') {
  module.exports = { xgParseSpoilers, xgSpoilerSafeText, xgParseChecklist,
    xgForwardGuard, xgParseSmartQuery, xgMediaUrlAllowed };
}
