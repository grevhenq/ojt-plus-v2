// admin-users — administrator operations that need server secrets (PIN pepper,
// Auth admin API). Every call re-verifies that the caller has a live session AND
// the admin role in the database (public.me()); the browser's word is never trusted.
//   {action:"create", display_name, pin?, role?, profile?}  → {user_id, pin}
//   {action:"reset_pin", user_id, pin?}                     → {pin}
//   {action:"suggest_pin"}                                  → {pin}  (random, unused, not weak)
// Non-secret admin changes (deactivate, role, required hours…) use RPCs directly.
import {
  adminClient, assertConfigured, ensureAuthUser, HttpError, pinLookup, randomPin, requireMember, serve, validateNewPin,
} from '../_shared/common.ts';
import type { SupabaseClient } from 'npm:@supabase/supabase-js@2.119.2';

async function unusedPin(admin: SupabaseClient, except: string | null = null): Promise<string> {
  for (let i = 0; i < 60; i++) {
    const pin = randomPin();
    const { data } = await admin.rpc('svc_pin_taken', { p_lookup: await pinLookup(pin), p_except: except });
    if (data === false) return pin;
  }
  throw new HttpError(409, 'no_pin', 'Could not find a free PIN. Try again.');
}

serve(async (req, body) => {
  assertConfigured();
  const { me } = await requireMember(req);
  if (!me.is_admin) throw new HttpError(403, 'forbidden', 'Administrator permission is required.');
  const admin = adminClient();
  const action = String(body.action ?? '');

  if (action === 'suggest_pin') return { pin: await unusedPin(admin) };

  if (action === 'create') {
    const name = String(body.display_name ?? '').trim();
    if (!name || name.length > 40) throw new HttpError(400, 'bad_name', 'Display name must be 1–40 characters.');
    const role = body.role === 'admin' ? 'admin' : 'member';
    const pin = body.pin ? validateNewPin(body.pin) : await unusedPin(admin);
    const profile = typeof body.profile === 'object' && body.profile ? body.profile : {};
    const created = await admin.rpc('svc_create_user', {
      p_display_name: name, p_lookup: await pinLookup(pin), p_pin: pin, p_role: role, p_actor: me.id, p_profile: profile,
    });
    if (created.error) throw new HttpError(400, created.error.hint || 'create_failed', created.error.message);
    try {
      await ensureAuthUser(admin, created.data, name);
    } catch (e) {
      await admin.rpc('svc_delete_unlinked_user', { p_user_id: created.data });
      throw e;
    }
    // The PIN is returned exactly once so the administrator can hand it over in person.
    return { user_id: created.data, pin };
  }

  if (action === 'reset_pin') {
    const userId = String(body.user_id ?? '');
    if (!/^[0-9a-f-]{36}$/.test(userId)) throw new HttpError(400, 'bad_user', 'Invalid user.');
    const pin = body.pin ? validateNewPin(body.pin) : await unusedPin(admin, userId);
    const { error } = await admin.rpc('svc_set_pin', { p_user_id: userId, p_lookup: await pinLookup(pin), p_pin: pin, p_actor: me.id });
    if (error) throw new HttpError(400, error.hint || 'reset_failed', error.message);
    return { pin };
  }

  throw new HttpError(400, 'unknown_action', 'Unknown action.');
});
