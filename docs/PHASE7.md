# Phase 7 polish (v1.2.1+14)

- Group Members: Add members to contacts (select members; contacts permission requested only on tap; Android batch insert of name/@username/code/profile link via MethodChannel; denied/unavailable falls back to .vcf export/share; duplicates possible, UI warns). View member changes history from local member_changes + audit (existing, now subtitled with count).
- Chats: Enter is send toggle moved into Chats settings; composer software Enter (send action) and hardware Enter (Focus key handler, Shift+Enter = newline) both honour it.
- Storage & data: Proxy toggle + host/port dialog, off by default. Real HTTP proxy via HttpOverrides for Dart HTTP/WebSocket (API/media/Nostr); raw MQTT cannot use HTTP proxy and stays direct fallback — stated in UI. Cloud storage off by default; on = encrypted identity/account backup auto-sync only, chats/media remain device-first, server temporary relay. Legacy auto-backup users migrate to cloud-on.
- Account: Business Platform link opens the same ToolsScreen as the bottom Tools tab (Settings duplicate tile removed; single screen, embedded in tab). Subscriptions optional section, off by default, no plans/checkout/charges.
- Languages: English, Hindi, Marathi, Gujarati, Tamil, Bangla, Telugu, Kannada, Malayalam, Punjabi, Urdu. JSON assets in assets/i18n/<code>.json with identical core keys; core screens use them, long-tail falls back to English/Hindi (stated in picker). System locale honoured when supported.
- Rules preserved: no calls/WebRTC, strict 5,000 cap, device-first storage, free auth.

Phone-proof still needed: contacts permission/insert, proxy on restricted network, language rendering, Tools tab.
