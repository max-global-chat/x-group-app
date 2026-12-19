# Scale: groups up to 100,000 members

The product cap is **100,000 members per group** (DMs unaffected),
superseding the old 5,000 cap. Existing members are never locked
out; the cap blocks new joins/adds/invites, with an "almost full"
warning from 90,000.

This document is deliberately honest about the difference between
*the cap* and *what the current free stack can actually carry*.
The code changes in this branch remove every place where a client
did O(members) work on a hot path or O(members²) work anywhere,
so the app itself does not fall over as a group grows. The shared
infrastructure (free Hostinger shared hosting, public Nostr
relays, public MQTT brokers, FCM/web-push fanout from PHP) will
saturate **far below** 100,000 simultaneously-active members.
That is a hosting/transport ceiling, not a client bug, and no
client change fixes it. Numbers below are order-of-magnitude.

## What changed

### Native (this branch)

- `lib/data/scale_policy.dart` — one place for the cap and every
  scale number (roster/message page sizes, key-distribution
  batch, presence tiers, rotation coalescing, rate limits).
- Roster: Group info loads **one indexed SQL page** (60) at a
  time via `membersPage`, virtualised with `ListView.builder`,
  lazy-loads further pages, and searches name/@username/code in
  SQL. Me + admins are pinned on page one. The full roster is
  never materialised in the UI. DB v8 adds `first_seen` plus
  indexes on `members_seen(chat_id, lower(name), member_id)`,
  `(chat_id, last_seen)`, `(chat_id, pubkey)`,
  `messages(chat_id, created_at)`, `join_requests(chat_id, ts)`,
  `signal_room_members(room, last_seen)`, and backfills
  `members_seen` from historical message senders once.
- Counts are `COUNT(*)` queries, not list lengths. Meta edits,
  actor-proof binding and delete-proof binding are single-row
  lookups (they previously loaded the whole roster per apply).
- Sender-key distribution is **batched (250), most-recently-active
  first**, via an indexed anti-join for "who does not hold this
  distribution yet". Background batches continue at ~250/s.
  Members inactive for 30+ days are not chased; they pull lazily
  with a key request when they return. The full-history archive
  is served per member on bundle/key-request, not blasted to the
  roster on every rotation. Encrypt previously looped every
  known member with a DB query each, per message.
- Join-triggered rotation coalesces by group size (5s small →
  1h at 100k). Every member rotating on every join is the
  classic O(n²) storm. (Full-history archive sharing already
  lets a newcomer read pre-join messages by design, so a longer
  coalesce window costs no secrecy the product claims.)
- Key-request answers are globally rate-limited (120/min per
  device, DMs exempt) on top of the per-peer debounce, so one
  phone cannot be turned into a key server by a join storm.
- Presence publish interval grows with group size (60s → 30min
  at 100k) with deterministic per-device jitter; presence ingest
  is sampled at 20/s and write-throttled per member. Any online
  count in a mega-group is approximate by design.
- Approval mode: explicit approve/decline lists ride in group
  meta, so they are capped at 2,000/500 entries **at any group
  size**. Members who were already in when approval was switched
  on are grandfathered by epoch (`approveSince` vs first-seen /
  local join time), never enumerated into meta — 100k ids would
  make every meta publish megabytes. Small groups (≤2,000 seen)
  still enumerate, preserving exact legacy behaviour. Pending
  join requests load one page (100) for admins.
- Message history loads the **latest** page and pages backwards
  by cursor (it previously loaded the oldest 200).
- Join screen shows the reported-full state at 100,000
  (advisory, like web: a stale/forged count must not lock
  people out; the server enforces for server-routed sends).

### Web (`index.html`, copy in `~/workspace/wt-web-scale`, not deployed)

Same policy: cap 100,000 / almost-full 90,000, EN+HI copy,
member-count clamps, invite/picker full checks, explicit
decisions capped at 2,000 with epoch grandfathering, presence
tiers, batched active-first `distributeBatch`, size-scaled join
rotation coalescing. One honest difference: the web seen-member
set is bounded by localStorage, so it is capped at 20,000 ids
(~400 KB/room); counting beyond that rides the monotonic,
proof-guarded meta `memberCount`. Native SQLite has no such
bound. The web member list UI still renders from the seen set —
virtualising it like native is follow-up work.

### Server (PHP copy in `~/workspace/wt-web-scale/tools/server-api`, not deployed)

`XG_GROUP_MEMBER_CAP = 100000`; the distinct-sender check stops
counting at the cap (`GROUP BY … LIMIT`) and only runs for a
sender new to the room. Nothing else about fanout changes —
see ceilings below.

## Honest ceilings of the current free stack

Assume a 100,000-member group where even 1% are active daily.

- **Sender keys (the hard one).** Signal Sender Keys distribute
  pairwise: one sender rotating eagerly to everyone is 100,000
  pairwise-encrypted distribution messages (roughly 100–300 MB
  of envelope traffic) *per sender*. If everyone rotates on the
  24h epoch, that is O(n²) — ~10¹⁰ distributions a day. This
  branch makes distribution lazy/active-first and coalesces
  join rotations, which bounds real cost to O(active) per
  sender, but a genuinely busy 100k group still needs a
  tree-based group key agreement (MLS/TreeKEM, O(log n) per
  membership change) or a server-mediated key service. That is
  a protocol migration, not a tuning knob. Practical comfort
  zone for pairwise sender keys with lazy distribution:
  thousands of members, tens of thousands if mostly lurkers.
- **Presence.** At 100k members heartbeating every 30 minutes,
  each client receives ~55 heartbeats/s (sampled to 20/s on
  ingest) and the broker/relays must deliver each heartbeat to
  every subscriber: ~5.5M deliveries/s aggregate. Public MQTT
  brokers and Nostr relays will rate-limit or drop this long
  before. Presence in mega-groups should become sampled/
  aggregated server-side ("≈N online") or off.
- **Message fanout / push.** One message in a 100k group is
  100,000 push sends if everyone is subscribed. Immediate
  fanout handles ≤200 recipients in-request; the cron drains
  500 jobs/minute but each job's recipient list is unbounded,
  and FCM high-priority quota will downgrade bulk wake-ups.
  A single PHP process on shared hosting cannot fan out to
  100k devices per message. Phase 2: FCM topic messaging (one
  send per message, at the cost of per-user preview/mute
  nuance), or a real fanout service/queue.
- **Server poll/backfill.** Clients poll `GET /messages` in
  pages of 100 (≤10 pages per sync round). 100k clients polling
  once a minute is ~1,700 requests/s against shared hosting —
  not viable. Mega-groups need push-driven sync (wake, then
  pull only what's new) and/or a websocket fanout tier.
- **Server storage.** Per-room trim keeps 200,000 envelopes and
  rows expire after ~30 days. 100k members sending 2 messages
  a day each produces 200,000 envelopes/day: the retained
  history window collapses to about a day, and new-member
  full-history backfill becomes "recent history". The
  distinct-sender cap query also scans the room's sender index
  for each new sender; phase 2 is a `room_senders` table
  maintained on insert.
- **Relays/MQTT.** Public relays cap event size, rate and
  subscription fanout per connection; retained meta with a
  2,000-entry approval list is already ~180 KB. Approval-mode
  mega-groups need decision *events* (paginated, server/relay
  stored) instead of a list in meta — phase 2.
- **Admins.** Admin list is capped at 50 (meta-resident).
  Moderating 100k members with 50 admins and no server roster
  (search is over members this device has seen) is a product
  limit to state, not hide. A server roster API (paginated,
  searchable) is phase 2; it also changes the privacy model
  (today there is no server roster), so it needs a product
  decision, not just code.
- **Local storage.** A 100k roster in SQLite with indexes is
  tens of MB per mega-group on the phone. Acceptable, but
  storage dashboard numbers will show it.

Realistic reading: **100,000 is the cap; a few thousand active
members is comfortable; tens of thousands of mostly-lurking
members is plausible; 100,000 active members needs MLS +
topic push + a fanout tier + paid hosting.** Anyone promising
otherwise on free shared hosting is guessing.

## Rollout order (mixed fleet)

1. **Server first** — until the PHP cap is raised, new senders
   past 5,000 distinct senders get `403 room_full` on the
   server leg (relays/MQTT still carry them).
2. **Web + native** — old clients clamp `memberCount` at 5,000
   and show/refuse "full" at 5,000, so a group growing past
   5,000 needs updated clients to join/add; existing members
   on old clients keep working.
3. Approval-mode groups: old clients do not understand epoch
   grandfathering; enabling approval in a >2,000-member group
   before clients update can strand pre-existing members on
   old builds in "waiting". Small groups enumerate as before.

## Tests

`test/scale_test.dart`: policy tiers/jitter/sampler/rate
limiter, approval epoch + decision-list cap, a simulated
100,000-row roster (paginated pages at start/middle/end,
name/@username/code search, LIKE-wildcard escaping, service
page with pinned self, full detection) and message-history
paging. Measured on this machine: 3 roster pages over 100k
rows in ~20 ms after a ~6.9 s fixture insert.

## DM GIF + sticker/message-action parity (superseding add-on)

No calls (out of scope, unchanged). Checked native vs web:

| Feature | Web | Native after this branch |
|---|---|---|
| GIF send | File picked from device, sent as-is (`type:'image'`, `fileType:'image/gif'`), animates; no GIF search picker (every API needs a key) | Attach → GIF picker; bypasses photo compression (animation preserved); renders animated with a GIF badge; inbound `type:'image'`+gif and `type:'gif'` both file as GIF. Works in DMs and groups. No search picker, same keyless reason |
| Stickers | Built-in 8-sticker SVG pack, id-only messages; user stickers from photos (data) | Same 8 ids/names (`lib/data/stickers.dart`), attach → Sticker grid, instant send in DM/group, large render; inbound web stickers render; user-sticker data messages file/render as media. Making user stickers natively is not yet ported |
| Reply | Quote reply | Yes (incl. sticker/GIF via reply bar) |
| Edit | Own text, time-boxed | Own text only, 15 min; stickers/media not editable |
| Delete | For me / for everyone (admin, window) | Same |
| Forward | Picker, `forwardOf {id,fromName,count}`, many-times at ≥5, poll fresh | Added: picker over chats, same `forwardOf` wire shape, count increments, original attribution, ≥5 label, poll forwards fresh, on-device media/GIF forwards byte-identical, deleted/locked/not-downloaded refused |
| Star | Personal star | Yes |
| Multi-pin | Max 3/chat (`PIN_MAX=3`) | Max 3/chat on send; pinned bar shows count + View all sheet with unpin |
| Reactions | Emoji reactions, toggle | 6-emoji row + chips, toggle; any-emoji picker not ported |

`test/parity_test.dart` covers pack ids, sticker/GIF/forwardOf
wire round-trips, DM sticker send, forward chain counting, and
star/reaction/multi-pin(3)/edit/delete-forward refusal.
