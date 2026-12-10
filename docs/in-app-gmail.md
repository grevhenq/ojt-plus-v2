# In-app Gmail (free)

OJT+ can show each member's Gmail inbox, open messages, and send or reply — without leaving the app.
It talks to Gmail straight from the phone with a short-lived Google token. There is no server, no
password stored anywhere, and no cost.

## One-time setup (admin, about 10 minutes)

1. Go to <https://console.cloud.google.com/> and create a project (e.g. "OJT Plus").
2. **APIs & Services → Library →** search **Gmail API → Enable**.
3. **APIs & Services → OAuth consent screen** (Google Auth Platform):
   - User type: **External**. App name: **OJT+**. Support and developer email: yours.
   - **Data access / Scopes → Add** `https://www.googleapis.com/auth/gmail.modify`
     (read, mark as read, and send).
   - **Audience → Test users → Add** every member's Gmail address (up to 100).
   - Leave the app in **Testing**. Do not submit for verification.
4. **Clients (Credentials) → Create client → OAuth client ID → Web application.**
   - **Authorized JavaScript origins:** `https://grevhenq.github.io`
   - **Authorized redirect URIs:** the exact app address, e.g.
     `https://grevhenq.github.io/ojt-plus-v2/` (with the trailing slash, exactly as it opens).
5. Copy the **Client ID** (ends in `.apps.googleusercontent.com`) into `index.html`:

   ```json
   "googleClientId": "1234567890-abc123.apps.googleusercontent.com"
   ```

   The client ID is public by design. Never paste a **client secret** — OJT+ doesn't use one.

## How members use it

- **Email → Inbox → Connect Gmail.** Google's page opens; pick the account and allow access.
- The first time, Google shows **"Google hasn't verified this app"**. Tap **Advanced → Go to OJT+ (unsafe)**.
  This appears because the app stays in free testing mode; it is your own app.
- After allowing, OJT+ opens again on the Email tab (enter the PIN if asked) with the inbox loaded.
- Access lasts **about 1 hour**. After that, tap **Connect Gmail** again — usually one tap, no password.
- **Disconnect** removes access immediately (OJT+ also asks Google to revoke the token).

## Good to know

- Only members added as **test users** can connect. Others see Google's "access blocked" page.
- The token lives only in that browser tab's session and is tied to the member who connected it.
  If someone else signs in to OJT+ on the same phone, they can't use it.
- Emails are shown as text (formatting and images from HTML emails are removed for safety).
  Attachments are listed by name; open Gmail to download them.
- Making the warning screen disappear requires Google verification. For Gmail read access that includes a
  paid third-party security assessment, so it isn't recommended for a small group.
- If the iPhone home-screen app doesn't come back to OJT+ after Google's page, use OJT+ in Safari for
  email instead (a connection made in Safari stays in Safari; the home-screen app has its own).
