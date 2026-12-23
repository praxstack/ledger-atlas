# 0013 — The local portal becomes a read-only phone and iPad view on home Wi-Fi

Status: accepted 2026-12-23 (Prax chose "Phone/iPad view of my ledger" in the project thread).

## Context

Release one shipped a loopback-only portal: `127.0.0.1`, a token in the query string,
and a JSON page with two counts. Nobody could use it from another device, and the
Next.js demo that once stood in for a web app was removed in #208 (ADR 0012 keeps the
app native). Prax works from a phone and an iPad and wants to read his ledger there.

Options weighed:

| Option | Reach | Cost | Data leaves the home network |
| --- | --- | --- | --- |
| Keep loopback only | this Mac | none | no |
| **Read-only view on home Wi-Fi** | phone and iPad on the same network, while the Mac is awake | none | no |
| Hosted web app with sync | anywhere | hosting, accounts, a sync protocol, and a server holding financial data | yes |
| Native iOS app | anywhere the ledger syncs | $99/yr Apple Developer Program (ruled out, zero spend) | depends on sync |

## Decision

The Mac app's portal grows into a read-only web view of the open ledger:

- Pages: Overview (net worth, this month, spending, budgets, recent entries, accounts),
  Entries (one month at a time, by account, with search) and Insights (cash flow,
  categories, six-month trend, budgets). Every figure comes from the same models the
  Mac screens use, and Hide amounts on the Mac masks the phone too.
- Two scopes, picked on the Mac: **This Mac only** (binds to `127.0.0.1`) and
  **Phone & iPad on this Wi-Fi** (binds to the Mac's own private IPv4 address:
  10/8, 172.16/12 or 192.168/16, Wi-Fi or Ethernet first). It never binds to every
  address, and it drops connections from anything but loopback and private addresses.
- Pairing: the Mac shows a QR code and link carrying a 256-bit one-time-per-run key.
  Opening it sets an `HttpOnly; SameSite=Strict` session cookie and redirects, so the
  key leaves the address bar. Keys and sessions compare in constant time, at most 8
  sessions live at once, and all of them end when the view stops.
- HTTP rules: GET and HEAD only (405 otherwise), the Host header must name the address
  the view serves (421 otherwise, which also stops DNS rebinding), no JavaScript, and
  strict headers (CSP `default-src 'none'`, no-store, no-referrer, frame-ancestors
  none, nosniff).
- It stops when Ledger Atlas locks, when a different ledger opens, when the Mac sleeps,
  after 15 minutes with no visits, or when the user presses Stop.

The pure parts (routes, pages, HTML, the HTTP gate, address rules) live in the
Foundation-only `LedgerWeb` target so they are tested on Linux; the socket, the page
builder and the Mac screen live in `LedgerAtlasMacUI`.

## Consequences

- The view is plain HTTP on the home network. Anyone on the same Wi-Fi can see the
  traffic and, with the pairing link, open the view. The Mac screen says so, and the
  scope "This Mac only" stays available. TLS would need a certificate the phone trusts,
  which a self-signed one cannot give without a profile install; revisit if the view
  ever leaves the home network.
- The Mac must be awake and the app open with the view on.
- Browser ledger editing stays excluded: the view has no form that changes anything
  and refuses every non-read method.
- macOS asks for Local Network permission the first time (NSLocalNetworkUsageDescription).
- This supersedes the loopback-only rule in CONTEXT.md, SPEC.md and D-11 of the v2
  completion spec.
