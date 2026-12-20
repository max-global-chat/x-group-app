# Updates tab — Channels + Events (Phase 6)

## What shipped (client)

- **Updates tab** replaces the Status tab: horizontal status row
  (My status + authors, unviewed ring), a **privacy lock** next to
  "Status" that opens the existing audience picker and saves the
  choice for new status updates, a Channels section
  (create/follow/open, unread badges, empty/loading/error states),
  and an Events entry with upcoming / not-responded counts.
- **Channels**: create (name + description), follow by invite
  link/code, feed, post (owner/admins/moderators), share/copy link,
  mute, unfollow. Empty, loading, checking, full, banned/removed
  and unauthorized (follower) states are all explicit; no dead
  buttons.
- **Events screen**: All / Upcoming / Not responded filters,
  create (title, chat, date/time, location, description), RSVP
  Going/Maybe/Not going (tap again clears), counts + responder
  names, cancel own event. Past/cancelled/left/full/banned states
  block RSVP with a reason instead of a silent no-op.

## Honest architecture (no new server)

A channel is an **announcement-only E2EE group room** (`gc-…`)
whose signed meta carries `channel:true` (actor-proof bound like
roles/safety; one-way, admin-tier only — a member cannot forge
it, and older clients simply see an announcement group).

- Posts are ordinary Signal-encrypted group messages: existing
  MQTT/Nostr/server-backfill transport, sender-key distribution
  and durable outbox apply unchanged. Nothing is plaintext.
- Announcement gate is enforced three times: composer hidden for
  followers, `postToChannel` + group send-gate refuse, and ingest
  automod blocks non-privileged messages. The feed additionally
  filters to privileged authors, so follower spam from a modified
  client never renders as a post.
- **Cap: 5,000 followers** — the strict group cap, unchanged.
  Existing followers are never locked out; new follows stop at
  "This channel is full". Follower count is the group's declared
  member count (honest-users, same as the group cap).
- Channels are hidden from the Chats list and from status
  audiences; follows persist locally (`channel_follows`, capped
  at 500 channels per phone; posts capped at 4,000 chars).

## Gaps / not claimed

- **No public channel directory/discovery yet** on the free
  stack: following is by invite link/code only, and the UI says
  so. A directory would need a server listing (staged work:
  reuse the Explore public-groups endpoint with a channel flag —
  not deployed, not claimed live).
- No channel reactions/comments/polls UI, no post editing, no
  view counts (would need server counters; follower privacy
  argues against faking them).
- Follower count is declared, not a server roster — same honest
  limit as group member counts.
- Events are chat-card events (existing E2EE card + `rsvps`
  side-event transport). No standalone/public events, no
  reminders beyond existing message reminders.
- An older client republishing group meta drops the unknown
  `channel` flag from retained meta (announcement-only still
  holds); new followers then stay in the honest "checking"
  state until an updated admin republishes meta.
- Not phone-proven: needs the usual closed-app / two-phone test
  (create on phone A, follow link on phone B, post, closed-app
  notification) before claiming live behaviour.
