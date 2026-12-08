# Administrator guide

Administrators open the **admin console** from the account menu (your avatar, top right) → **Admin console**. Members never see that entry. Hiding it is only for convenience: every admin action is re-checked by the database (`ojt_private.is_admin()`), so a member who calls an admin function directly gets "Administrator access required".

---

## Members

### Add a member
**Members → Add member.** Enter a display name and, optionally, full name, school, program, agency, supervisor, start date and required hours (leave blank to use the group default).

- **PIN:** leave it empty to have a strong, unused PIN generated, or type one. Weak PINs (1111, 1234, 2580, birth years and so on) and PINs already assigned to someone are refused.
- The PIN is **shown once**. Give it to the member in person or through a private channel. Nobody can look it up later, admins included: it is stored only as a bcrypt hash plus a keyed lookup.
- Display names must be unique, ignoring case. In *Display name + PIN* mode, members type this name on the lock screen.

### Reset a PIN
Open the member → **Reset PIN**. The new PIN is shown once. Resetting also signs the member out everywhere.

There is no self-service "forgot PIN". The lock screen tells members to ask an administrator. That is deliberate, because there is no email or phone to verify against.

### Sign out everywhere
Open the member → **Sign out everywhere** revokes every active session immediately (for example, after a lost phone). The member's next request is rejected with "session has ended".

### Deactivate
Edit the member → turn **Active** off.
- A deactivated member cannot sign in, and their sessions are revoked.
- Their logs, expenses, payments and audit history are kept, and balances still count them.
- You can't deactivate or demote yourself. The database also refuses any change that would leave the group with no active administrator.

### Roles
`member` or `admin`. To promote someone, edit them and set the role. Keep at least two admins, so the group isn't stuck if one leaves.

---

## Settings

| Setting | Default | Effect |
|---|---|---|
| Group name | OJT+ Group | Shown on the lock screen and reports. |
| Required hours | 300 | Group default; each member can have an override. Drives the progress ring and projected finish date. |
| Standard day | 8 h (480 min) | Minutes above this in one day count as overtime. |
| Credit overtime | Off | Off: credited hours are capped at the standard day, and overtime is shown separately. On: overtime counts toward the requirement. |
| Allow multiple shifts | Off | Off: one log per day. On: several non-overlapping shifts per day; overlaps are always rejected, including overnight spill-over from the day before. |
| Session length | 12 h | Hard expiry of a sign-in. |
| Idle lock | 15 min | The app locks after this much inactivity; signing back in needs the PIN. |
| Sign-in mode | **Display name + PIN** | *Display name + PIN* adds a per-member lockout that escalates (5 min, 10, 20, … up to 24 h after 5 wrong tries). *PIN only* is faster but weaker: any member's PIN signs in as that member, so guessing is limited only by the per-IP and global limits. See SECURITY.md. |
| Timezone | Asia/Manila | Defines "today" for logs, deadlines and reports. |
| Report due | Friday 17:00 | Shown as a deadline on My Page. Clear it to hide. |
| AI reports | On | Off: everyone uses the deterministic, template-based report. |

Every settings change is recorded in the audit log, with who changed what.

---

## Report templates

**Templates** controls the layout of weekly reports:
- Institution, department and report title.
- Which sections appear and in what order: summary, daily activities with hours, accomplishments, skills, challenges, observations.
- Signatory lines (for example, *Prepared by*, *Noted by: OJT Supervisor*).
- Footer note.

Set one template as **default**. Members can pick another when building a report. Hours in reports always come from the logs, never from the AI.

---

## Money: what admins can and cannot do

- **Confirmed payments can never be edited or deleted,** not even by an admin or with direct SQL; a trigger blocks it. To fix a mistake, a member requests an **adjustment** or **reversal**. The *other party* or an admin approves it, and the requester can never approve their own.
- An expense can be **voided**, with a reason, by its creator, its payer or an admin. Voiding keeps the record (struck through) and removes it from balances. To change an amount, void and re-enter.
- Every financial action appears in the **Audit log**.

---

## Audit log

The **Audit log** lists who did what and when: sign-ins, member changes, PIN resets, settings, log submissions and corrections, expenses, payments, adjustments and voids. It is append-only; a trigger rejects UPDATE and DELETE. Use **Load older** to page back.

---

## Handing over

When the internship ends:
1. Ask members to export their data: account menu → **Export my data**, as CSV or JSON.
2. Deactivate the members.
3. Optionally pause the Supabase project.

Weekly reports can be downloaded as PDFs from each member's archive.
