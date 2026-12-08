// Test harness: boots an in-process PostgreSQL (PGlite), applies the Supabase
// stand-ins and the real OJT+ migration, and offers helpers to act as a given
// role / user exactly the way PostgREST would (SET ROLE + request.jwt.claims).
import { PGlite } from '@electric-sql/pglite';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import { btree_gist } from '@electric-sql/pglite/contrib/btree_gist';
import { readFileSync } from 'node:fs';
import { createHmac, randomUUID } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const here = path.dirname(fileURLToPath(import.meta.url));
export const ROOT = path.resolve(here, '..', '..');
export const MIGRATION = path.join(ROOT, 'supabase', 'migrations', '20261208000000_ojt_plus_v2.sql');
export const PEPPER = 'test-pepper-not-secret';

export const pinLookup = (pin) => createHmac('sha256', PEPPER).update(`pin:${pin}`).digest('hex');

export async function bootDb() {
  const db = new PGlite({ extensions: { pgcrypto, btree_gist } });
  await db.exec(readFileSync(path.join(here, 'supabase-stub.sql'), 'utf8'));
  await db.exec(readFileSync(MIGRATION, 'utf8'));
  return new TestDb(db);
}

export class TestDb {
  constructor(pg) { this.pg = pg; }

  /** Run as the database owner (like the SQL editor / a migration). */
  async sql(text, params = []) { return (await this.pg.query(text, params)).rows; }
  async one(text, params = []) { return (await this.sql(text, params))[0]; }

  async #as(role, claims, text, params) {
    const c = claims ? JSON.stringify(claims).replace(/'/g, "''") : '';
    await this.pg.exec(`select set_config('request.jwt.claims', '${c}', false); set role ${role};`);
    try { return (await this.pg.query(text, params)).rows; }
    finally { await this.pg.exec(`reset role; select set_config('request.jwt.claims', '', false);`); }
  }
  anon(text, params = []) { return this.#as('anon', null, text, params); }
  service(text, params = []) { return this.#as('service_role', { role: 'service_role' }, text, params); }
  as(user, text, params = []) {
    return this.#as('authenticated', { sub: user.authId, session_id: user.sessionId, role: 'authenticated' }, text, params);
  }
  async asOne(user, text, params = []) { return (await this.as(user, text, params))[0]; }

  /** Create a member exactly as the Edge Function does: svc_create_user → auth user → link → session. */
  async createUser(name, pin, { role = 'member', actor = null, profile = {} } = {}) {
    const { svc_create_user: id } = await this.one(
      'select public.svc_create_user($1,$2,$3,$4,$5,$6::jsonb)',
      [name, pinLookup(pin), pin, role, actor?.id ?? null, JSON.stringify(profile)]);
    const authId = randomUUID();
    await this.sql('insert into auth.users(id, email) values ($1, $2)', [authId, `${id}@pin.ojtplus.invalid`]);
    await this.sql('select public.svc_link_auth_user($1, $2)', [id, authId]);
    const user = { id, name, pin, authId, sessionId: null };
    await this.newSession(user);
    return user;
  }

  async newSession(user) {
    user.sessionId = randomUUID();
    await this.sql('select public.svc_register_session($1,$2,$3,$4)', [user.id, user.sessionId, '10.0.0.1', 'node-test']);
    return user;
  }

  async today() { return (await this.one('select ojt_private.local_today()::text as d')).d; }
  async daysAgo(n) { return (await this.one(`select (ojt_private.local_today() - $1::int)::text as d`, [n])).d; }

  async setSetting(key, value) {
    await this.sql('update public.app_settings set value = $2::jsonb where key = $1', [key, JSON.stringify(value)]);
  }
}

/** Assert that a promise rejects and that the error message matches. */
export async function rejects(promise, pattern) {
  try { await promise; } catch (e) {
    if (pattern && !pattern.test(e.message)) throw new Error(`Expected error ${pattern}, got: ${e.message}`);
    return e;
  }
  throw new Error(`Expected rejection${pattern ? ' ' + pattern : ''}, but it succeeded`);
}
