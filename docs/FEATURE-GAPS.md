# X Group — Feature-Gap Research & Implementation

Researched 20 Dec 2026 against current WhatsApp / Telegram /
Signal feature sets, compared with the native app inventory at
`main` 932bde1 (E2EE groups/DMs, polls, voice, reactions,
reply/edit/star/pin-message, presence/typing, Hindi, account
recovery, group info, encrypted media, disappearing timers,
Saved messages, group invite QR, chat export).

Hard rules applied to every candidate: free, E2EE-compatible,
chat-only, no ads, no cloud AI, no payments, no calls/WebRTC.
(Superseding instruction 20 Dec: 24h Status/Stories with
privacy is now requested and shipped below; strict 5,000 cap.)
Original rule text: no ads/status/Stories was replaced for
status only — ads/cloud-AI/payments/calls stay rejected.
nothing that needs message content on a server. Features owned
by parallel workers (UI redesign, stickers/GIF, scale,
notifications) were deliberately not touched.

## What shipped in this branch (feat/feature-gaps)

| # | Feature | Where | Why it wins |
|---|---------|-------|-------------|
| 1 | **Scheduled messages** (1 min – 1 year ahead; WhatsApp caps at 14 days) | Long-press Send, or Attach → Schedule message; banner in chat lists/cancels queue | The queue lives **only on your phone** in SQLite and sends through the normal Signal-E2EE path when due. No server ever holds your unsent words. Honest limit: if the phone is off at the due time it sends on next open — stated in-app, not hidden. |
| 2 | **Pin chats, archive, custom folders, filter chips** (All/Unread/Groups/DMs/Favorites/Archived + your folders) | Home chips; long-press any chat | Telegram/Signal/WhatsApp-Lists organization, but folder names and archive state **never leave the device** (cloud messengers sync them). Sync/group-meta rebuilds can never silently unpin/unarchive (guarded in `upsertChat`, tested). |
| 3 | **Message search with filters** (All / Media & files / Links / Starred) | Search → Messages tab | Search runs over **this phone's decrypted history only** — the query itself never leaves the device. Cloud search (Telegram) and server-assisted search cannot offer that. Locked/deleted messages excluded; LIKE wildcards escaped. |
| 4 | **Multi-select forward** to multiple chats at once | Long-press message → Select / Forward | Re-sends through each target chat's own encrypted path. Media on the phone is re-encrypted fresh; media not downloaded forwards as caption/filename text — media keys never leak out of the original chat. Polls/locked/deleted are not forwardable. |
| 5 | **Status / Stories, 24h, audience privacy** | Home → Status; compose text+colour, audience = contacts / groups / both / only me | Shared **only** with people you already chat with, as a Signal-encrypted side event into those rooms. No public feed, no server copy, hard 24h expiry validated on receipt (over-24h/expired/oversized rejected) and swept on read. |
| 6 | **On-device translation EN↔Hindi** | Long-press message → Translate | Bundled dictionary/phrase table: instant, offline, plaintext never leaves the phone (cloud translation would break E2EE). Unknown words pass through and coverage is stated honestly. |
| 7 | **Ghost mode** | Settings → Privacy → Ghost mode | Publishes **no** presence/typing/profile pings (the old hide-online toggle was cosmetic — presence still went out; now actually suppressed in sync), and reciprocally hides others' online/typing. |
| 8 | **Quiz polls** (multi/anonymous/timer already existed) | Create poll → Quiz mode | Correct answer + explanation, single-answer enforced, reveal after voting or poll end; additive wire fields, older clients see a normal poll. |
| 9 | **Strict 5,000-member cap** | Join, admin approval, meta arrival | Full group: invite stops working, non-members land in a 'full' state with a clear banner, approvals refused; existing members never locked out; memberCount clamped at 5,000 in meta merge/mutation. |
| 10 | **Remind me about this message** (1 h / 3 h / tomorrow / next week) | Long-press message → Remind me | Due reminders land in Saved messages + a local notification. Stored only on-device; if the app was closed it fires on next open. No server push of message content, ever. |

DB migration v7 → v8 (idempotent column adds + two new local
tables), 30 s on-device ticker + on-open catch-up, claim-then-send
so a crash cannot double-send a scheduled message.

## Research table — adopt / reject

| Feature (who has it) | Verdict | Reason |
|---|---|---|
| Scheduled messages (Telegram long-standing; WhatsApp rolling out Nov 2026, 10 min–14 days; Signal Note-to-Self reminders) | **Adopted** | Highest-value everyday gap; on-device queue is *more* private than server-held scheduling and free. |
| Chat folders / lists / filters (Telegram folders; WhatsApp Lists All/Unread/Favorites/Groups; Signal chat folders) | **Adopted** | Pure local organization; zero server/E2EE cost. |
| Pin chats (Signal raised cap 4 → 10 in 2026), archive (all three) | **Adopted** | Expected basics; local-only state. |
| Message search + type filters (Telegram chat/date/file-type filters) | **Adopted** | We only had people search. Local decrypted search is a privacy differentiator. |
| Multi-select / multi-target forward (all three) | **Adopted** | Basic expectation; E2EE-safe re-send design above. |
| Message reminders (Telegram scheduled-in-Saved; Signal scheduled Note-to-Self notifications) | **Adopted** | Same on-device queue machinery as scheduling; high daily value. |
| View-once media (Signal/WhatsApp) | Deferred | Needs envelope/media-flag protocol work shared with the web client + screenshot-honesty UX; do it as its own slice, not rushed here. |
| Topics/threads in groups (Telegram) | Deferred | Protocol-level (room-per-topic vs in-room threading) + scale worker overlap; big design decision. |
| Broadcast lists (WhatsApp) | Deferred | Easy client-side fan-out, but spam/abuse surface needs rate limits + recipient controls first. |
| On-device message translation (WhatsApp Sep 2025, incl. Hindi) | **Adopted (dictionary)** | Superseding priority. Bundled EN↔HI dictionary now; small on-device model can replace the table later behind the same API. |
| Voice-note transcripts (WhatsApp/Telegram Premium) | Deferred | On-device speech models are heavy; cloud transcription breaks E2EE. |
| Spoiler text (Signal), text formatting (WhatsApp) | Later | Cheap and fun; formatting needs a shared markdown subset with web. Good next small slice. |
| Profile QR (WhatsApp/Telegram) | Later | Group invite QR exists; personal QR is trivial once profile-link format is frozen. |
| Status/Stories 24h (WhatsApp/Signal/Telegram) | **Adopted** | Superseding instruction: requested with privacy — audience-scoped, E2EE, 24h hard expiry, no public feed. |
| Calls / voice chats / WebRTC, Channels, ads, AI summaries/writing help/agents, payments, premium tiers, chat lock | **Rejected** | Standing user rules: chat-only, free, no calls/WebRTC, no ads, no cloud AI (breaks E2EE), no payments, no chat lock. |
| Cloud sync of folders/search/history (Telegram model) | **Rejected** | Contradicts the WhatsApp-style on-device storage promise; server is delivery/backfill only. |

Sources (Dec 2026): WhatsApp 2025/2026 roundups and scheduled-message
rollout reports (techdows.com, jotme.io, techtrox.com,
analyticsinsight.net); Telegram folders/scheduled/Saved-Messages
guides (pcnmobile.com, onlytg.com, hubgram.pro); Signal 2026
review + pinned-messages support (aboutsignal.com,
support.signal.org). Full URLs in the worker report.

## Why download X Group instead of staying on WhatsApp?

WhatsApp is adding these same features — but inside an ad-funded,
phone-number, Meta-account ecosystem that is bolting on AI agents,
channels, subscriptions and status ads. X Group's pitch after this
slice is concrete, not slogans:

- **No phone number, no required account.** A unique @username +
  4-char code; optional recovery account only if you want it.
- **Your organization is yours.** Folders, archive, pins, search
  queries, scheduled messages and reminders never leave your
  phone — in cloud messengers they sync to servers.
- **Scheduling without surrender.** A message you schedule for
  next month sits encrypted-at-rest on your device, not on a
  company's server; we tell you honestly it sends on next open
  if the phone was off.
- **Search that can't be subpoenaed.** Message search runs over
  your own decrypted history on-device; there is no server index
  of your conversations.
- **Free, unlimited, no ads, no AI reading your
  chats** — groups up to 5,000, polls, voice, reactions,
  disappearing messages, Hindi, and chats stored on your phone
  until *you* delete them.

- **Status without a feed.** Your 24h status goes only to the
  contacts/groups you pick, encrypted — nobody else can browse
  it, and there is no server archive of it.
- **Ghost mode.** Go fully invisible — no online, no typing —
  something WhatsApp still does not truly offer.
- **Translation that stays home.** Hindi↔English on the phone;
  your words are never sent to a translation server.

## Honest limits

- Scheduled messages/reminders fire while the app process runs
  or on next open (30 s ticker + bootstrap catch-up). A powered-off
  phone cannot send — that is the price of never holding plaintext
  on a server, and the UI says so.
- Scheduled media is not supported yet (text only); forward covers
  media. Folders/pins/archive do not sync across devices (by design).
- Status is text+colour in this slice (photo status next);
  delivery rides MQTT/relay side events, so a contact who is
  offline for the whole 24h simply never sees it — by design.
- Translation is a dictionary, not a language model: everyday
  chat vocabulary, unknown words unchanged.
- The 5,000 cap is app-enforced (honest clients); a modified
  client could ignore it, as with the earlier cap design.
- Message search covers history present on this phone; locked
  messages join search once their key arrives and they decrypt.
