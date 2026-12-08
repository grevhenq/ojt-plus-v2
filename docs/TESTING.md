# Testing

Every result here comes from a real run on 2026-12-08 (macOS, Node 26.13.0). Nothing was estimated or assumed. Anything that was **not** tested is listed at the end.

## How to run

```bash
cd tests && npm install && npm test
```

The only dependency is `@electric-sql/pglite`, real PostgreSQL compiled to WebAssembly, so the database tests run the actual migration with no Docker and no Supabase account. A full run takes about 20 s.

The logic and security suites (`core`, `preview`, `report-guard`, `static`: 81 tests) need no install at all:

```bash
cd tests && node --test core.test.mjs preview.test.mjs report-guard.test.mjs static.test.mjs
```

## Automated results: 162 tests, 162 passed, 0 failed

| File | Tests | Result | What it proves |
|---|---:|---|---|
| `db.test.mjs` | 73 | ✅ 73/73 | The real migration on PostgreSQL, called the way PostgREST does (`SET ROLE` + JWT claims). **Privileges:** deny by default; `anon` gets nothing; `svc_*` only for `service_role`. **PIN auth:** correct and wrong PINs, per-IP cooldown, expiry, global limiter, name+PIN mode with escalating per-member lockout, default mode. **Sessions:** revoke, expiry, deactivation. **Privacy:** logs, reports and revisions are owner-only, even for admins; individual expenses are private; the group calendar has no content. **Logs:** break deduction, overnight shifts, duplicates, overlaps, drafts → submitted → corrected with revision history, future dates. **Expenses:** all four split methods and splits that must sum to the total. **Payments:** recipient-only confirm, dispute, cancel, immutability against direct SQL, duplicate guard, idempotency, adjustments and reversals with other-party approval, balances that sum to zero. **Storage policies:** own-folder uploads, involved-party reads. **Admin:** settings validation and auditing, cannot demote or deactivate yourself, session revocation, audit log append-only. |
| `core.test.mjs` | 49 | ✅ 49/49 | The browser's `OJTCore`, loaded from `index.html` itself: shift maths, credited vs rendered hours, centavo parsing and formatting, split allocation (randomised), settle-up suggestions, dates and analytics, and a report builder that never invents facts. |
| `crosscheck.test.mjs` | 3 | ✅ 3/3 | **JavaScript ≡ SQL.** `computeShift` against `ojt_private.compute_shift` on a grid of 605 shift/break combinations (including rejections), and `allocateSplit` against `ojt_private.allocate_split` on 1,600 randomised cases across all four methods. They match to the minute and the centavo, so the live preview always equals what is saved. Both reject the same invalid inputs. |
| `preview.test.mjs` | 17 | ✅ 17/17 | The in-memory Preview backend enforces the same rules as the server: PIN cooldown, locked sessions, one log per day, submit and correction rules, recipient-only confirmation, final payments, idempotency, reversal approval, zero-sum balances, private individual expenses, admin-only functions, and the weak/duplicate PIN rules. |
| `report-guard.test.mjs` | 8 | ✅ 8/8 | The AI anti-fabrication guard used by `generate-report`. Hours and names never reach the prompt. The schema is strict. Sentences with invented numbers, durations or percentages are dropped, and date fragments can't be used to sneak numbers in. Invented dates are rejected, missing days are filled from the logs, and garbage model output is survived. |
| `static.test.mjs` | 7 | ✅ 7/7 | `index.html` has no secrets (JWTs, secret keys, AI keys, connection strings). The config block is valid, empty JSON. Every CDN script has SRI. There are no inline handlers. The CSP hashes every inline script and allows no `unsafe-inline`/`unsafe-eval` scripts. The viewport isn't zoom-locked. `schema.sql` equals the migration. |
| `upgrade.test.mjs` | 5 | ✅ 5/5 | **Starter → v2 upgrade** on the original starter `schema.sql`. v2 alone refuses to install over it. `upgrade_from_starter.sql` moves all 8 tables and 2 functions to `starter_backup` with their data. API roles can't read the backup. v2 then installs and works, with pgcrypto relocated. Re-running on v2 is refused. |

### Edge Functions (Deno 2.9.6)

| Check | Result |
|---|---|
| `deno check` on `pin-auth`, `admin-users`, `generate-report` (with the real `npm:@supabase/supabase-js@2.119.2` and `npm:@anthropic-ai/sdk@1.12.0` types) | ✅ exit 0, no type errors |
| `deno lint` (5 files) | ✅ exit 0 |
| Runtime smoke test: each function started with **no secrets**, called over HTTP | ✅ All 3 fail closed: `POST` → 500 `server_not_configured` naming the missing secrets; bad JSON → 400; `GET` → 405. A CORS preflight from a foreign origin gets only the allow-listed origin back. |

## Browser QA (real Chromium in the app's browser pane, Preview mode)

At **440×956** (the target phone size), with no horizontal overflow on any route or form:
- **Lock screen:**
  - A wrong PIN shakes and shows a message; the right PIN goes to the Dashboard.
  - **Name + PIN mode:** a PIN without a name is refused, the wrong name with a valid PIN is refused, and the right name (any case) signs in.
- **Dashboard and My Page:** the Dashboard renders all sections and every My Page tab works.
- **Logs:**
  - Time in → Time out → Submit.
  - A correction with a reason shows its revision history.
- **Money:**
  - Expense splits: equal split with the leftover centavo, even percentages, custom with the remaining amount.
  - The duplicate-payment warning appears.
  - Confirming a payment locks it and updates the statement.
- **Weekly reports:** generate (template fallback), preview, edit, mark final, archive, **PDF download** (jsPDF loaded through SRI) and **print** (the hidden iframe receives the rendered report).
- **Members and admin:**
  - A member's menu has no admin entry.
  - Notifications open.
  - The admin console can add a member (PIN shown once), save settings, and load templates and the audit log.
- **Receipts:** a receipt image and a PDF proof open in the viewer from blob URLs.
- **CSP:** **0 violations** during load, sign-in, PDF export, print and the receipt viewer, measured with a `securitypolicyviolation` listener plus the console.
- **Other sizes and themes:** desktop at 1280×800 and dark mode were also checked.

## Not tested, and why

| Not tested | Why / what to do |
|---|---|
| Real sign-in against a live Supabase project (`generateLink` → `verifyOtp` → session) | No Supabase project or credentials were available, and none were invented. The SQL side (`svc_pin_login`, sessions, RLS) is fully tested on PostgreSQL. The function code is type-checked and smoke-tested. Run the checks in SUPABASE_SETUP.md steps 5–7 on first deploy. |
| Real Supabase Storage upload and signed-URL download | Same reason. The storage RLS policies are tested in SQL; the browser flow is tested against Preview. |
| Real Claude API call | No API key was used. The prompt, schema and guard are unit-tested, and the fallback path was exercised in the browser. |
| Safari / iOS and Firefox | Only Chromium was available. The code uses standard APIs with fallbacks: View Transitions are optional, and `requestAnimationFrame` has timer fallbacks. Check on an iPhone after deploy. |
| Screen-reader walkthrough | ARIA roles, labels, live regions and focus management are in place but weren't checked with VoiceOver or NVDA. |
