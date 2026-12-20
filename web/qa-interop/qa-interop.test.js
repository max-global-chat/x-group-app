/* Node tests: node web/qa-interop/qa-interop.test.js */
'use strict';
const assert = require('node:assert');
const q = require('./qa-interop.js');
let n = 0;
const ok = (cond, msg) => { assert.ok(cond, msg); n++; };

/* hosted media url survives for every kind, https only */
for (const type of ['image', 'video', 'audio', 'file', 'hosted-image', 'hosted-audio', 'hosted-file']) {
  const o = q.xgQaApplyMessageFields({ type }, { type, url: 'https://cdn.example.com/x.bin' });
  ok(o.url === 'https://cdn.example.com/x.bin', type + ' url kept');
  ok(o.hosted === true, type + ' hosted');
}
ok(q.xgQaApplyMessageFields({ type: 'image' }, { type: 'image', url: 'http://cdn.example.com/x' }).url === '', 'http dropped');
ok(q.xgQaApplyMessageFields({ type: 'image' }, { type: 'image', url: 'https://127.0.0.1/x' }).url === '', 'ip dropped');
ok(q.xgQaApplyMessageFields({ type: 'text' }, { type: 'text', url: 'https://cdn.example.com/x' }).url === '', 'text url dropped');
ok(q.xgQaApplyMessageFields({ type: 'hosted-image' }, { type: 'hosted-image', url: 'https://a.b/c' }).type === 'image', 'hosted-image normalizes');

/* username / contact caps */
ok(q.xgQaApplyMessageFields({ type: 'text' }, { type: 'text', username: '@Sahil1' }).username === 'sahil1', 'username cleaned');
ok(!('username' in q.xgQaApplyMessageFields({ type: 'text' }, { type: 'text', username: 'no!' })), 'bad username dropped');
const contact = q.xgQaApplyMessageFields({ type: 'text', text: '' },
  { type: 'contact', contact: { name: 'Asha', username: '@asha_1', code: 'ab12', country: 'in', pubkey: 'a'.repeat(64) } });
ok(contact.type === 'text' && contact.contact.code === 'AB12' && contact.text.includes('Asha'), 'contact normalized');
ok(q.xgQaCleanContact({ name: '' }) === null, 'nameless contact dropped');

/* chunk manifest */
const manifest = { v: 1, fileSize: 10, chunkSize: 4, chunks: [0, 1, 2].map(i => ({
  i, size: i === 2 ? 2 : 4, url: 'https://cdn.example.com/' + i,
  k: 'A'.repeat(43) + '=', iv: 'A'.repeat(16), tag: 'A'.repeat(24), hash: 'b'.repeat(64) })) };
ok(q.xgQaCleanChunks(manifest).chunks.length === 3, 'manifest ok');
const badManifest = JSON.parse(JSON.stringify(manifest));
badManifest.chunks[1].size = 3;
ok(q.xgQaCleanChunks(badManifest) === null, 'bad chunk size rejected');
const badOrder = JSON.parse(JSON.stringify(manifest));
badOrder.chunks.reverse();
ok(q.xgQaCleanChunks(badOrder) === null, 'bad chunk order rejected');

/* quiz fields */
const quiz = q.xgQaApplyMessageFields(
  { type: 'poll', options: ['a', 'b'], allowMultiple: true },
  { type: 'poll', quizCorrect: 1, quizExplanation: 'because', ended: true, endedTs: 123 });
ok(quiz.quizCorrect === 1 && quiz.allowMultiple === false && quiz.endedTs === 123, 'quiz kept');
const badQuiz = q.xgQaApplyMessageFields({ type: 'poll', options: ['a', 'b'] },
  { type: 'poll', quizCorrect: 5 });
ok(!('quizCorrect' in badQuiz), 'out-of-range quizCorrect dropped');

/* channels: E2EE-only rule + mapping */
ok(q.XG_QA_CHANNELS.receipts === 'receipt' && q.XG_QA_NOSTR_TO_MQTT.receipt === 'receipts', 'receipt mapping');
ok(q.XG_QA_CHANNELS.checklists === 'checklist', 'checklist mapping (already web)');
ok(!q.xgQaChannelAccepted('receipts', false), 'plaintext receipt rejected');
ok(q.xgQaChannelAccepted('receipts', true), 'encrypted receipt accepted');
ok(!q.xgQaChannelAccepted('nope', true), 'unknown channel rejected');
ok(q.xgQaCleanReceipt({ kind: 'read', targetId: 'm1', byId: 'u1' }).receipt === 'read', 'receipt cleaned');
ok(q.xgQaCleanReceipt({ kind: 'bogus', targetId: 'm1', byId: 'u1' }) === null, 'bogus receipt dropped');
ok(q.xgQaCleanStatusEvent({ kind: 'status', statusId: 's1', byId: 'u1', text: 'hi', ts: Date.now() }).text === 'hi', 'status cleaned');
ok(q.xgQaCleanStatusEvent({ kind: 'status', statusId: 's1', byId: 'u1', ts: Date.now() - 90000000, expiresAt: Date.now() - 1000 }) === null, 'expired status dropped');
ok(q.xgQaCleanPrivacyEvent({ kind: 'disappear', ms: 86400000, byId: 'u1' }).ms === 86400000, 'privacy cleaned');
ok(q.xgQaCleanPrivacyEvent({ kind: 'disappear', ms: 123, byId: 'u1' }) === null, 'bad disappear ms dropped');
ok(q.xgQaCleanReportEvent({ kind: 'report', byId: 'u1', reason: 'spam' }).reason === 'spam', 'report cleaned');

/* meta/safety preservation */
const meta = q.xgQaMergeMetaPreserving(
  { name: 'G', roles: [{ id: 'mod1', name: 'Mod', role: 'moderator' }],
    safety: { removed: [['x', 5]], banned: [['y', 6, 'c'.repeat(64)]],
      automod: { enabled: true, maxPerMinute: 999 }, grandfathered: { z: true },
      futureField: { a: 1 } },
    futureMeta: [1, 2] },
  { name: 'G2' });
ok(meta.name === 'G2' && meta.futureMeta.length === 2, 'unknown meta preserved');
ok(meta.safety.banned.length === 1 && meta.safety.removed.length === 1, 'removed/banned preserved');
ok(meta.safety.automod.enabled && meta.safety.automod.maxPerMinute === 120, 'automod capped');
ok(meta.safety.futureField.a === 1 && meta.safety.grandfathered.z === true, 'unknown safety preserved');
const polluted = q.xgQaPreserveUnknown(JSON.parse('{"__proto__":{"x":1},"a":2}'), {});
ok(!Object.prototype.hasOwnProperty.call(polluted, '__proto__') && polluted.a === 2 && !({}).x, 'no prototype pollution');

/* roles + moderator semantics */
const roleMeta = { admins: [{ id: 'own', name: 'O' }],
  roles: [{ id: 'own', name: 'O', role: 'owner' },
    { id: 'mod', name: 'M', role: 'moderator' },
    { id: 'own2', name: 'P', role: 'owner' }] };
ok(q.xgQaRoleOf(roleMeta, 'own2').role === 'co-admin', 'second owner demoted');
ok(q.xgQaCan(roleMeta, 'mod', 'deleteMessages'), 'moderator can delete');
ok(!q.xgQaCan(roleMeta, 'mod', 'manageRoles'), 'moderator cannot manage roles');
ok(!q.xgQaCan(roleMeta, 'mod', 'banMembers'), 'moderator cannot ban by default');
ok(q.xgQaCanDeleteForEveryone(roleMeta, 'mod', { fromId: 'other', ts: Date.now() }, Date.now()), 'moderator delete-for-everyone');
ok(!q.xgQaCanDeleteForEveryone(roleMeta, 'mod', { fromId: 'other', ts: Date.now() - 3 * 86400000 }, Date.now()), 'delete window enforced');
ok(!q.xgQaCanModerateMember(roleMeta, 'own', 'own', 'removeMembers'), 'no self-moderate');
ok(!q.xgQaCanModerateMember({ roles: [{ id: 'a', name: 'A', role: 'co-admin' }, { id: 'o', name: 'O', role: 'owner' }] }, 'a', 'o', 'banMembers'), 'owner untouchable');

/* landing paths */
ok(q.xgQaParseLandingPath('/u/@Sahil1').username === 'sahil1', '/u/ parsed');
ok(q.xgQaParseLandingPath('/join/cricket-fans').slug === 'cricket-fans', '/join/ parsed');
ok(q.xgQaParseLandingPath('/join/admin') === null, 'reserved slug rejected');
ok(q.xgQaParseLandingPath('/u/ab') === null, 'short username rejected');
ok(q.xgQaParseLandingPath('/join/a/b') === null, 'extra segment rejected');
ok(q.xgQaParseLandingPath('/') === null, 'home is home');

/* proof contents */
const ack = q.xgQaRelayAckProofContent('gc-x', 'p'.repeat(64), 'dev1', ['b', 'a', 'a'], 'h');
ok(ack.channel === 'relayack' && ack.content.ids.join(',') === 'a,b', 'ack proof sorted ids');

console.log('qa-interop: ' + n + ' assertions passed');
