# No locked/pending messages + notifications (23 Dec 2026)

## Research findings
- Signal/WhatsApp avoid visible key-wait by pre-published prekey bundles + server offline queue; sender key distribution is pairwise-encrypted to members; a message the device cannot decrypt is never shown as a locked bubble to end users in normal flow.
- FCM: high-priority data-only wakes briefly and displays nothing by itself; if the process is killed (vivo/Funtouch autostart/battery) or the handler is slow, nothing appears, and repeated non-visible high-priority pushes get deprioritised. A generic notification payload is displayed by Android even when the app process is dead. Force-stop blocks all FCM until manual reopen — no code fix.
- Group add: WhatsApp admins add contacts directly (with privacy setting); Signal uses invite links. X Group has no phone/contacts and mandatory discoverability, so silent direct-add by search would let strangers force-join anyone into groups (spam/abuse, key distribution to non-consenting people). Invite-by-search with one-tap Join is the safe equivalent.

## Fixes in v1.3.9
1. Invisible-until-readable (native + web): undecryptable rows are stored for heal but excluded from chat list, home preview, unread/badge and search. Notification says only "New message". On heal the real message appears and counts unread once. No "Locked"/"Receiving…" wording anywhere user-visible.
2. Server-ack-required publish (native + web): a message is only "sent" when the server leg confirms — that leg stores the envelope and fires FCM/Web push. First-ack-wins MQTT/Nostr previously could mark sent while the wake never fired.
3. FCM generic notification floor (server fcm.php): payload now carries notification {X Group / New message} + data {room,mid} on channel messages_v2, HIGH priority, per-room tag/collapse. Android displays it even if vivo killed the process; tap opens exact chat and pulls/decrypts. No content/sender leaves device. Muted rooms excluded server-side.
4. Login: no-account ID receives/notifies normally (login not required). Explicit Logout still stops alerts (privacy on shared phone) — deliberate exception.

## Monitor / stability plan
- Daily: server health + auth health; FCM wake log recipients/sent/dead/queued; wake queue depth; push job failures.
- Weekly: fresh-user + existing-user DM/group first-contact both directions; closed-app DM+group notify on vivo (autostart on/off); invite-by-search join end-state (member count changes); 5,000 cap boundary; poison event; >100 pending heal.
- Per release: targeted sync/heal/notification/logout suites + full CI; verify APK signer; phone proof before claiming.
- Watch: lockedCount diagnostics should trend to 0 within minutes; any row >24h = investigate key distribution.

## Phone proof needed (vivo S2)
Install v1.3.9, open once, allow notifications + battery unrestricted + autostart, close fully (do not force-stop). Parent sends DM + group message from web: expect generic "New message" notification closed, tap opens exact chat readable, no locked/receiving row, read clears and never re-notifies. Join "X Group Test 23Dec" invite and confirm member count.
