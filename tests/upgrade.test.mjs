// Upgrade path: a database that ran the original starter schema.sql →
// supabase/upgrade_from_starter.sql → the v2 migration. Nothing is lost, the old
// tables are unreachable from the API, and v2 works afterwards.
import { describe, test, before } from 'node:test';
import assert from 'node:assert/strict';
import { PGlite } from '@electric-sql/pglite';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import { btree_gist } from '@electric-sql/pglite/contrib/btree_gist';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { TestDb, MIGRATION, ROOT } from './helpers/db.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const read = (p) => readFileSync(p, 'utf8');
const UPGRADE = path.join(ROOT, 'supabase', 'upgrade_from_starter.sql');

describe('starter → v2 upgrade', () => {
  let db;
  before(async () => {
    const pg = new PGlite({ extensions: { pgcrypto, btree_gist } });
    await pg.exec(read(path.join(here, 'helpers', 'supabase-stub.sql')));
    await pg.exec(read(path.join(here, 'fixtures', 'starter_schema.sql')));
    db = new TestDb(pg);
    const [{ id }] = await db.sql(`insert into public.ojt_users(display_name, pin_hash) values ('Legacy', 'x') returning id`);
    await db.sql(`insert into public.ojt_logs(user_id, work_date, time_in, time_out, rendered_hours, accomplishment)
                  values ($1, '2026-11-02', '08:00', '17:00', 8, 'Legacy log')`, [id]);
  });

  test('the v2 migration alone refuses to run over the starter tables', async () => {
    // Run inside a savepoint-free probe: the migration is one transaction, so a failure leaves nothing behind.
    await assert.rejects(db.pg.exec(read(MIGRATION)));
    await db.pg.exec('rollback').catch(() => {});
    assert.equal((await db.one(`select to_regclass('public.user_sessions') as t`)).t, null);
  });

  test('upgrade moves every starter object into starter_backup', async () => {
    await db.pg.exec(read(UPGRADE));
    for (const t of ['ojt_users', 'ojt_logs', 'weekly_reports', 'expenses', 'expense_splits', 'payments', 'audit_logs', 'app_settings']) {
      assert.equal((await db.one(`select to_regclass('public.${t}') as t`)).t, null, `public.${t} gone`);
      assert.ok((await db.one(`select to_regclass('starter_backup.${t}') as t`)).t, `starter_backup.${t} kept`);
    }
    assert.equal((await db.one(`select to_regprocedure('public.confirm_payment(uuid,uuid)') as f`)).f, null);
    assert.equal((await db.one(`select accomplishment from starter_backup.ojt_logs`)).accomplishment, 'Legacy log');
  });

  test('API roles cannot read the backup', async () => {
    await assert.rejects(db.anon('select * from starter_backup.ojt_logs'), /permission denied/);
    await assert.rejects(db.as({ authId: '00000000-0000-0000-0000-000000000000', sessionId: null }, 'select * from starter_backup.ojt_users'), /permission denied/);
  });

  test('the v2 migration then installs cleanly and works', async () => {
    await db.pg.exec(read(MIGRATION));
    const admin = await db.createUser('Admin', '4821', { role: 'admin' });
    const { m } = await db.asOne(admin, 'select public.me() as m');
    assert.equal(m.display_name, 'Admin');
    assert.equal(m.role, 'admin');
    assert.equal((await db.one(`select n.nspname from pg_extension e join pg_namespace n on n.oid = e.extnamespace where extname = 'pgcrypto'`)).nspname, 'extensions', 'pgcrypto relocated');
    assert.equal((await db.one('select count(*)::int as n from starter_backup.ojt_logs')).n, 1, 'backup untouched');
  });

  test('re-running the upgrade on a v2 database is refused', async () => {
    await assert.rejects(db.pg.exec(read(UPGRADE)), /already installed/);
    await db.pg.exec('rollback').catch(() => {});
  });
});
