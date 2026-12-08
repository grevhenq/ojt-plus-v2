# Supabase setup

This guide takes about 20 minutes. When you finish, `index.html` talks to your own Supabase project, and the first administrator account exists.

You need:
- A free Supabase account.
- The **Supabase CLI** (`brew install supabase/tap/supabase`, `npm i -g supabase`, or see supabase.com/docs/guides/cli).
- A terminal in the project folder.

---

## 1. Create the project

1. Go to supabase.com → **New project**.
2. Pick a region near your users (for the Philippines, Singapore `ap-southeast-1`).
3. Save the database password in your password manager. OJT+ never needs it in the browser.
4. When the project is ready, open **Project Settings → API** and note:
   - the **Project URL**: `https://<ref>.supabase.co`
   - the **Publishable key** (`sb_publishable_…`) or the legacy **anon** key. This is the only key that goes into `index.html`.
   - the **project ref**: the `<ref>` part of the URL.

## 2. Configure Auth

Go to **Authentication → Sign In / Providers**:
- **Allow new users to sign up: OFF.** Members are created only by an administrator through the `admin-users` function.
- **Email provider: leave enabled.** OJT+ mints sessions with an internal magic-link token for each member's hidden identity (`<uuid>@pin.ojtplus.invalid`). No email is ever sent, so you don't need SMTP.
- All other providers can stay off.

Under **Data API**, keep the exposed schemas at the default (`public`). Do **not** expose `ojt_private` or `starter_backup`.

## 3. Apply the database migration

**Option A: CLI**

```bash
supabase login
```

```bash
supabase link --project-ref <ref>
```

```bash
supabase db push
```

**Option B: SQL Editor.** Open **SQL Editor → New query**, paste all of `supabase/migrations/20261208000000_ojt_plus_v2.sql`, and click **Run**. It runs in one transaction: either everything is created or nothing is.

> **Already ran the OJT+ starter `schema.sql` in this project?** Run `supabase/upgrade_from_starter.sql` **first**, then the migration. The upgrade moves the old tables, with any rows, into a locked `starter_backup` schema. Nothing is dropped. The starter app never saved to Supabase, so normally those tables are empty.

The migration creates:
- The tables, RLS policies, RPCs and triggers.
- Two **private** storage buckets, `receipts` and `payment-proofs` (10 MB, JPEG/PNG/PDF only), with folder-scoped policies.
- Default settings and the default report template.

## 4. Set the function secrets

Generate strong values. Don't reuse them anywhere else.

```bash
supabase secrets set PIN_PEPPER="$(openssl rand -hex 32)"
```

```bash
supabase secrets set BOOTSTRAP_TOKEN="$(openssl rand -hex 12)"
```

```bash
supabase secrets set ALLOWED_ORIGINS="https://<your-github-username>.github.io"
```

Optional, to enable AI weekly reports:

```bash
supabase secrets set ANTHROPIC_API_KEY="<your Anthropic API key>"
```

- Get an Anthropic API key at console.anthropic.com → API Keys. It is stored only as a function secret and never reaches the browser.
- `AI_MODEL` defaults to `claude-opus-5-5`.
- `AI_FALLBACKS=on` (the default) lets the API retry on a fallback model if the primary model declines. Set it to `off` to disable.
- `AI_HOURLY_LIMIT` caps generations per member per hour. The default is 20.

Write down the `BOOTSTRAP_TOKEN`; you need it in step 7. You can print the secret names (not values) with `supabase secrets list`.

> ⚠️ **Never change `PIN_PEPPER` after members exist.** Every PIN lookup depends on it, so every member would need a PIN reset.

You don't set `SUPABASE_URL`, `SUPABASE_ANON_KEY` or `SUPABASE_SERVICE_ROLE_KEY`; Supabase injects them into every function. The functions also accept the new-style `SUPABASE_PUBLISHABLE_KEY` and `SUPABASE_SECRET_KEY`.

## 5. Deploy the Edge Functions

```bash
supabase functions deploy pin-auth admin-users generate-report
```

`supabase/config.toml` sets `verify_jwt = false` for all three. The gateway JWT check is off because `pin-auth` must be callable before sign-in, and the other two check a live OJT+ session themselves through `public.me()`. If your CLI ignores `config.toml`, add `--no-verify-jwt`.

**Check the deploy.** An unconfigured or broken function answers with a JSON error that names the missing secret:

```bash
curl -s -X POST "https://<ref>.supabase.co/functions/v1/pin-auth" -H "content-type: application/json" -H "apikey: <publishable key>" -d '{"action":"status"}'
```

A healthy fresh install answers `{"initialized":false,"login_mode":"name_and_pin",…}`.

## 6. Point `index.html` at the project

Edit **only** the JSON block near the top of `index.html`:

```html
<script type="application/json" id="ojt-config">
{
  "supabaseUrl": "https://<ref>.supabase.co",
  "supabaseAnonKey": "sb_publishable_…"
}
</script>
```

- It is JSON: use double quotes and no trailing comma. If it's malformed, the app shows a clear error instead of starting.
- The page's Content-Security-Policy allows `https://*.supabase.co`. If you use a **custom domain** for Supabase, add it to `connect-src`, `img-src` and `frame-src` in the CSP `<meta>` tag. Add `wss://` to `connect-src` too.

## 7. First-run setup (create the first administrator)

1. Open the site. With an empty database it shows **Set up OJT+**.
2. Enter the `BOOTSTRAP_TOKEN`, your display name and a 4-digit PIN. Easy PINs such as 1111, 1234 or 2580 are refused.
3. You are signed in as the administrator. Setup works only once: after it, the endpoint answers `already_initialized`.
4. **Remove the token:**

```bash
supabase secrets unset BOOTSTRAP_TOKEN
```

Then add members from the **admin console**; see [ADMIN_GUIDE.md](ADMIN_GUIDE.md).

## 8. Recommended hardening

- Keep the sign-in mode on **Display name + PIN**, the default. See SECURITY.md for why.
- Set `ALLOWED_ORIGINS` to your exact site origin, not `*`.
- Go to **Project Settings → Database → Network restrictions** if you don't need direct database access from anywhere.
- Turn on **Point-in-time recovery** or check daily backups (paid plans).
- Review **Advisors → Security** in the dashboard after deployment.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| "Server is missing: PIN_PEPPER …" | Secret not set, or set after deploy. Set it and redeploy, or wait a minute for secrets to propagate. |
| "Setup is disabled" on first run | `BOOTSTRAP_TOKEN` not set, or shorter than 12 characters. |
| Sign-in works but every page says "session has ended" | The session row was revoked or expired. Sign in again. If it happens immediately, check the server clock and the `session_hours` setting. |
| CORS error in the browser console | `ALLOWED_ORIGINS` doesn't include the exact origin (scheme + host, no trailing slash). |
| "Refused to connect … violates Content Security Policy" | You use a custom Supabase domain. Add it to the CSP (step 6). |
| "AI unavailable — used the template instead" | `ANTHROPIC_API_KEY` not set, the hourly limit was reached, or the admin disabled AI reports in Settings. The fallback report is still complete. |
