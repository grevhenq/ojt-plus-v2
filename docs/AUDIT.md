# OJT+ Starter — Code Audit Report

**Scope:** `index.html` (266 lines, 42 KB), `schema.sql` (163 lines), `README.md` from `OJT_plus_starter.zip`.
**Method:** I read every file line by line, then checked them against the OJT+ 2.0 requirements and the code-review rule packs (universal + JavaScript). Each finding gives its location as `file:line` in the starter.
**Outcome:** Every finding below is fixed in OJT+ 2.0. The last column says where.

---

## Verdict

**Block.** The starter is a single-browser prototype. Its PINs are public, it has no server, and the database schema does not work: RLS is on but there are no policies, so every query is denied. Nothing in it could safely hold real personal logs or money.

---

## Critical — security, privacy, financial integrity, data loss

| # | Finding | Where | Why it matters | Fixed in 2.0 |
|---|---|---|---|---|
| C1 | **Raw PINs hardcoded in the page** (`USERS=[{name:"Alex",pin:"1234"},…]`) and repeated in the README. | `index.html:152`, `README.md:8-12` | Anyone who opens View Source can sign in as anyone. | PINs exist only as a bcrypt hash and a peppered HMAC lookup in the database. They are checked in the `pin-auth` Edge Function. `index.html` holds no credentials. |
| C2 | **Authentication runs only in the browser.** `login()` compares PINs in JavaScript. | `index.html:168` | Anyone can bypass it from DevTools (`currentUser=USERS[1]`). | A server-side check issues a real Supabase session, and each request is re-checked against `user_sessions` through RLS. |
| C3 | **Every user's private logs and reports live in one shared `localStorage` blob.** `db.logs` holds every user's accomplishments. | `index.html:156-157` | Anyone on that device can read everyone's private logs (`localStorage.ojtplus_demo_v1`). | Logs and reports sit in Postgres behind owner-only RLS. Nothing private is cached in the browser. |
| C4 | **"Immutable" payments can be changed.** Confirmation flips `p.status` in `localStorage`. | `index.html:249` | Any user can edit amounts or statuses in DevTools. | Payments change only through RPCs. A trigger blocks every UPDATE and DELETE on confirmed rows and blocks changes to core fields in any state. Corrections go through `payment_adjustments`. |
| C5 | **Floating-point money.** `Math.round(Number(x)*100)/100`, sums with `+` on floats, splits stored as floats. | `index.html:176,236,247` | Totals drift (0.1+0.2) and balances fail to reconcile. | Money is integer centavos (`bigint`) everywhere: database, RPCs and JavaScript. A deferred constraint trigger checks that splits add up to the total. |
| C6 | **No balances at all.** The ledger lists expenses but never computes who owes whom. Payments are not linked to debts. | `index.html:201-205` | It can't do the core job of a shared finance tracker. | `group_balances()` gives paid, owed, sent, received, adjustments and net. The UI adds suggested settlements. |
| C7 | **Anyone can record an expense as paid by someone else, even from guest mode.** The `addExpenseBtn` works without a PIN, and "Paid by" is free choice. | `index.html:230,258` | People can inflate or invent debts. | `create_expense` requires a session and records `created_by`. Every member included gets a notification. Voiding is limited to the creator, the payer or an admin, needs a reason, and is audited. |
| C8 | **Schema has RLS but no policies, and `confirm_payment` is `SECURITY DEFINER` with the default `EXECUTE` grant to `PUBLIC`.** | `schema.sql:127-152` | Nothing works, and if PostgREST exposes the function, anyone can confirm any payment by passing a fake `p_recipient_id`. | Full RLS policies. Every function revokes `PUBLIC`/`anon`. User RPCs get the caller from the session, never from a parameter. `svc_*` functions are granted only to `service_role`. |
| C9 | **Immutable-payment trigger only checks `old.status='CONFIRMED'`.** PENDING rows can have their amount, sender or recipient changed, and any row can go back from CONFIRMED by deleting it while it is still PENDING. | `schema.sql:110-122` | The recipient could confirm a different amount from the one the sender recorded. | `ojt_private.guard_payment()` freezes the core fields in every state, allows only legal status changes, and rejects every DELETE. |
| C10 | **Receipt "upload" only saves the file name.** | `index.html:234-236` | Receipts are not actually stored. | Private Storage buckets with folder-scoped RLS and short-lived signed URLs. Type and size are checked on the client and enforced by the bucket. |
| C11 | **Personal calendar leaked descriptions into a shared function.** `renderCalendar` gets every user's logs and filters by `currentUser?.id` in the browser. | `index.html:189-191` | The data is still in memory for every user. | The shared calendar uses `group_calendar()`, which returns attendance only: date, name and no content. |

## High — core features that don't work

| # | Finding | Where | Fixed in 2.0 |
|---|---|---|---|
| H1 | No backend persistence. Data is lost when browser data is cleared and never syncs between devices. | `index.html:156` | Supabase Postgres and RPCs. |
| H2 | Required hours are hardcoded at 300. No admin can change them. | `index.html:156,194` | Admin settings, with a per-user override. |
| H3 | No admin role or admin interface. | — | Admin console for users, PINs, settings, templates, sessions and audit log. |
| H4 | Editing a log silently overwrites history: no revisions and no status. | `index.html:222` | DRAFT → SUBMITTED → CORRECTED workflow. A correction needs a reason and saves the old version to `ojt_log_revisions`. |
| H5 | Break validation is wrong. A break outside the shift, or a break end before its start, wraps to about 24 h with `+1440` and can produce nonsense hours. Overtime is typed in by hand and not checked. | `index.html:220-222` | One rule set, `compute_shift`, in both SQL and JS: the break must fall inside the shift, overnight shifts are supported, overtime and credited hours are computed. Tests check SQL and JS against each other. |
| H6 | Duplicate check runs only on create. Editing a log's date onto an existing date is allowed. | `index.html:222` | The server checks for overlap across shifts, including overnight shifts from the day before. |
| H7 | The weekly report is a raw dump with "[Enter agency/office]" placeholders. No AI, no templates, and "PDF" is `window.print()` of a `<pre>` block. | `index.html:250,261` | Template-driven report builder, an AI endpoint with fabrication guards, a deterministic fallback, a real PDF export (jsPDF), print layout, and a report archive with edit and regenerate. |
| H8 | Payments have no dispute path, the sender can't cancel, and there are no notifications. | `index.html:249` | Confirm, dispute and cancel; adjustments and reversals that need the other party's approval; in-app notifications. |
| H9 | Only equal or payer-only splits. | `index.html:231` | Equal, custom amount, percentage (largest-remainder rounding) and individual splits, with a live preview that matches the server. |
| H10 | `dateISO()` uses `toISOString()`, which is UTC. Before 8:00 AM in Manila, "today" is still yesterday. | `index.html:160` | All dates are computed as local dates, and the server's "today" uses the configured timezone (Asia/Manila). |

## Medium — UX and secondary features

| # | Finding | Where | Fixed in 2.0 |
|---|---|---|---|
| M1 | "Shared Finance" was a third top-level page, against the two-page design. | `index.html:67-71` | Two destinations: Dashboard and My Page. Finance is a tab inside My Page, and the group summary is on the Dashboard. |
| M2 | Inline `onclick="editLog('${l.id}')"` handlers mixed with listeners. | `index.html:198-204` | One delegated `data-action` router. |
| M3 | A global `keydown` listener logs in on Enter even when the PIN screen is hidden. Typed digits are ignored while focus is in a field. | `index.html:263` | Scoped keypad handler. |
| M4 | `toast()` timers stack, so a second toast is cut short. | `index.html:163` | Toast queue with an ARIA live region. |
| M5 | Modal has no focus trap, no Esc to close, no `role="dialog"`, and no scroll lock. | `index.html:27,143` | Accessible sheet/dialog with focus management, Esc, and drag-to-dismiss on mobile. |
| M6 | No loading, empty or error states for network work. | — | Skeletons, empty states, inline errors, retry. |
| M7 | `printReport` uses `document.write` to put the report into a new window. The text is escaped, but popup blockers break it on iOS. | `index.html:261` | Hidden-iframe print and a jsPDF download. |
| M8 | No session timeout or auto-lock. | — | Server session expiry (default 12 h) and idle auto-lock (default 15 min). |
| M9 | Leaderboard counts all hours with no rule for credited vs rendered. | `index.html:178` | Leaderboard ranks credited hours from submitted logs. Rendered hours are shown separately. |
| M10 | No search or filter by period. Search only covers description and tasks. | `index.html:197` | Filter by status, period (week, month, custom) and full text. Daily, weekly and monthly summaries. |

## Low — cosmetic

| # | Finding | Fixed in 2.0 |
|---|---|---|
| L1 | Touch targets of 34 px (close button, small buttons, calendar days at 38 px) are under the 44 px guideline. | Every interactive control is at least 44×44. |
| L2 | Text glyphs (⌂ ▣ ₱ ‹ ›) used as icons. | Inline SVG icon set. |
| L3 | No dark mode and no reduced-motion handling. | Both. |
| L4 | `theme-color` but no Apple web-app meta tags or safe-area padding at the top. | Added. |
| L5 | The date eyebrow wraps awkwardly at 440 px, and `.tabs` overflow is clipped. | Layout redesigned for mobile first. |

---

## Code-quality notes (rule-pack checks)

- **`innerHTML` with user data:** the starter escapes most fields with `esc()`, but `l.date`, `e.date`, `p.date` and `l.hours` go in unescaped (`index.html:198,203,204`). They're low risk in demo mode, but become stored XSS once data comes from a server. *2.0 escapes every interpolated value through one `h` tagged template.*
- **Floating promises:** `navigator.clipboard?.writeText(...).then(...)` has no `.catch` (`index.html:261`). *2.0 awaits it, catches errors and has a fallback.*
- **Empty catch:** `loadDB(){try{…}catch(e){}}` (`index.html:156`). *Removed; network errors are shown to the user.*
- **Very long one-line functions** (`logForm`, `expenseForm`, `generateReport`, each over 1,000 characters on one line) make review impractical. *2.0 splits them into small named modules inside the single file.*

---

## Found and fixed while testing OJT+ 2.0 itself

These came out of the 2.0 test suite and browser QA, not the starter. They are listed so the record is complete.

| # | Severity | Finding | Fix | Caught by |
|---|---|---|---|---|
| T1 | High | The AI report guard allowed any number that appeared in a log *date*, so "Completed 12 tickets" passed because a log fell on 2026-**12**-07. | Date fragments are no longer whitelisted; only whole ISO dates and numbers the intern actually wrote. | `tests/report-guard.test.mjs` |
| T2 | High | Upgrading a plain-Postgres database that ran the starter left `pgcrypto` in `public`, so v2's `extensions.crypt()` did not exist and creating users failed. | The migration relocates `pgcrypto` into `extensions` when needed (a no-op on hosted Supabase). | `tests/upgrade.test.mjs` |
| T3 | Medium | No Content-Security-Policy. | Hash-based CSP: every inline script is pinned by SHA-256 at build time; no `unsafe-inline`/`unsafe-eval` for scripts; `object-src`/`base-uri`/`form-action 'none'`. The deploy config moved to a non-executable JSON block so editing it never breaks the hashes. | `tests/static.test.mjs` + browser check (0 violations) |
| T4 | Medium | An inline `onclick` on the "couldn't start" screen would have been blocked by the CSP, leaving the user with a dead Reload button. | Replaced with a listener. | `tests/static.test.mjs` |
| T5 | Medium | Google Fonts stylesheet: cannot be pinned with SRI (its CSS varies per browser) and sends every visitor's IP to Google. | Removed. The system font stack (SF Pro on Apple devices) is used. | `tests/static.test.mjs` |
| T6 | Medium | PIN-only sign-in was the default. With a 4-digit space, any valid PIN of any member signs in, so the global limiter is the only bound on guessing. | New installs default to **display name + PIN**, which adds per-member escalating lockout. Admins can still choose PIN-only. | `tests/db.test.mjs` |
| T7 | Medium | Preview accepted weak PINs (1111, 1234) that the server rejects, and used 1234 as a sample. | Preview enforces the server's weak-PIN list; sample PINs changed. | `tests/preview.test.mjs` |
| T8 | Low | Sheets and view transitions could freeze half-way in a background tab (rAF is paused there). | Timer fallbacks for every animation frame and transition. | Browser QA |
| T9 | Low | A keydown handler threw when the event target was the document; an overview click listener accumulated on every render. | Guarded and scoped. | Browser QA |
| T10 | Low | Some secondary buttons and chips were under 44 px on touch screens; the success button lacked contrast in dark mode. | Touch-target rule for coarse pointers; fixed colour. | Browser QA |
