# Phase 6 — Business/Creator Tools + Help center (Worker E)

Branch `feat/p6-tools` from main `2141952`. Entry: Settings >
**Business & creator tools** and Settings > **Help & feedback**.

## What shipped

- **Tools hub** (`lib/features/tools/tools_screen.dart`): business
  profile, catalog, orders, payments, greeting message, away
  message, quick replies (`/shortcut`, tap to copy), customer
  lists (named, member names/@usernames).
- **Business profile** (`business_profile_screen.dart`): name,
  category, description, address, contact email, per-weekday
  hours (closed days, overnight close), website + Instagram /
  Facebook / YouTube / X + up to 10 custom links, share-as-text.
- **UPI QR — display only**: validated UPI ID rendered as a QR
  (`upi://pay?pa=…&pn=…&cu=INR`, no amount baked in) plus copy /
  share. The app never launches the URI, charges, confirms or
  guarantees a payment; copy tells payers to check the name in
  their own UPI app.
- **Catalog / listings** (`catalog_screen.dart`): local CRUD,
  price in ₹ (or "ask for price"), link, SKU, hide/show in shared
  catalog, share one listing or the whole catalog as text.
- **Orders & payments** (`orders_screen.dart`): manual notebook
  records only. `BusinessToolsPolicy.paymentsEnabled` is hard
  `false`; the Payments tab shows a disabled "Collect payment
  online (unavailable)" button and states no gateway is connected
  and no money moves through X Group. Order status flow
  pending → confirmed → delivered / cancelled; payment records
  cash / UPI-received-by-you / bank / other, received vs pending,
  with manual totals.
- **Help center** (`lib/features/help/help_screen.dart`,
  `lib/data/help_center.dart`): searchable FAQ (existing, +3
  entries: business tools, payments, reporting), bug report,
  feedback (tagged `[Feedback]`, same ticket route), report a
  channel/group/user (reason list, real ticket via
  `/support/bug-report` or an honest "not sent yet" local record),
  offline privacy policy, terms of use, app info (version, facts,
  open-source licences incl. libsignal AGPL-3.0).

## Persistence

No schema bump (avoids clashing with parallel Phase 6 workers):
one JSON blob in the existing `settings` table —
`p6_business_tools_v1` for tools, `p6_help_reports_v1` for the
report log. Reads are tolerant (corrupt/partial JSON falls back
field-by-field), lists are capped (50 quick replies/lists, 200
catalog items, 500 orders/payment records, 10 links). Nothing
leaves the phone except explicit share-sheet text and help
tickets the user sends.

## Honest limits (stated in-app, no fake success)

- Greeting/away messages are saved and copyable; **automatic
  sending is not switched on** (needs a chat-engine hook with
  loop/spam guards) — the UI says so.
- Customer lists are organisation only; **broadcast sending is
  not enabled** (no unsolicited messages) — the UI says so.
- Catalog/orders have **no online checkout**; customers message
  the owner and pay outside X Group.
- Channel/group/user reports reach the server only once the
  staged support endpoint is deployed; until then the app keeps
  the local record and says it has not been sent yet.

## Tests

`test/p6_tools_test.dart` — 23 tests: money format/parse, URL
sanitising (javascript:/data: rejected), UPI validation/payload,
profile validation/hours/share text, away logic, quick-reply and
list parsing, catalog visibility + manual totals, persistence
round-trip + corrupt-blob fallback + caps, help content/report
log/FAQ, and widget tests (hub, add listing + quick reply,
disabled payments button, legal/app-info screens).
