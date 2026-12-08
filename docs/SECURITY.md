# Security model and known limitations

This document explains what OJT+ protects, how it does it, and where the protection ends. Read the **Known limitations** section before you put real data in.

---

## What is public, what is secret

| Item | Where it lives | Public? |
|---|---|---|
| Supabase Project URL, publishable/anon key | `index.html` config block | **Yes, by design.** They identify the project; RLS decides what each caller can do. |
| `PIN_PEPPER`, `BOOTSTRAP_TOKEN`, `ANTHROPIC_API_KEY`, service-role/secret key | Edge Function secrets | **No.** Never in the page, the repo or the database. |
| PINs | Nowhere in plain text | Stored as `bcrypt(PIN)` plus `HMAC-SHA256(PEPPER, PIN)` (for lookup). A database dump alone cannot be brute-forced offline without the pepper. |
| Database password | Your password manager | **No.** OJT+ never needs it. |

`tests/static.test.mjs` fails the build if `index.html` contains a JWT, an `sb_secret_` key, an Anthropic key, a connection string or a hard-coded secret assignment.

## Authentication

1. The browser sends the PIN, and in the default mode the display name, to the `pin-auth` Edge Function. Nothing is checked in the browser.
2. `svc_pin_login`, callable only by `service_role`, applies these limits inside one advisory lock:
   - **Per IP:** 5 failures in 15 minutes trigger a cooldown (the IP is stored only as a SHA-256 hash).
   - **Global:** 30 failures in 60 minutes across all IPs pause sign-in for everyone.
   - **Per member** (Display name + PIN mode): after 5 consecutive failures, the lockout escalates 5 → 10 → 20 min … up to 24 h.
   - Unknown names and PINs still run a bcrypt comparison, so response timing doesn't reveal whether they exist.
3. On success the function mints a **real Supabase session** for the member's hidden auth identity. It does this through `generateLink` plus `verifyOtp`; no email is sent. It also records a `user_sessions` row with an expiry (default 12 h).
4. Every RLS policy and RPC resolves the caller with `ojt_private.current_user_id()`. That requires **both** a valid JWT **and** a live, unrevoked, unexpired `user_sessions` row. So revoking a session takes effect on the next request, without waiting for the JWT to expire.
5. The app locks after inactivity (default 15 min) and on expiry. A session restored from storage that has been idle is locked too.

## Authorization

- **RLS on every table.** No policy grants `anon` anything.
- **Daily logs, revisions and weekly reports are owner-only, administrators included.** The group calendar comes from `group_calendar()`, which returns only *who logged on which day*, never the content.
- **Expenses** are visible to the group, except *Individual* expenses, which only the people involved can see. **Payments and adjustments** are visible to their two parties. Notifications are visible to their owner.
- **All writes** to logs and money go through `SECURITY DEFINER` RPCs with `search_path = ''`. They take the actor from the session, never from a parameter. `PUBLIC` and `anon` execute rights are revoked on every function.
- **Admin authority** is checked by the database (`ojt_private.is_admin()`). The admin console being hidden in the UI is cosmetic.
- `svc_*` functions are granted only to `service_role`, which only the Edge Functions hold.

## Integrity

- **Confirmed payments are immutable.** A trigger rejects every UPDATE and DELETE on a confirmed payment and freezes amount, sender and recipient in every state. Corrections are separate **adjustments or reversals** that need the other party's (or an admin's) approval; nobody can approve their own.
- **Money is integer centavos** everywhere. A deferred constraint trigger guarantees that the splits of every expense add up to its total. Splits are computed by the same rules in SQL and JavaScript, and a cross-check test shows they match on 1,600+ random cases.
- **Submitted logs are locked.** Changes are corrections with a reason (at least 5 characters), and each correction snapshots the previous version.
- **Audit log** is append-only (trigger-enforced).
- **Idempotency:** creates carry a `client_request_id`, so a retried request cannot double-charge. A matching payment within 10 minutes asks for confirmation.

## Files

Receipts and payment proofs go to **private** buckets: 10 MB maximum, JPEG/PNG/PDF only, enforced by the bucket. Uploads land in the uploader's own folder. Files are read only through **signed URLs that expire after 120 seconds**, issued after RLS confirms the reader is involved in that expense or payment. The browser also checks file signatures (magic bytes) and re-encodes images before upload.

## Front-end hardening

- **Content-Security-Policy** with SHA-256 hashes for every inline script. There is no `unsafe-inline` or `unsafe-eval` for scripts. `object-src`, `base-uri` and `form-action` are `'none'`. Connections are allowed only to `*.supabase.co`. It was verified in the browser with **0 violations** across sign-in, PDF export, print and the receipt viewer.
- **Subresource Integrity** on every CDN script: supabase-js 2.119.2 is pinned in the page; jsPDF 4.2.1 and jspdf-autotable 5.0.9 are pinned when lazily loaded.
- **All interpolated text is escaped** by one tagged-template helper. There are no inline event handlers (a test checks this).
- **CSV export** neutralises spreadsheet formulas (`=`, `+`, `-`, `@` at the start of a cell).
- No third-party fonts or analytics. The page makes no requests except to Supabase and the pinned CDN.

## AI reports

- The Anthropic API key lives only in the `generate-report` secret. The function sends the member's own log text (accomplishments, tasks, skills, challenges, remarks) and dates. It never sends hours, names or totals.
- The prompt treats log text as data, not instructions. The output must match a strict JSON schema.
- A **server-side guard** removes any sentence with a number or duration the intern never wrote, and any invented date. Hours in the report always come from the database.
- AI is rate-limited per member (default 20 per hour). An admin can turn it off; the deterministic template builder always works.

---

## Known limitations

Read these before you rely on OJT+.

1. **A 4-digit PIN is a weak secret.** There are only 10,000 possibilities.
   - In **PIN-only** mode, any member's PIN signs in as that member. An attacker who can rotate IP addresses is bounded only by the **global** limit of 30 failures an hour. With 10 members, that is roughly 0.7 expected correct guesses per day of sustained guessing.
   - **Display name + PIN** mode (the default) adds a per-member escalating lockout. That bounds guessing against any one member to a few dozen tries a day.
   - Keep the default mode, keep the group small, and revoke sessions if you suspect misuse. If you need stronger security, longer PINs or passkeys are the right change; the schema's `pin` checks are the place to start.
2. **Lockouts can be triggered on purpose.**
   - Anyone can trip the global limiter (30 wrong PINs an hour) and block sign-in for everyone for up to an hour.
   - Anyone who knows a display name can lock that member out, for up to 24 h after repeated attempts.
   - This is the price of rate limiting a 4-digit secret. An administrator can clear it in SQL: `delete from public.pin_attempts where …`.
3. **The per-IP limit trusts the first `X-Forwarded-For` address.** Whether a client can spoof that depends on Supabase's edge proxy. The global and per-member limits do not depend on IP, and they are the hard bounds.
4. **Sessions live in `localStorage`** (supabase-js default, key `ojtplus.session`). A successful XSS could steal one. The CSP and escaping make that hard, and the session is still bound to a revocable `user_sessions` row with a 12 h expiry.
5. **Clickjacking.** GitHub Pages can't send headers, and a `<meta>` CSP can't set `frame-ancestors`. Another site could frame OJT+. If that matters to you, serve it from a host that sends `frame-ancestors 'none'` (see GITHUB_PAGES.md).
6. **`style-src 'unsafe-inline'`** is allowed because the UI uses inline style attributes. It can't run scripts, but it does widen CSS-injection options.
7. **Hours are self-reported.** OJT+ checks consistency: break inside the shift, no overlaps, no future dates, locked submissions, and an audited correction history. It does not verify attendance. A supervisor sign-off workflow is not included.
8. **The AI guard is a heuristic.** It reliably removes invented numbers, durations and dates. It cannot detect an invented *task* phrased without numbers. The prompt forbids that, but members should read the report before marking it final. Log text is sent to Anthropic, so tell members, or turn AI off in Settings.
9. **Administrators** can add or deactivate members, reset PINs, void expenses, decide adjustments and read the audit log. They can't read other members' logs or reports through the app. Whoever owns the **Supabase project** (dashboard or SQL editor) can read everything, so choose project owners carefully.
10. **Preview mode is a demo.** If `index.html` is published with an empty config block, it runs on in-memory sample data with the published sample PINs and saves nothing. A banner says so on the lock screen. Don't publish it that way for real use.
11. **The CDN is a dependency.** If jsDelivr is unreachable, the configured app can't load supabase-js and shows an error. SRI guarantees that a tampered file is rejected rather than run.
12. **Not yet exercised against a live Supabase project in this build.** The SQL is tested on real PostgreSQL (PGlite). The Edge Functions pass `deno check`, `deno lint` and an unconfigured-runtime smoke test. The real sign-in round trip (`generateLink` → `verifyOtp`) runs for the first time on your deployment. Follow the checks in SUPABASE_SETUP.md steps 5–7. See TESTING.md.

## Reporting a problem

If you find a security issue in your deployment:
1. Revoke affected sessions from the admin console.
2. Rotate any exposed secret with `supabase secrets set`. Rotating `PIN_PEPPER` requires resetting every PIN.
3. Check the audit log.
