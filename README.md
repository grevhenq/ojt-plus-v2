# OJT+ 2.0

OJT+ is a web app for internship groups. Each member logs daily on-the-job training (OJT) hours, writes weekly accomplishment reports, and the group splits shared expenses and settles them. It is one `index.html` file you can host on GitHub Pages, backed by Supabase (Postgres, Auth, Storage and Edge Functions).

> **Fresh start:** with no backend configured, OJT+ runs in **Local mode**: it starts empty, the first visitor creates their own account (name + 4-digit PIN), and all data is saved in that browser only. Connect Supabase (below) when the whole group should share one database. Demo data is only used by the tests (`window.OJT_DEMO = true` or `"demo": true` in the config block).
>
> **PSA-SMU Word report:** open any weekly report and tap **Word** to download a .docx in the PSA-SMU format — same header, footer, fonts and tables as `templates/psa-smu-weekly-report.docx`. Hours always come from your submitted logs; the other fields are prefilled and editable, and your intern details are remembered on the device. To change the letterhead or footer, edit that .docx in Word (keep the `{{...}}` placeholders) and redeploy.

---

## What's inside

There are two destinations, **Dashboard** and **My Page**, plus an admin console for administrators.

**Dashboard (the group view)**
- Greeting and personal stats.
- Group attendance calendar. It shows who logged which day and nothing else.
- Leaderboard ranked by *credited* hours.
- Group finance summary with suggested settlements.
- Recent activity.
- Items waiting on you: payments to confirm and adjustments to approve.

**My Page**
| Section | What you can do |
|---|---|
| Overview | See a progress ring (credited vs required hours), clock in and out for today, a projected finish date, a 14-day chart and recent logs. |
| Daily Logs | Create, edit and delete logs while they are **Draft**. **Submit** a log to lock it. File a **Correction** with a reason; each correction keeps a revision snapshot. Breaks are deducted, overnight shifts are supported, and duplicate days are blocked unless the admin allows multiple shifts. Rendered and credited hours are shown side by side. |
| Calendar | Personal heatmap; open any day. |
| Weekly Reports | Build a report from your own logs using an admin template. You can **generate with AI** (server-side, with an anti-fabrication guard) or use a deterministic fallback. Edit, preview, copy, print, download as PDF, regenerate, mark final, and browse the archive. |
| My Expenses | Split expenses **equally**, by **custom amount**, by **percentage**, or as **individual** (private). Amounts are kept to the exact centavo. Receipts go to private storage. Void an expense with a reason. |
| Payments | Inbox, History and a running Statement. The recipient **confirms** or **disputes** a payment; the sender can **cancel** a pending one. Confirmed payments are permanent. Mistakes are fixed with **adjustments or reversals**, which the other party must approve. |

**Admin console** (shown only to admins; every admin action is re-checked by the database)
- **Members:** add a member (the PIN is shown once), edit, reset PIN, sign out all sessions, deactivate.
- **Settings:** group name, required hours, standard day, overtime crediting, multiple shifts, session length, idle lock, sign-in mode, timezone, report due day.
- **Report templates:** edit and set the default.
- **Audit log:** paged.

**Everywhere:**
- Notifications.
- Light, dark or system theme.
- CSV and JSON export of your own data.
- A quick-add button.
- Idle auto-lock.
- View-Transition page changes, spring bottom sheets with drag-to-dismiss, and reduced-motion support.
- Mobile-first layout: designed at 440×956, safe-area aware, touch targets of 44 px or more.

---

## Project layout

```
index.html                         The whole app (HTML + CSS + JS). Edit only the JSON config block at the top.
schema.sql                         Same file as the migration below (kept for people who expect it at the root).
supabase/
  migrations/20261208000000_ojt_plus_v2.sql   Tables, RLS, RPCs, triggers, storage buckets, seed settings.
  upgrade_from_starter.sql         Run first ONLY if the project already has the OJT+ starter schema.
  functions/pin-auth/              PIN sign-in, first-run setup, session minting.
  functions/admin-users/           Create members, reset PINs (admin only).
  functions/generate-report/       AI weekly report (Claude) with fabrication guard.
  functions/_shared/               Shared helpers + the pure report guard (unit-tested).
  config.toml                      Function settings (gateway JWT check off; the functions check sessions themselves).
tests/                             Node test-suite (database, logic, preview parity, guard, static security, upgrade).
tools/update-csp.mjs               Re-hash inline scripts into the CSP after editing index.html scripts.
docs/
  SUPABASE_SETUP.md                Backend setup, step by step.
  GITHUB_PAGES.md                  Publishing the front end.
  ADMIN_GUIDE.md                   Day-to-day administration.
  SECURITY.md                      Security model and known limitations.
  TESTING.md                       What was tested and the actual results.
  AUDIT.md                         Audit of the starter and everything fixed.
```

---

## Quick start

### 1. Run Preview locally (no backend)

Any static server works. Opening the file directly with `file://` also works, but some browsers restrict clipboard and downloads there.

```bash
cd OJT+ && python3 -m http.server 4173
```

Then open http://localhost:4173. You can also use the dependency-free server in the tests folder:

```bash
node tests/helpers/serve.mjs 4173
```

### 2. Connect Supabase

Follow **[docs/SUPABASE_SETUP.md](docs/SUPABASE_SETUP.md)**. In short:
1. Apply the migration.
2. Set the function secrets.
3. Deploy three Edge Functions.
4. Turn off public sign-ups.
5. Paste your Project URL and **publishable/anon** key into the config block in `index.html`.
6. Open the app and complete first-run setup with your `BOOTSTRAP_TOKEN`.

```html
<script type="application/json" id="ojt-config">
{
  "supabaseUrl": "https://YOUR-PROJECT.supabase.co",
  "supabaseAnonKey": "sb_publishable_…"
}
</script>
```

Never put the service-role or secret key, a database password, or an AI API key in `index.html`.

### 3. Publish

Follow **[docs/GITHUB_PAGES.md](docs/GITHUB_PAGES.md)**: push the folder, then enable Pages from the `main` branch root.

### 4. Run the tests

You need Node 22 or later (tested on Node 26).

```bash
cd tests && npm install && npm test
```

See [docs/TESTING.md](docs/TESTING.md) for what is covered and the latest results.

---

## Configuration reference

| Where | Setting | Notes |
|---|---|---|
| `index.html` config block | `supabaseUrl`, `supabaseAnonKey` | Public by design; RLS protects the data. Leave both empty for Preview. |
| Function secrets | `PIN_PEPPER` | **Required.** At least 32 random characters. Changing it invalidates every PIN. |
| | `BOOTSTRAP_TOKEN` | **Required for first-run setup** (12+ chars). Remove it after setup. |
| | `ALLOWED_ORIGINS` | Your site origin, e.g. `https://yourname.github.io`. Comma-separated. Default `*`. |
| | `ANTHROPIC_API_KEY` | Optional. Enables AI reports; without it the app uses the deterministic builder. |
| | `AI_MODEL` | Default `claude-opus-5-5`. |
| | `AI_FALLBACKS` | Default `on`. Server-side refusal fallback (beta): if the model declines, the API retries on a fallback model. Set `off` to disable. |
| | `AI_HOURLY_LIMIT` | AI generations per member per hour. Default `20`. |
| | `SHADOW_EMAIL_DOMAIN` | Domain for the internal per-member auth identities. Default `pin.ojtplus.invalid` (never receives mail). |
| Admin console → Settings | Required hours, sign-in mode, session length, idle lock, … | Stored in `public.app_settings`; validated by `admin_update_settings`. |

Supabase injects `SUPABASE_URL`, `SUPABASE_ANON_KEY` and `SUPABASE_SERVICE_ROLE_KEY` into Edge Functions automatically. The new-style `SUPABASE_PUBLISHABLE_KEY` and `SUPABASE_SECRET_KEY` are also accepted.

---

## Security, in one paragraph

PINs are stored only as a bcrypt hash plus a peppered HMAC lookup, and they are checked in an Edge Function. Failed attempts are rate-limited per IP and globally; in name + PIN mode (the default) there is also a per-member escalating lockout. A successful sign-in mints a real Supabase session tied to a revocable `user_sessions` row. Every table is behind RLS keyed on that session. All writes to logs and money go through `SECURITY DEFINER` functions that take the actor from the session, never from parameters. Database triggers make confirmed payments, approved adjustments, submitted logs and the audit log immutable, even against direct SQL. Receipts sit in private buckets and are served only through short-lived signed URLs. The page ships a hash-based Content-Security-Policy and Subresource Integrity on every CDN script. **Read [docs/SECURITY.md](docs/SECURITY.md) for the limitations.** In particular, a 4-digit PIN is a weak secret by nature.
