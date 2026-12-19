# Web/PWA device-first patch (staged locally, not deployed)

Copy `device-first.js` into the web app and `en.json`/`hi.json`
to `assets/i18n/`, then wire: storage settings (auto-download
per network/type + save toggle), media receive (Cache Storage
+ one-tap save fallback — browsers cannot write the gallery),
ACK after storing, explore/invite preview, owner dashboard.
Bump the service-worker cache on deploy. See
`docs/DEVICE-FIRST.md`. Nothing here is live.
