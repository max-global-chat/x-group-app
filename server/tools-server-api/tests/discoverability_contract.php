<?php
/* Mandatory-discoverability contract tests for api.php.
   api.php is a dispatch script (includes + routing on load),
   so these are source-contract assertions over the staged
   file: they pin the policy invariants that must not regress
   (no opt-out, no list endpoint, search bounds, anti-
   enumeration buckets) without a DB or network.
   Run: php server/tools-server-api/tests/discoverability_contract.php
   Exit code 0 = all pass. */
error_reporting(E_ALL);
$src = file_get_contents(dirname(__DIR__) . '/api.php');
if ($src === false) { echo "FAIL: cannot read api.php\n"; exit(1); }

$fail = 0;
function check($name, $cond) {
    global $fail;
    if (!$cond) { $fail++; echo "FAIL: $name\n"; }
    else { echo "ok: $name\n"; }
}
function has($needle) { global $src; return strpos($src, $needle) !== false; }
function lacks($needle) { global $src; return strpos($src, $needle) === false; }

/* Search bounds: min 3, cap 10, defined once as constants. */
check('min query is 3', has("define('XG_PEOPLE_SEARCH_MIN', 3)"));
check('result cap is 10', has("define('XG_PEOPLE_SEARCH_CAP', 10)"));
check('short query answers empty list',
    has('$bareLen < XG_PEOPLE_SEARCH_MIN'));
check('cap enforced on output', has('count($out) >= XG_PEOPLE_SEARCH_CAP'));

/* No list endpoint: explicit guard, no list route strings. */
check('people non-search guard 404s',
    has("\$seg(0) === 'people' && !(\$method === 'GET' && \$seg(1) === 'search'"));
check('directory sub-path guard 404s',
    has("\$seg(0) === 'directory' && \$seg(1) !== null"));
check('no people/list route', lacks("'people/list'") && lacks('"people/list"'));
check('no directory/list route', lacks("'directory/list'") && lacks('"directory/list"'));

/* All users searchable: directory name/code + every active
   username by prefix, including no-directory-row identities. */
check('directory name contains search', has("d.name LIKE ? ESCAPE '!'"));
check('exact code only (no code-prefix LIKE)',
    has('d.code = ?') && lacks('d.code LIKE'));
check('username prefix over usernames table',
    has("u.username LIKE ? ESCAPE '!'") && has("u.held_until IS NULL AND u.username LIKE"));
check('username half left-joins directory (row optional)',
    has('LEFT JOIN directory d ON d.pubkey = u.pubkey'));
check('no opt-in-only people search copy left',
    lacks('directory-listed people only') && lacks('ONLY ever returns directory-listed'));

/* Anti-enumeration rate buckets: IP, hour, same-query,
   2-char prefix walk, minimum-length broad queries. */
check('per-IP minute bucket 30', has("'people:search:ip:' . \$ip, 30, 60"));
check('per-IP hour bucket 200', has("'people:search:hour:' . \$ip, 200, 3600"));
check('per IP+query bucket', has("'people:search:q:' . \$ip . ':' . hash('sha256', \$norm), 10, 60"));
check('per IP+prefix bucket', has("'people:search:p2:' . \$ip . ':' . hash('sha256', \$prefix2), 20, 60"));
check('minimum-length bucket', has("'people:search:min:' . \$ip, 12, 60"));
check('exact-code lookup tightened to 30/min',
    has("'directory:get:ip:' . xg_client_ip(), 30, 60"));

/* No opt-out: DELETE rejected, findable:false rejected,
   account deletion is the removal path. */
check('DELETE directory rejects directory_mandatory',
    has("xg_error(403, 'directory_mandatory'"));
check('DELETE handler deletes no directory row',
    substr_count($src, 'DELETE FROM directory WHERE pubkey = ?') === 2);
    /* the two remaining deletes: code-move inside publish,
       and account deletion — never the DELETE route */
check('findable:false publish rejected',
    has("\$body['findable'] === false") && has("\$body['profile']['findable'] === false"));
check('account deletion removes directory row',
    has('Mandatory discoverability ends only here'));

/* Mandatory publish works on shipped clients: native shape
   accepted alongside canonical, proof still bound. */
check('native profile{} shape normalized',
    has("isset(\$body['profile']) && is_array(\$body['profile'])"));
check('native directory-publish proof accepted',
    has("\$proofAction === 'directory-publish'"));
check('directory-remove proof cannot publish',
    has("\$proofContent['action'] !== 'directory-publish'"));

if ($fail > 0) { echo "$fail FAILURES\n"; exit(1); }
echo "discoverability contract: all passed\n";
