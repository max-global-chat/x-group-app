# Stickers, contact cards, events (native)

All three ride the existing Signal E2EE envelope + durable outbox.
Nothing new is stored on any server; sticker files and cards live
on the user's phone (SQLite + app storage).

## Wire protocol (inner object, before Signal encryption)

### Sticker — web-native shape
`{v:1, type:'sticker', stickerId, fileName:'sticker.webp',
fileType:'image/webp', fileSize, data:'data:image/webp;base64,…',
text:'🧩 Sticker', …}`

Stickers are made on-device: center-crop square, 512px, white
outline (alpha dilation for transparent sources, rounded white
frame for photos), WebP-compressed to ≤80 KB so the data URL stays
under the web sticker cap (120k chars) and the web app renders it
as a sticker, not a photo. Inbound sticker data over 130k chars is
dropped (message kept as a labelled placeholder).

Library: `stickers` table + files in app-documents/stickers/.
Tabs Recent (last used) / Favourites / My stickers. Create from a
photo, import a pack (.zip of PNG/JPG/WebP/GIF, ≤60 images, ≤25 MB
zip, bounded inflate, entry names never used as paths) or loose
images. Long-press a received sticker → Add to favourites.

### Contact card — text fallback + payload
`{v:1, type:'text', text:'👤 Name (@user · CODE)',
contact:{name, username?, code?, pubkey?, country?}, …}`

The web sanitizer drops unknown message types, so a
`type:'contact'` message would vanish on web. This shape shows the
readable fallback on web and the tappable card on native. Tap
opens the DM directly when a pubkey is present, else resolves by
exact @username/code people-search. Pick from X Group people
search, share my own card, or type name + @username/code manually.

Optional web follow-up (separate commit, not done here): teach
`sanitizeMessage` to keep a validated `contact` object and render
a card; native already interoperates either way.

### Event — web-native shape + RSVP side channel
Message: `{v:1, type:'event', title (≤100), when (ms epoch),
location (≤200), description (≤500), cancelled:false,
text:'📅 Title', …}` — exactly the web event shape, so web renders
the card with RSVP buttons.

RSVP side-event on MQTT `<room>/rsvps` / Nostr `c=rsvp`
(Signal-encrypted like votes): `{kind:'rsvp', v:1, id:'r_…',
eventId, response:'going'|'maybe'|'notgoing', remove, byId,
byName, ts}`. Tap same response again removes it. Cancel:
`{kind:'event-cancel', …}` creator-only. Creator edits ride the
existing `edits` channel with title/when/location/description
(not 15-minute limited), matching web `applyEdit`. RSVP validity
uses the RSVP's own ts against cancel/start (web rules); RSVPs
for a not-yet-loaded event are stored and tally on arrival.

Add to calendar: Android `ACTION_INSERT` calendar intent via
`dev.xgroup.app/calendar` method channel (no permission; the
calendar app confirms), `.ics` import fallback elsewhere.

## Storage (DB v8)
- `messages.sticker`, `messages.contact_json`, `messages.event_json`
- `stickers(id, path, pack, favorite, created_at, last_used_at,
  use_count, source)`
- `event_rsvps(chat_id, event_id, by_id, by_name, response, ts)`
  bounded to 5,000 per event.
- Delete-for-everyone tombstones scrub card payloads.

## Honest limits
- No background removal / cloud AI: outline is geometric, a photo
  sticker keeps its square photo inside a white frame.
- Animated stickers: first frame only (GIF import flattens).
- Contact cards are claims, not proof: a typed card can name
  anyone; pubkey cards open that identity's DM, and safety numbers
  remain the verification path.
- Event time is an instant shown in each viewer's timezone.
- RSVP integrity is honest-users (same as web/votes): identity is
  per-device, a modified client can RSVP under another byId in a
  non-E2EE room; E2EE rooms reject plaintext side-events.
