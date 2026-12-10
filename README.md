# OJT+

OJT+ is a web app for internship groups: a shared and personal **calendar** with events and reminders, **expenses** split between members, **payments** that the other person confirms. It is one `index.html` file you can host on GitHub Pages, backed by Supabase (Postgres, Auth, Storage and Edge Functions). It is designed for the iPhone (add it to the Home Screen for the OJT+ icon) and works on any browser.

> **Fresh start:** with no backend configured, OJT+ runs in **Local mode**: it starts empty, the first visitor creates their own account (name + 4-digit PIN), and all data is saved in that browser only. Connect Supabase (below) when the whole group should share one database. `"demo": true` in the config block loads sample data, including a sample inbox.

---

## What's inside

One **Home** page: a greeting with **Agi**, the OJT+ Philippine-eagle mascot (tap him), today at a glance, items waiting on you, then three sections. Each has its own colour, used everywhere that section appears.

| Section | Colour | What you can do |
|---|---|---|
| **Calendar** | Blue | One month view with a **Shared** / **Personal** toggle. Add **events** (time, place, notes) or **reminders** for the whole group, for people you choose, or just for you; only those people see it and are notified. Reminders show under *For you* when they are due. **Add to iPhone Calendar** (.ics with an alert). |
| **Expenses** | Green | Split costs **equally**, by **custom amount**, by **percentage**, or keep them **individual**. **Owes You** and **You Owe** list every person with their amount; tap a person for the item-by-item breakdown. Receipts go to private storage. |
| **Payments** | Orange | **For Your Confirmation** and **For Their Confirmation** list each person and amount, plus History and Statement. The recipient **confirms** or **disputes** a payment; mistakes are fixed with **adjustments or reversals** that the other party approves. |

**Admin console** (admins only; every admin action is re-checked by the database): Members, Settings (group name, time zone, sign-in security) and the Audit log.

**Everywhere:** notifications, light/dark/system theme, CSV/JSON export of your own data, a quick-add **+** button, idle auto-lock, and reduced-motion support.

> Upgrading from OJT+ 2.0: time in/out, daily logs, weekly reports and the leaderboard were removed from the app. Their data is **not deleted** from the database; the app simply no longer shows it.

---

## Project layout

```
index.html                 The whole app (HTML + CSS + JS). Edit only the JSON config block at the top.
brand.css                  Look and feel (iOS style, section colours, Agi's animations).
apple-touch-icon.png       Home Screen icon ("OJT+").
schema.sql                 Base schema (same as the first migration).
supabase/
  migrations/20261208000000_ojt_plus_v2.sql      Tables, RLS, RPCs, triggers, storage, seed settings.
  migrations/20261210000000_calendar_email.sql   Calendar events and reminders, member email. Safe to re-run.
  migrations/20261211000000_event_attendees.sql  Who an event is for: group, chosen people, or just you. Safe to re-run.
  upgrade_from_starter.sql Run first ONLY if the project already has the OJT+ starter schema.
  functions/pin-auth/      PIN sign-in, first-run setup, session minting.
  functions/admin-users/   Create members, reset PINs (admin only).
  functions/generate-report/  Old weekly-report AI (no longer used by the app).
  functions/_shared/       Shared helpers.
  dashboard/               Single-folder copies of each function for pasting into the Supabase dashboard.
  config.toml              Function settings.
docs/
  SUPABASE_SETUP.md, GITHUB_PAGES.md, ADMIN_GUIDE.md, SECURITY.md, …
tests/                     Node test-suite. Written for OJT+ 2.0; not yet updated for Calendar.
tools/update-csp.mjs       Re-hash inline scripts into the CSP after editing index.html scripts.
```

---

## Setup

### 1. Run locally (no backend)

```bash
python3 -m http.server 4173
```

Open http://localhost:4173.

### 2. Connect Supabase

Follow **[docs/SUPABASE_SETUP.md](docs/SUPABASE_SETUP.md)**, then:

1. In the SQL editor, run `schema.sql` (new projects), then **`supabase/migrations/20261210000000_calendar_email.sql`** and **`supabase/migrations/20261211000000_event_attendees.sql`** (new and existing projects, in that order). The app needs both to load and save calendar events.
2. Set the function secrets and deploy the Edge Functions: `pin-auth` and `admin-users`.
3. Paste your Project URL and **publishable/anon** key into the config block in `index.html`.

```html
<script type="application/json" id="ojt-config">
{
  "supabaseUrl": "https://YOUR-PROJECT.supabase.co",
  "supabaseAnonKey": "sb_publishable_…"
}
</script>
```

Never put the service-role or secret key, a database password or an AI API key in `index.html`.

### 3. Publish

Follow **[docs/GITHUB_PAGES.md](docs/GITHUB_PAGES.md)**: enable Pages from the `main` branch root.

---

## Configuration reference

| Where | Setting | Notes |
|---|---|---|
| `index.html` config block | `supabaseUrl`, `supabaseAnonKey` | Public by design; RLS protects the data. Leave both empty for Local mode. |
| Function secrets | `PIN_PEPPER` | **Required.** At least 32 random characters. Changing it invalidates every PIN. |
| | `BOOTSTRAP_TOKEN` | **Required for first-run setup** (12+ chars). Remove it after setup. |
| | `ALLOWED_ORIGINS` | Your site origin, e.g. `https://yourname.github.io`. Comma-separated. Default `*`. |
| | `ANTHROPIC_API_KEY` | Optional. Only used by the `generate-report` function. |
| | `AI_MODEL` | Default `claude-opus-5-5`. |
| | `SHADOW_EMAIL_DOMAIN` | Domain for the internal per-member auth identities. Default `pin.ojtplus.invalid` (never receives mail). |
| Admin console → Settings | Group name, time zone, sign-in mode, session length, idle lock | Stored in `public.app_settings`. |

---

## Security, in one paragraph

PINs are stored only as a bcrypt hash plus a peppered HMAC lookup, and they are checked in an Edge Function with rate limits and lockouts. A successful sign-in mints a real Supabase session tied to a revocable `user_sessions` row; every table is behind RLS keyed on that session, and all writes go through `SECURITY DEFINER` functions that take the actor from the session. Confirmed payments, approved adjustments and the audit log are immutable. Receipts sit in private buckets behind short-lived signed URLs. The page ships a hash-based Content-Security-Policy and Subresource Integrity on every CDN script. **Read [docs/SECURITY.md](docs/SECURITY.md) for the limitations.** In particular, a 4-digit PIN is a weak secret by nature.
