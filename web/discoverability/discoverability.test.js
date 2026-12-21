/* Node tests: node web/discoverability/discoverability.test.js */
'use strict';
const assert = require('node:assert');
const d = require('./discoverability.js');
let n = 0;
const ok = (cond, msg) => { assert.ok(cond, msg); n++; };

/* disclaimer: mandatory, no hide option, search-only, photo != ID */
for (const lang of ['en', 'hi']) {
  const c = d.xgDiscoverabilityCopy(lang);
  ok(c.title && c.body && c.searchHint && c.searchTooShort, lang + ' copy complete');
}
ok(d.xgDiscoverabilityCopy('xx') === d.XG_DISCOVERABILITY_COPY.en, 'unknown lang falls back to en');
ok(/no option to hide/i.test(d.XG_DISCOVERABILITY_COPY.en.body), 'en says no hide option');
ok(/never shown in a public list/i.test(d.XG_DISCOVERABILITY_COPY.en.body), 'en says no public list');
ok(/delete your account/i.test(d.XG_DISCOVERABILITY_COPY.en.body), 'en names account deletion as removal');

/* search gate: min 3, search-only */
ok(d.xgPeopleSearchQuery('') === '', 'empty query not sent');
ok(d.xgPeopleSearchQuery('sa') === '', '2-char query not sent');
ok(d.xgPeopleSearchQuery('@sa') === '', '@ + 2 chars not sent');
ok(d.xgPeopleSearchQuery('sah') === 'sah', '3-char query sent');
ok(d.xgPeopleSearchQuery('@sahil1') === '@sahil1', '@username query sent');
ok(d.xgPeopleSearchQuery('  Sahil   Kumar ') === 'Sahil Kumar', 'whitespace collapsed');
ok(d.xgPeopleSearchQuery('x'.repeat(31)) === '', 'over-long query not sent');
ok(d.xgPeopleSearchPath('sa') === '', 'no path below minimum');
ok(d.xgPeopleSearchPath('@sahil1') === '/people/search?q=%40sahil1', 'search path encoded');

/* results: capped at 10, ID fields survive photo restriction */
const many = Array.from({ length: 25 }, (_, i) => ({
  pubkey: String(i).padStart(64, 'a').slice(0, 64).replace(/[^0-9a-f]/g, 'b'),
  name: 'Person ' + i, username: 'person' + i, code: 'AB12', country: 'in',
}));
ok(d.xgCleanPeopleResults(many).length === 10, 'results capped at 10');
ok(d.xgCleanPeopleResults(null).length === 0, 'non-array results empty');
const one = d.xgCleanPeopleResults([{
  pubkey: 'a'.repeat(64), name: 'Sahil', username: 'sahil1',
  code: 'S0EF', country: 'in', photo: null,
}])[0];
ok(one.username === 'sahil1' && one.code === 'S0EF' && one.name === 'Sahil',
  'ID visible without photo');
ok(d.xgCleanPeopleResults([{ pubkey: 'nope', name: 'X' }]).length === 0,
  'bad pubkey dropped');

/* mandatory publish: legacy opt-out flag migrated, always publish */
ok(d.xgMigrateFindableFlag('0') === '1', "legacy '0' migrated to publish");
ok(d.xgMigrateFindableFlag(null) === '1', 'missing flag defaults to publish');
const profile = { code: 'S0EF', pubkey: 'a'.repeat(64), name: ' Sahil ', country: 'in' };
ok(d.xgShouldPublishDirectory(profile) === true, 'valid profile publishes');
ok(d.xgShouldPublishDirectory({ code: 'x', pubkey: 'a'.repeat(64) }) === false,
  'invalid code does not publish');
const proofContent = d.xgDirectoryProofContent(profile);
ok(proofContent.channel === 'directory'
  && proofContent.content.type === 'directory'
  && proofContent.content.code === 'S0EF'
  && proofContent.content.pubkey === profile.pubkey
  && proofContent.content.name === 'Sahil', 'proof content binds code/pubkey/name');
const body = d.xgDirectoryPublishBody(profile, { id: 'x' });
ok(body.code === 'S0EF' && body.country === 'IN' && body.name === 'Sahil'
  && !('findable' in body), 'publish body canonical, no findable flag');
ok(d.xgDirectoryPublishBody(profile, null) === null, 'no proof, no publish body');

/* no unpublish path */
const refusal = d.xgDirectoryUnpublish();
ok(refusal.ok === false && refusal.error === 'directory_mandatory',
  'unpublish refused as directory_mandatory');

console.log('discoverability: ' + n + ' assertions passed');
