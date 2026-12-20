/* X Group PWA — device-first patch (STAGED, not deployed).
 *
 * Browsers cannot write to the phone gallery like the native
 * app. PWA fallback: media is kept in Cache Storage on the
 * device + a one-tap "Save" (File System Access picker where
 * available, otherwise a normal download). Everything else
 * mirrors native: auto-download defaults ON for photos/audio
 * on Wi-Fi + mobile, ACK-purge of the server relay copy,
 * explore public groups, owner dashboard (metadata only —
 * E2EE content is never readable server-side), EN/HI i18n
 * JSON, 4G/3G adaptive WebP caps, monetization hooks OFF.
 */
'use strict';

const XG_DF_DEFAULTS = {
  saveToGallery: true, // PWA: cache + one-tap save (see above)
  wifi:   { photo: true, audio: true, video: true,  document: false },
  mobile: { photo: true, audio: true, video: false, document: false },
};
const XG_DF_KEY = 'xg-device-first-settings';
const XG_MEDIA_CACHE = 'xg-media-v1';

function xgDfSettings() {
  try {
    const raw = JSON.parse(localStorage.getItem(XG_DF_KEY) || 'null');
    if (!raw) return structuredClone(XG_DF_DEFAULTS);
    return {
      saveToGallery: raw.saveToGallery !== false,
      wifi: { ...XG_DF_DEFAULTS.wifi, ...(raw.wifi || {}) },
      mobile: { ...XG_DF_DEFAULTS.mobile, ...(raw.mobile || {}) },
    };
  } catch { return structuredClone(XG_DF_DEFAULTS); }
}
function xgDfSaveSettings(s) { localStorage.setItem(XG_DF_KEY, JSON.stringify(s)); }

function xgNetworkKind() {
  const c = navigator.connection;
  if (!navigator.onLine) return 'offline';
  if (!c) return 'unknown';
  if (c.type === 'wifi' || c.type === 'ethernet') return 'wifi';
  if (c.type === 'cellular') return 'mobile';
  return 'unknown';
}

/* 4G/3G adaptive WebP caps (mirrors native AdaptiveQuality). */
function xgAdaptiveQuality() {
  const c = navigator.connection || {};
  const mbps = typeof c.downlink === 'number' ? c.downlink : null;
  if (mbps !== null) {
    if (mbps >= 10) return { label: 'Wi-Fi', maxDimension: 1600, maxBytes: 900000, quality: 0.82 };
    if (mbps >= 2)  return { label: '4G',    maxDimension: 1280, maxBytes: 500000, quality: 0.76 };
    if (mbps >= 0.4) return { label: '3G',   maxDimension: 800,  maxBytes: 200000, quality: 0.68 };
    return { label: '2G', maxDimension: 480, maxBytes: 80000, quality: 0.58 };
  }
  const kind = xgNetworkKind();
  if (kind === 'wifi') return { label: 'Wi-Fi', maxDimension: 1600, maxBytes: 900000, quality: 0.82 };
  if (kind === 'mobile' || kind === 'unknown') return { label: '4G', maxDimension: 1280, maxBytes: 500000, quality: 0.76 };
  return { label: '3G', maxDimension: 800, maxBytes: 200000, quality: 0.68 };
}

function xgMediaKind(mime, name) {
  mime = (mime || '').toLowerCase(); name = (name || '').toLowerCase();
  if (mime.startsWith('image/') || /\.(png|jpe?g|gif|webp|bmp|heic)$/.test(name)) return 'photo';
  if (mime.startsWith('audio/') || /\.(mp3|m4a|aac|ogg|opus|wav|amr)$/.test(name)) return 'audio';
  if (mime.startsWith('video/') || /\.(mp4|mov|mkv|webm|3gp)$/.test(name)) return 'video';
  return 'document';
}

function xgShouldAutoDownload(kind) {
  const s = xgDfSettings();
  const net = xgNetworkKind();
  if (net === 'offline') return false;
  return !!(net === 'wifi' ? s.wifi[kind] : s.mobile[kind]);
}

/* WebP compression with a hard byte cap via canvas. */
async function xgCompressPhotoWebP(file) {
  const q = xgAdaptiveQuality();
  const bitmap = await createImageBitmap(file);
  let dim = q.maxDimension;
  for (let round = 0; round < 6; round++) {
    const scale = Math.min(1, dim / Math.max(bitmap.width, bitmap.height));
    const canvas = document.createElement('canvas');
    canvas.width = Math.max(1, Math.round(bitmap.width * scale));
    canvas.height = Math.max(1, Math.round(bitmap.height * scale));
    canvas.getContext('2d').drawImage(bitmap, 0, 0, canvas.width, canvas.height);
    for (const quality of [q.quality, 0.68, 0.58, 0.48, 0.38, 0.28]) {
      if (quality > q.quality) continue;
      const blob = await new Promise(r => canvas.toBlob(r, 'image/webp', quality));
      if (blob && blob.size <= q.maxBytes) return blob;
    }
    dim = Math.round(dim * 0.75);
  }
  return file; // never reject the photo
}

/* PWA gallery fallback: Cache Storage on-device + one-tap save. */
async function xgCacheMedia(messageId, blob, fileName) {
  const cache = await caches.open(XG_MEDIA_CACHE);
  await cache.put(`/__xg_media__/${encodeURIComponent(messageId)}`,
    new Response(blob, { headers: { 'Content-Type': blob.type || 'application/octet-stream',
                                    'X-File-Name': fileName || 'file' } }));
}
async function xgCachedMedia(messageId) {
  const cache = await caches.open(XG_MEDIA_CACHE);
  const res = await cache.match(`/__xg_media__/${encodeURIComponent(messageId)}`);
  return res ? res.blob() : null;
}
async function xgOneTapSave(blob, fileName) {
  if (window.showSaveFilePicker) {
    try {
      const handle = await window.showSaveFilePicker({ suggestedName: fileName });
      const writable = await handle.createWritable();
      await writable.write(blob); await writable.close();
      return true;
    } catch { /* user cancelled / unsupported: fall through */ }
  }
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob);
  a.download = fileName || 'file';
  document.body.appendChild(a); a.click(); a.remove();
  setTimeout(() => URL.revokeObjectURL(a.href), 4000);
  return true;
}

/* ACK: stored on this device -> purge the server relay copy. */
/* Relay ACK (signed proof REQUIRED by the staged server, DM
   and group alike): `proof` is the signed kind-1 event whose
   content binds {type:'relay-ack',room,pub,deviceId,idsHash}
   (idsHash = sha256hex(JSON.stringify(sortedUniqueIds))) with
   tags g=room, c=relayack — build it with
   xgQaRelayAckProofContent() in web/qa-interop/qa-interop.js
   and the device signer. An unsigned ACK answers 403 and the
   relay copy simply lives until its TTL. */
async function xgAckStored(apiBase, room, messageIds, deviceId, pubkey, proof) {
  try {
    const ids = [...new Set(messageIds)].sort().slice(0, 200);
    const res = await fetch(`${apiBase}/relay/ack`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ room, messageIds: ids,
                             deviceId, storedOnDevice: true,
                             ...(pubkey ? { pubkey } : {}),
                             ...(proof ? { proof } : {}) }),
    });
    const body = await res.json().catch(() => ({}));
    return body.purged || 0;
  } catch { return 0; /* TTL backstop still purges */ }
}

/* Explore public groups (private hidden; hooks OFF default). */
async function xgExplore(apiBase, category = 'all', query = '') {
  const params = new URLSearchParams();
  if (category !== 'all') params.set('category', category);
  if (query) params.set('q', query);
  const res = await fetch(`${apiBase}/explore?${params}`);
  const body = await res.json();
  return { groups: (body.groups || []).filter(g => g.visibility === 'public'),
           monetization: body.monetization || { enabled: false, paymentsEnabled: false } };
}
async function xgInvitePreview(apiBase, slug) {
  if (!/^[a-z0-9](?:[a-z0-9-]{1,38}[a-z0-9])?$/.test(slug)) return null;
  const res = await fetch(`${apiBase}/invite/${encodeURIComponent(slug)}`);
  if (!res.ok) return null;
  return (await res.json()).group || null;
}

/* Owner dashboard (metadata only; token in memory only). */
async function xgOwnerLogin(apiBase, password) {
  const res = await fetch(`${apiBase}/admin/login`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ password }),
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.token) throw new Error(body.message || 'Owner sign-in failed.');
  return body.token;
}
async function xgOwnerStats(apiBase, token) {
  const res = await fetch(`${apiBase}/admin/stats`,
    { headers: { Authorization: `Bearer ${token}` } });
  if (!res.ok) throw new Error('Could not load owner stats.');
  return res.json();
}
async function xgOwnerAction(apiBase, token, action, payload = {}) {
  const res = await fetch(`${apiBase}/admin/action`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}` },
    body: JSON.stringify({ action, ...payload }),
  });
  const body = await res.json().catch(() => ({}));
  if (!res.ok) throw new Error(body.message || 'Admin action failed.');
  return body;
}

/* Extensible i18n: assets/i18n/<locale>.json, EN fallback. */
const XG_LOCALES = ['en', 'hi'];
async function xgLoadI18n(locale) {
  const lang = XG_LOCALES.includes(locale) ? locale : 'en';
  const load = async l => (await (await fetch(`assets/i18n/${l}.json`)).json());
  const [strings, fallback] = await Promise.all([load(lang), lang === 'en' ? {} : load('en')]);
  return (key, vars = {}) => {
    let text = strings[key] || fallback[key] || key;
    for (const [k, v] of Object.entries(vars)) text = text.replaceAll(`{${k}}`, v);
    return text;
  };
}

if (typeof module !== 'undefined') {
  module.exports = { XG_DF_DEFAULTS, xgMediaKind, xgAdaptiveQuality };
}
