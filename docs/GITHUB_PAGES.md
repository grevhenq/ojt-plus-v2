# Publishing on GitHub Pages

OJT+ is a single static file, so GitHub Pages hosts it for free. Your data stays in Supabase; GitHub only serves `index.html`.

## 1. Create the repository

1. On github.com, go to **New repository**. Name it, for example, `ojt-plus`. It can be **public**: `index.html` contains no secrets (the Supabase URL and publishable key are designed to be public), and the tests check this.
2. Push the project folder:

```bash
git init && git add . && git commit -m "OJT+ 2.0"
```

```bash
git branch -M main && git remote add origin https://github.com/<you>/ojt-plus.git && git push -u origin main
```

The included `.gitignore` keeps `node_modules/`, `.env` files and Supabase CLI state out of the repository. Never commit a file that holds `PIN_PEPPER`, a service-role or secret key, or an AI key.

## 2. Turn on Pages

1. Go to **Settings → Pages**.
2. Under **Source**, choose **Deploy from a branch**.
3. Set **Branch** to `main` and the folder to `/ (root)`, then click **Save**.
4. After a minute the site is live at `https://<you>.github.io/ojt-plus/`.

Then, in Supabase, set the allowed origin to your site. The origin is the scheme and host only, with no path:

```bash
supabase secrets set ALLOWED_ORIGINS="https://<you>.github.io"
```

## 3. Updating

Edit, commit and push. Pages redeploys in about a minute. If you change anything inside a `<script>` in `index.html`, run `node tools/update-csp.mjs` (see below). Changing the JSON config block does **not** need that.

## About the Content-Security-Policy

GitHub Pages can't send custom HTTP headers, so OJT+ declares its CSP in a `<meta http-equiv>` tag. Every inline script is pinned by its SHA-256 hash.

- **If you edit an inline script by hand,** the browser blocks it until its hash is updated. Run this to rewrite the hashes in place (Node 18+, no dependencies):

```bash
node tools/update-csp.mjs
```

  `npm test` in `tests/` also fails, naming the script, if a hash is missing.

- **A meta CSP can't set `frame-ancestors`.** To stop other sites from framing OJT+ (clickjacking), put it behind a host that sends headers, such as Cloudflare Pages or Netlify. Send `Content-Security-Policy: frame-ancestors 'none'` and `X-Frame-Options: DENY`. See SECURITY.md.

## Custom domain

Add a `CNAME` in **Settings → Pages → Custom domain** and enable **Enforce HTTPS**. Update `ALLOWED_ORIGINS` to the new origin.
