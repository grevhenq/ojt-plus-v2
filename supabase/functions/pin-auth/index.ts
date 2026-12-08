// pin-auth — public endpoint for the PIN keypad.
//   {action:"status"}                         → {initialized, login_mode, group_name}
//   {action:"login", pin, name?}              → Supabase session for the matching member
//   {action:"bootstrap", token, display_name, pin}  → first administrator (only while no users exist)
// All verification, rate limiting and lockouts happen in svc_pin_login() inside Postgres.
import {
  adminClient, assertConfigured, clientIp, ensureAuthUser, HttpError, ipKey, issueSession, pinLookup, serve,
  timingSafeEqual, validateNewPin, validatePin,
} from '../_shared/common.ts';

serve(async (req, body) => {
  assertConfigured();
  const admin = adminClient();
  const action = String(body.action ?? '');

  if (action === 'status') {
    const { data, error } = await admin.rpc('svc_status');
    if (error) throw new HttpError(500, 'status_failed', 'Database is not ready. Did you run the migration?');
    return data;
  }

  if (action === 'login') {
    const pin = validatePin(body.pin);
    const name = typeof body.name === 'string' ? body.name.slice(0, 40) : null;
    const { data: r, error } = await admin.rpc('svc_pin_login', {
      p_ip: await ipKey(clientIp(req)), p_lookup: await pinLookup(pin), p_pin: pin, p_name: name,
    });
    if (error) throw new HttpError(500, 'login_failed', 'Login is temporarily unavailable.');
    if (!r.ok) {
      const limited = ['rate_limited', 'global_rate_limited', 'account_locked'].includes(r.error);
      throw new HttpError(limited ? 429 : 401, r.error,
        limited ? 'Too many attempts. Please wait before trying again.' : 'That PIN didn’t match. Try again.',
        { retry_after: r.retry_after ?? null, remaining: r.remaining ?? null });
    }
    if (!r.auth_user_id) await ensureAuthUser(admin, r.user_id, r.display_name);   // self-heal
    const session = await issueSession(req, admin, r.user_id);
    return { ...session, user: { id: r.user_id, display_name: r.display_name } };
  }

  if (action === 'bootstrap') {
    const expected = Deno.env.get('BOOTSTRAP_TOKEN') ?? '';
    if (expected.length < 12) throw new HttpError(403, 'bootstrap_disabled', 'Setup is disabled. Set the BOOTSTRAP_TOKEN secret first.');
    if (!timingSafeEqual(String(body.token ?? ''), expected)) {
      await new Promise((r) => setTimeout(r, 800));
      throw new HttpError(403, 'bad_token', 'Setup code is incorrect.');
    }
    const { data: status } = await admin.rpc('svc_status');
    if (status?.initialized) throw new HttpError(409, 'already_initialized', 'Setup was already completed.');
    const pin = validateNewPin(body.pin);
    const name = String(body.display_name ?? '').trim();
    if (!name || name.length > 40) throw new HttpError(400, 'bad_name', 'Enter a display name (1–40 characters).');
    const created = await admin.rpc('svc_create_user', {
      p_display_name: name, p_lookup: await pinLookup(pin), p_pin: pin, p_role: 'admin', p_actor: null, p_profile: {},
    });
    if (created.error) throw new HttpError(400, 'create_failed', created.error.message);
    try {
      await ensureAuthUser(admin, created.data, name);
    } catch (e) {
      await admin.rpc('svc_delete_unlinked_user', { p_user_id: created.data });
      throw e;
    }
    const session = await issueSession(req, admin, created.data);
    return { ...session, user: { id: created.data, display_name: name } };
  }

  throw new HttpError(400, 'unknown_action', 'Unknown action.');
});
