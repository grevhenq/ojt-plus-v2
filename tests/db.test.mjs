// Database-level tests: the real migration on a real PostgreSQL engine (PGlite).
// Everything here exercises the same RLS policies, triggers and RPCs that the
// deployed Supabase project uses. Run: cd tests && npm test
import { test, describe, before } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { bootDb, rejects, pinLookup } from './helpers/db.mjs';

let db, admin, alex, jamie, taylor;

before(async () => {
  db = await bootDb();
  admin  = await db.createUser('Admin', '9999', { role: 'admin' });
  alex   = await db.createUser('Alex', '1234', { actor: admin });
  jamie  = await db.createUser('Jamie', '5678', { actor: admin });
  taylor = await db.createUser('Taylor', '9012', { actor: admin });
});

const log = (u, p) => db.asOne(u, 'select * from public.save_ojt_log($1::jsonb)', [JSON.stringify(p)]);

// ---------------------------------------------------------------------------
describe('Privileges: deny by default', () => {
  test('anon cannot read any table', async () => {
    for (const t of ['users', 'ojt_logs', 'payments', 'expenses', 'weekly_reports', 'audit_logs', 'app_settings', 'user_sessions']) {
      await rejects(db.anon(`select * from public.${t}`), /permission denied/);
    }
  });
  test('anon cannot call any RPC', async () => {
    await rejects(db.anon('select public.me()'), /permission denied/);
    await rejects(db.anon('select * from public.group_overview()'), /permission denied/);
    await rejects(db.anon(`select public.svc_pin_login('x','y','1234')`), /permission denied/);
  });
  test('authenticated members cannot call service-role functions', async () => {
    await rejects(db.as(alex, `select public.svc_pin_login('x',$1,'1234')`, [pinLookup('1234')]), /permission denied/);
    await rejects(db.as(alex, `select public.svc_set_pin($1,'x','1111',$1)`, [alex.id]), /permission denied/);
    await rejects(db.as(alex, `select public.svc_create_user('Evil','x','1111','admin',null,'{}')`), /permission denied/);
  });
  test('members cannot read users, sessions or PIN hashes directly', async () => {
    await rejects(db.as(alex, 'select pin_hash from public.users'), /permission denied/);
    await rejects(db.as(alex, 'select * from public.user_sessions'), /permission denied/);
    await rejects(db.as(alex, 'select * from public.pin_attempts'), /permission denied/);
  });
  test('members cannot write financial tables directly', async () => {
    await rejects(db.as(alex, `insert into public.payments(sender_id,recipient_id,amount_cents,payment_date,method,client_request_id)
                               values ($1,$2,100,current_date,'Cash',gen_random_uuid())`, [jamie.id, alex.id]), /permission denied/);
    await rejects(db.as(alex, `update public.expenses set amount_cents = 1`), /permission denied/);
    await rejects(db.as(alex, `delete from public.payments`), /permission denied/);
    await rejects(db.as(alex, `insert into public.ojt_logs(user_id, work_date, time_in) values ($1, current_date, '08:00')`, [alex.id]), /permission denied/);
  });
  test('PINs are stored only as bcrypt hash + HMAC lookup, never raw', async () => {
    const rows = await db.sql('select pin_hash, pin_lookup from public.users');
    for (const r of rows) {
      assert.match(r.pin_hash, /^\$2[aby]\$10\$/);
      assert.match(r.pin_lookup, /^[0-9a-f]{64}$/);
      for (const pin of ['9999', '1234', '5678', '9012']) {
        assert.ok(!r.pin_hash.includes(pin) && r.pin_lookup !== pin);
      }
    }
  });
});

// ---------------------------------------------------------------------------
describe('PIN authentication & rate limiting', () => {
  const login = (ip, pin, name = null) =>
    db.service('select public.svc_pin_login($1,$2,$3,$4) as r', [ip, pinLookup(pin), pin, name]).then((x) => x[0].r);

  test('fresh installs default to the stronger display-name + PIN mode', async () => {
    assert.equal((await db.one(`select value #>> '{}' as v from public.app_settings where key = 'login_mode'`)).v, 'name_and_pin');
    assert.equal((await login('20.0.0.9', '5678')).ok, false, 'a PIN alone is not enough');
    assert.equal((await login('20.0.0.9', '5678', 'Jamie')).ok, true);
    await db.sql('delete from public.pin_attempts');
    await db.setSetting('login_mode', 'pin_only');   // the remaining tests exercise PIN-only mode explicitly
  });

  test('correct PIN authenticates the correct user', async () => {
    const r = await login('20.0.0.1', '5678');
    assert.equal(r.ok, true);
    assert.equal(r.user_id, jamie.id);
    assert.equal(r.display_name, 'Jamie');
  });
  test('incorrect PIN is rejected with remaining attempts', async () => {
    const r = await login('20.0.0.2', '0000');
    assert.deepEqual([r.ok, r.error, r.remaining], [false, 'invalid_pin', 4]);
  });
  test('malformed PINs are rejected without counting', async () => {
    assert.equal((await login('20.0.0.3', '12a4')).error, 'invalid_format');
  });
  test('5 failures from one IP trigger a temporary lockout — even for a correct PIN', async () => {
    const ip = '20.0.0.4';
    for (let i = 0; i < 5; i++) assert.equal((await login(ip, '0001')).error, 'invalid_pin');
    const r = await login(ip, '1234');
    assert.equal(r.error, 'rate_limited');
    assert.ok(r.retry_after > 0 && r.retry_after <= 900);
    assert.equal((await login('20.0.0.5', '1234')).ok, true, 'other IPs unaffected');
  });
  test('lockout expires after the window', async () => {
    await db.sql(`update public.pin_attempts set created_at = created_at - interval '16 minutes'
                  where ip_hash = encode(extensions.digest('20.0.0.4','sha256'),'hex')`);
    assert.equal((await login('20.0.0.4', '1234')).ok, true);
  });
  test('global limiter stops distributed guessing (IP rotation)', async () => {
    await db.sql('delete from public.pin_attempts');
    for (let i = 0; i < 30; i++) await login(`30.0.${i}.1`, '0002');
    const r = await login('30.9.9.9', '1234');
    assert.equal(r.error, 'global_rate_limited');
    await db.sql('delete from public.pin_attempts');
  });
  test('name+PIN mode: wrong name fails, per-user escalating lockout', async () => {
    await db.setSetting('login_mode', 'name_and_pin');
    try {
      assert.equal((await login('40.0.0.1', '1234', 'Jamie')).ok, false, 'PIN of another user');
      assert.equal((await login('40.0.0.1', '1234', 'alex')).ok, true, 'case-insensitive name');
      await db.sql('delete from public.pin_attempts');
      for (let i = 0; i < 5; i++) await login(`41.0.0.${i}`, '0003', 'Taylor');
      const r = await login('41.0.9.9', '9012', 'Taylor');
      assert.equal(r.error, 'account_locked');
      assert.ok(r.retry_after > 0 && r.retry_after <= 300);
    } finally {
      await db.setSetting('login_mode', 'pin_only');
      await db.sql('delete from public.pin_attempts');
    }
  });
  test('deactivated users cannot log in and lose their sessions', async () => {
    const tmp = await db.createUser('Temp', '4444', { actor: admin });
    assert.ok((await db.asOne(tmp, 'select public.me() as m')).m.id);
    await db.as(admin, `select public.admin_update_user($1, '{"is_active":false}')`, [tmp.id]);
    assert.equal((await login('50.0.0.1', '4444')).ok, false);
    await rejects(db.as(tmp, 'select public.me()'), /session has ended/);
  });
  test('PIN uniqueness is enforced', async () => {
    await rejects(db.createUser('Dup', '1234', { actor: admin }), /already assigned/);
  });
  test('PIN reset changes the PIN and revokes existing sessions', async () => {
    const u = await db.createUser('Resetme', '3333', { actor: admin });
    await db.sql('select public.svc_set_pin($1,$2,$3,$4)', [u.id, pinLookup('3334'), '3334', admin.id]);
    assert.equal((await login('60.0.0.1', '3333')).ok, false);
    assert.equal((await login('60.0.0.1', '3334')).ok, true);
    await rejects(db.as(u, 'select public.me()'), /session has ended/);
  });
  test('only admins may be named as the actor of user creation / PIN reset', async () => {
    await rejects(db.sql(`select public.svc_create_user('X',$1,'7777','member',$2,'{}')`, [pinLookup('7777'), alex.id]), /Administrator/);
    await rejects(db.sql(`select public.svc_set_pin($1,$2,'7777',$1)`, [alex.id, pinLookup('7777')]), /Administrator/);
  });
  test('bootstrap is impossible once users exist', async () => {
    await rejects(db.sql(`select public.svc_create_user('Boot',$1,'8888','admin',null,'{}')`, [pinLookup('8888')]), /already been completed/);
  });
});

// ---------------------------------------------------------------------------
describe('Sessions', () => {
  test('a JWT without a registered session gets nothing', async () => {
    const ghost = { ...alex, sessionId: randomUUID() };
    await rejects(db.as(ghost, 'select public.me()'), /session has ended/);
    assert.equal((await db.as(ghost, 'select * from public.ojt_logs')).length, 0);
  });
  test('a forged JWT for a non-member (e.g. a self sign-up) gets nothing', async () => {
    const stranger = { authId: randomUUID(), sessionId: randomUUID() };
    await rejects(db.as(stranger, 'select public.me()'), /session has ended/);
    assert.equal((await db.as(stranger, 'select * from public.expenses')).length, 0);
  });
  test('expired sessions are rejected', async () => {
    const u = await db.createUser('Expiry', '2222', { actor: admin });
    await db.sql(`update public.user_sessions set expires_at = now() - interval '1 second' where auth_session_id = $1`, [u.sessionId]);
    await rejects(db.as(u, 'select public.me()'), /session has ended/);
  });
  test('lock/logout revokes the session immediately', async () => {
    const u = await db.createUser('Locker', '2223', { actor: admin });
    await db.as(u, 'select public.revoke_current_session()');
    await rejects(db.as(u, 'select public.me()'), /session has ended/);
  });
  test('admin can revoke another user’s sessions', async () => {
    const u = await db.createUser('Revoked', '2224', { actor: admin });
    await db.as(admin, 'select public.admin_revoke_sessions($1)', [u.id]);
    await rejects(db.as(u, 'select public.me()'), /session has ended/);
  });
});

// ---------------------------------------------------------------------------
describe('OJT logs: time calculation and workflow', () => {
  test('rendered hours deduct breaks', async () => {
    const d = await db.daysAgo(10);
    const r = await log(alex, { work_date: d, time_in: '08:00', break_start: '12:00', break_end: '13:00', time_out: '17:00', accomplishments: 'Built the login page' });
    assert.deepEqual([r.break_minutes, r.rendered_minutes, r.credited_minutes, r.overtime_minutes, r.status], [60, 480, 480, 0, 'DRAFT']);
  });
  test('overtime beyond the standard day is separated from credited hours', async () => {
    const r = await log(alex, { work_date: await db.daysAgo(11), time_in: '07:00', time_out: '18:00', accomplishments: 'Deployment' });
    assert.deepEqual([r.rendered_minutes, r.credited_minutes, r.overtime_minutes], [660, 480, 180]);
  });
  test('credit_overtime setting credits all rendered time', async () => {
    await db.setSetting('credit_overtime', true);
    try {
      const r = await log(alex, { work_date: await db.daysAgo(12), time_in: '07:00', time_out: '18:00', accomplishments: 'x' });
      assert.deepEqual([r.credited_minutes, r.overtime_minutes], [660, 180], 'overtime is still reported, but fully credited');
    } finally { await db.setSetting('credit_overtime', false); }
  });
  test('overnight shifts across midnight work, including breaks after midnight', async () => {
    const r = await log(jamie, { work_date: await db.daysAgo(10), time_in: '22:00', break_start: '01:00', break_end: '01:30', time_out: '06:00', accomplishments: 'Night ops' });
    assert.deepEqual([r.break_minutes, r.rendered_minutes], [30, 450]);
  });
  test('invalid entries are rejected', async () => {
    const d = await db.daysAgo(13);
    await rejects(log(jamie, { work_date: d, time_in: '08:00', time_out: '08:00' }), /different from time in/);
    await rejects(log(jamie, { work_date: d, time_in: '08:00', break_start: '07:00', break_end: '07:30', time_out: '17:00' }), /within the shift/);
    await rejects(log(jamie, { work_date: d, time_in: '08:00', break_start: '13:00', break_end: '12:00', time_out: '17:00' }), /within the shift/);
    await rejects(log(jamie, { work_date: d, time_in: '08:00', break_start: '12:00', time_out: '17:00' }), /both break/);
    await rejects(log(jamie, { work_date: d, time_in: '08:00', break_start: '08:00', break_end: '17:00', time_out: '17:00' }), /greater than zero/);
    const tomorrow = (await db.one(`select (ojt_private.local_today() + 1)::text d`)).d;
    await rejects(log(jamie, { work_date: tomorrow, time_in: '08:00', time_out: '17:00' }), /future/);
  });
  test('duplicate daily logs are blocked unless multiple shifts are enabled', async () => {
    const d = await db.daysAgo(14);
    await log(taylor, { work_date: d, time_in: '08:00', time_out: '12:00', accomplishments: 'AM' });
    await rejects(log(taylor, { work_date: d, time_in: '13:00', time_out: '17:00' }), /already have a log/);
    await db.setSetting('allow_multiple_shifts', true);
    try {
      const pm = await log(taylor, { work_date: d, time_in: '13:00', time_out: '17:00', accomplishments: 'PM' });
      assert.equal(pm.shift_no, 2);
      await rejects(log(taylor, { work_date: d, time_in: '11:00', time_out: '14:00' }), /overlaps/);
    } finally { await db.setSetting('allow_multiple_shifts', false); }
  });
  test('an overnight shift blocks an overlapping shift on the next day', async () => {
    const d1 = await db.daysAgo(16), d2 = await db.daysAgo(15);
    await log(taylor, { work_date: d1, time_in: '22:00', time_out: '06:00', accomplishments: 'Night' });
    await rejects(log(taylor, { work_date: d2, time_in: '05:00', time_out: '09:00' }), /overlaps/);
  });
  test('“clock in” drafts may omit time out; submit requires it', async () => {
    const r = await log(jamie, { work_date: await db.today(), time_in: '08:00' });
    assert.equal(r.time_out, null);
    await rejects(db.as(jamie, 'select public.submit_ojt_log($1)', [r.id]), /time out/);
    const done = await log(jamie, { id: r.id, work_date: r.work_date, time_in: '08:00', time_out: '17:00', break_start: '12:00', break_end: '13:00', accomplishments: 'Clocked out', submit: true });
    assert.deepEqual([done.status, done.rendered_minutes], ['SUBMITTED', 480]);
  });
  test('submitted logs change only through edit/delete RPCs — never by direct SQL', async () => {
    const r = await log(alex, { work_date: await db.daysAgo(20), time_in: '08:00', time_out: '17:00', accomplishments: 'Original', submit: true });
    await rejects(log(alex, { id: r.id, work_date: r.work_date, time_in: '08:00', time_out: '18:00', accomplishments: 'Edited' }), /already submitted/);
    await rejects(db.sql(`update public.ojt_logs set accomplishments = 'tampered' where id = $1`, [r.id]), /locked/);
    await rejects(db.sql(`delete from public.ojt_logs where id = $1`, [r.id]), /delete_ojt_log/);
    await rejects(db.as(alex, 'select public.delete_draft_log($1)', [r.id]), /Only your own drafts/);
  });
  test('owners can delete any of their logs, with its edit history; others cannot', async () => {
    const r = await log(alex, { work_date: await db.daysAgo(23), time_in: '08:00', time_out: '17:00', accomplishments: 'To delete', submit: true });
    await db.as(alex, 'select public.correct_ojt_log($1,$2::jsonb,$3)', [r.id, JSON.stringify({ work_date: r.work_date, time_in: '08:00', time_out: '16:00', accomplishments: 'Edited' }), '']);
    await rejects(db.as(jamie, 'select public.delete_ojt_log($1)', [r.id]), /Only your own/);
    await db.as(alex, 'select public.delete_ojt_log($1)', [r.id]);
    assert.equal((await db.sql('select * from public.ojt_logs where id = $1', [r.id])).length, 0);
    assert.equal((await db.sql('select * from public.ojt_log_revisions where log_id = $1', [r.id])).length, 0);
  });
  test('correction workflow keeps the original in an append-only revision', async () => {
    const r = await log(alex, { work_date: await db.daysAgo(21), time_in: '08:00', time_out: '17:00', accomplishments: 'Typo here', submit: true });
    const c = await db.asOne(alex, 'select * from public.correct_ojt_log($1,$2::jsonb,$3)',
      [r.id, JSON.stringify({ work_date: r.work_date, time_in: '08:00', time_out: '16:00', accomplishments: 'Fixed typo' }), 'Left one hour early']);
    assert.deepEqual([c.status, c.revision, c.rendered_minutes, c.accomplishments], ['CORRECTED', 1, 480, 'Fixed typo']);
    const rev = await db.asOne(alex, 'select * from public.ojt_log_revisions where log_id = $1', [r.id]);
    assert.equal(rev.snapshot.accomplishments, 'Typo here');
    assert.equal(rev.snapshot.time_out, '17:00:00');
    await rejects(db.sql('update public.ojt_log_revisions set reason = $1 where log_id = $2', ['hacked', r.id]), /append-only/);
    const moved = await db.asOne(alex, 'select * from public.correct_ojt_log($1,$2::jsonb,$3)',
      [r.id, JSON.stringify({ work_date: await db.daysAgo(22), time_in: '08:00', time_out: '16:00', accomplishments: 'x' }), '']);
    assert.equal(moved.revision, 2);
    assert.ok(new Date(moved.work_date).getTime() !== new Date(r.work_date).getTime(), 'date moved');
    assert.equal((await db.asOne(alex, 'select reason from public.ojt_log_revisions where log_id = $1 and revision = 2', [r.id])).reason, 'Edited by the intern');
  });
  test('drafts can be deleted by their owner only', async () => {
    const r = await log(alex, { work_date: await db.daysAgo(30), time_in: '08:00' });
    await rejects(db.as(jamie, 'select public.delete_draft_log($1)', [r.id]), /Only your own/);
    await db.as(alex, 'select public.delete_draft_log($1)', [r.id]);
  });
});

// ---------------------------------------------------------------------------
describe('Privacy & data isolation', () => {
  test('users only ever see their own logs, revisions and reports', async () => {
    const mine = await db.as(jamie, 'select distinct user_id from public.ojt_logs');
    assert.deepEqual(mine.map((r) => r.user_id), [jamie.id]);
    const theirs = await db.as(jamie, 'select * from public.ojt_logs where user_id = $1', [alex.id]);
    assert.equal(theirs.length, 0);
    assert.equal((await db.as(jamie, 'select * from public.ojt_log_revisions')).length, 0);
  });
  test('administrators cannot read private log text either', async () => {
    assert.equal((await db.as(admin, 'select * from public.ojt_logs where user_id <> $1', [admin.id])).length, 0);
  });
  test('weekly reports: owner-only read/write; cannot write as someone else', async () => {
    const content = JSON.stringify({ sections: [] });
    const [r] = await db.as(alex, `insert into public.weekly_reports(user_id, period_start, period_end, title, content)
                                   values ($1, current_date - 6, current_date, 'Week', $2::jsonb) returning id`, [alex.id, content]);
    assert.equal((await db.as(jamie, 'select * from public.weekly_reports where id = $1', [r.id])).length, 0);
    assert.equal((await db.as(jamie, `update public.weekly_reports set title = 'pwned' where id = $1 returning id`, [r.id])).length, 0);
    assert.equal((await db.as(jamie, `delete from public.weekly_reports where id = $1 returning id`, [r.id])).length, 0);
    await rejects(db.as(jamie, `insert into public.weekly_reports(user_id, period_start, period_end, title, content)
                                values ($1, current_date, current_date, 'Fake', '{}'::jsonb)`, [alex.id]), /row-level security/);
    assert.equal((await db.asOne(alex, 'select title from public.weekly_reports where id = $1', [r.id])).title, 'Week');
  });
  test('shared dashboard exposes aggregates only (no log text)', async () => {
    const rows = await db.as(jamie, 'select * from public.group_overview()');
    const cols = Object.keys(rows[0]);
    assert.ok(!cols.some((c) => /accomplish|task|skill|challenge|remark/.test(c)), cols.join());
    const a = rows.find((r) => r.user_id === alex.id);
    const truth = await db.one(`select sum(credited_minutes)::int c, sum(rendered_minutes)::int r, count(distinct work_date)::int d
                                from public.ojt_logs where user_id = $1 and status <> 'DRAFT'`, [alex.id]);
    assert.deepEqual([Number(a.credited_minutes), Number(a.rendered_minutes), Number(a.days_logged)], [truth.c, truth.r, truth.d]);
  });
  test('group calendar shows attendance, not content; drafts excluded', async () => {
    const d = await db.daysAgo(40);
    await log(taylor, { work_date: d, time_in: '08:00', time_out: '12:00' });   // draft only
    const rows = await db.as(alex, 'select * from public.group_calendar($1::date, $2::date)', [d, d]);
    assert.equal(rows.length, 0);
    assert.deepEqual(Object.keys((await db.as(alex, `select * from public.group_calendar(current_date - 60, current_date)`))[0]).sort(),
      ['avatar_color', 'display_name', 'user_id', 'work_date']);
  });
  test('admin RPCs refuse non-admins; admin role cannot be self-assigned', async () => {
    await rejects(db.as(alex, 'select * from public.admin_list_users()'), /Administrator/);
    await rejects(db.as(alex, `select public.admin_update_settings('{"required_hours":1}')`), /Administrator/);
    await rejects(db.as(alex, `select public.admin_update_user($1, '{"role":"admin"}')`, [alex.id]), /Administrator/);
    await rejects(db.as(alex, `insert into public.report_templates(name, sections) values ('x','[]')`), /row-level security/);
    await rejects(db.as(alex, `select public.update_my_profile('{"role":"admin"}')`).then(async () => {
      if ((await db.asOne(alex, 'select public.me() m')).m.is_admin) throw new Error('escalated');
      throw new Error('ignored');
    }), /ignored/);
  });
  test('admin settings are validated and audited', async () => {
    await rejects(db.as(admin, `select public.admin_update_settings('{"required_hours":"lots"}')`), /must be a number/);
    await rejects(db.as(admin, `select public.admin_update_settings('{"bogus":1}')`), /Unknown setting/);
    await rejects(db.as(admin, `select public.admin_update_settings('{"login_mode":"password"}')`), /Login mode/);
    await db.as(admin, `select public.admin_update_settings('{"required_hours":486}')`);
    assert.equal((await db.asOne(alex, 'select public.me() m')).m.required_hours, 486);
    await db.as(admin, `select public.admin_update_settings('{"required_hours":300}')`);
    assert.ok((await db.as(admin, `select * from public.audit_logs where action = 'admin.settings_update'`)).length >= 2);
    assert.equal((await db.as(alex, 'select * from public.audit_logs')).length, 0, 'members cannot read audit log');
  });
  test('an admin cannot demote or deactivate themselves (no lock-out)', async () => {
    await rejects(db.as(admin, `select public.admin_update_user($1,'{"role":"member"}')`, [admin.id]), /yourself/);
  });
});

// ---------------------------------------------------------------------------
describe('Shared expenses & split allocation', () => {
  const expense = (u, p) => db.asOne(u, 'select * from public.create_expense($1::jsonb)', [JSON.stringify({
    title: 'Test', category: 'Food', expense_date: p.expense_date ?? '2026-01-05', client_request_id: randomUUID(), ...p })]);
  const splits = (u, id) => db.as(u, 'select user_id, share_cents::int s, percent_bp from public.expense_splits where expense_id = $1 order by user_id::text', [id]);
  const parts = (...us) => us.map((u) => ({ user_id: u.id }));

  test('equal split: ₱100.00 / 3 reconciles exactly (34+33+33 centavos rule)', async () => {
    const e = await expense(alex, { amount_cents: 10000, split_method: 'EQUAL', participants: parts(alex, jamie, taylor) });
    const s = await splits(alex, e.id);
    assert.equal(s.reduce((a, r) => a + r.s, 0), 10000);
    assert.deepEqual(s.map((r) => r.s).sort(), [3333, 3333, 3334]);
    const sorted = [alex.id, jamie.id, taylor.id].sort();
    assert.equal(s.find((r) => r.user_id === sorted[0]).s, 3334, 'extra centavo goes to lowest user id');
  });
  test('percentage split uses largest remainder and sums exactly', async () => {
    const e = await expense(alex, { amount_cents: 99999, split_method: 'PERCENT',
      participants: [{ user_id: alex.id, percent_bp: 3333 }, { user_id: jamie.id, percent_bp: 3333 }, { user_id: taylor.id, percent_bp: 3334 }] });
    const s = await splits(alex, e.id);
    assert.equal(s.reduce((a, r) => a + r.s, 0), 99999);
  });
  test('percentages must total 100%', async () => {
    await rejects(expense(alex, { amount_cents: 1000, split_method: 'PERCENT',
      participants: [{ user_id: alex.id, percent_bp: 5000 }, { user_id: jamie.id, percent_bp: 4000 }] }), /exactly 100%/);
  });
  test('custom split must equal the total; no zero/negative shares', async () => {
    await rejects(expense(alex, { amount_cents: 1000, split_method: 'CUSTOM',
      participants: [{ user_id: alex.id, share_cents: 600 }, { user_id: jamie.id, share_cents: 300 }] }), /total ₱9.00 but the expense is ₱10.00/);
    await rejects(expense(alex, { amount_cents: 1000, split_method: 'CUSTOM',
      participants: [{ user_id: alex.id, share_cents: 1100 }, { user_id: jamie.id, share_cents: -100 }] }), /positive/);
    const e = await expense(alex, { amount_cents: 1000, split_method: 'CUSTOM',
      participants: [{ user_id: alex.id, share_cents: 650 }, { user_id: jamie.id, share_cents: 350 }] });
    assert.deepEqual((await splits(alex, e.id)).map((r) => r.s).sort(), [350, 650]);
  });
  test('individual expense: one person, hidden from uninvolved members', async () => {
    const e = await expense(jamie, { amount_cents: 2500, split_method: 'INDIVIDUAL', participants: parts(jamie) });
    assert.equal((await db.as(taylor, 'select * from public.expenses where id = $1', [e.id])).length, 0);
    assert.equal((await db.as(jamie, 'select * from public.expenses where id = $1', [e.id])).length, 1);
    await rejects(expense(jamie, { amount_cents: 2500, split_method: 'INDIVIDUAL', participants: parts(jamie, alex) }), /exactly one/);
  });
  test('invalid amounts and participants are rejected', async () => {
    await rejects(expense(alex, { amount_cents: 0, split_method: 'EQUAL', participants: parts(alex) }), /greater than zero/);
    await rejects(expense(alex, { amount_cents: -5, split_method: 'EQUAL', participants: parts(alex) }), /greater than zero/);
    await rejects(expense(alex, { amount_cents: 100, split_method: 'EQUAL', participants: [] }), /at least one/);
    await rejects(expense(alex, { amount_cents: 100, split_method: 'EQUAL', participants: [{ user_id: alex.id }, { user_id: alex.id }] }), /only be listed once/);
    await rejects(expense(alex, { amount_cents: 100, split_method: 'EQUAL', participants: [{ user_id: randomUUID() }] }), /active member/);
  });
  test('splits must reconcile at commit, even for direct SQL', async () => {
    await rejects(db.sql(`with e as (insert into public.expenses(title,category,amount_cents,expense_date,payer_id,split_method,created_by,client_request_id)
                         values ('raw','Food',1000,current_date,$1,'CUSTOM',$1,gen_random_uuid()) returning id)
                         insert into public.expense_splits(expense_id,user_id,share_cents) select id,$1,999 from e`, [alex.id]), /must equal the expense amount/);
  });
  test('retries with the same client_request_id do not duplicate', async () => {
    const req = randomUUID();
    const p = { amount_cents: 600, split_method: 'EQUAL', participants: parts(alex, jamie), client_request_id: req };
    const a = await expense(alex, p), b = await expense(alex, p);
    assert.equal(a.id, b.id);
    assert.equal(Number((await db.one('select count(*) n from public.expenses where client_request_id = $1', [req])).n), 1);
  });
  test('expenses and splits are immutable; only voiding is allowed (with reason, by creator/payer/admin)', async () => {
    const e = await expense(alex, { amount_cents: 3000, split_method: 'EQUAL', participants: parts(alex, jamie) });
    await rejects(db.sql('update public.expenses set amount_cents = 1 where id = $1', [e.id]), /cannot be edited/);
    await rejects(db.sql('delete from public.expenses where id = $1', [e.id]), /cannot be deleted/);
    await rejects(db.sql('update public.expense_splits set share_cents = 0 where expense_id = $1', [e.id]), /append-only/);
    await rejects(db.as(taylor, 'select public.void_expense($1, $2)', [e.id, 'not mine at all']), /Only the creator/);
    await rejects(db.as(alex, 'select public.void_expense($1, $2)', [e.id, 'no']), /at least 5/);
    const v = await db.asOne(alex, 'select * from public.void_expense($1, $2)', [e.id, 'Entered twice by mistake']);
    assert.equal(v.status, 'VOIDED');
    await rejects(db.as(admin, 'select public.void_expense($1, $2)', [e.id, 'again please']), /final/);
    const n = await db.as(jamie, `select * from public.notifications where kind = 'expense.voided' and entity_id = $1`, [e.id]);
    assert.equal(n.length, 1);
  });
  test('receipt path must be in the uploader’s own folder', async () => {
    await rejects(expense(alex, { amount_cents: 100, split_method: 'EQUAL', participants: parts(alex), receipt_path: `${jamie.id}/x.jpg` }), /own folder/);
    await rejects(expense(alex, { amount_cents: 100, split_method: 'EQUAL', participants: parts(alex), receipt_path: `${alex.id}/../../etc` }), /own folder/);
  });
});

// ---------------------------------------------------------------------------
describe('Payments, confirmations, balances and adjustments', () => {
  let g; // isolated group for exact balance arithmetic
  const pay = (u, p) => db.asOne(u, 'select * from public.create_payment($1::jsonb)', [JSON.stringify({ method: 'GCash', client_request_id: randomUUID(), ...p })]);
  const balances = async (u) => Object.fromEntries((await db.as(u, 'select * from public.group_balances()')).map((r) => [r.user_id, r]));
  const net = (b, u) => Number(b[u.id].net_cents);

  before(async () => {
    // Fresh database so balances are exact and independent of other suites.
    db = await bootDb();
    admin = await db.createUser('Admin', '9999', { role: 'admin' });
    g = { a: await db.createUser('Ana', '1111', { actor: admin }), b: await db.createUser('Ben', '2222', { actor: admin }),
          c: await db.createUser('Cai', '3333', { actor: admin }) };
    await db.as(admin, `select public.admin_update_user($1,'{"is_active":false}')`, [admin.id]).catch(() => {});
  });

  test('balances: payer is owed, participants owe, everything sums to zero', async () => {
    const { a, b, c } = g;
    await db.asOne(a, 'select public.create_expense($1::jsonb)', [JSON.stringify({ title: 'Lunch', category: 'Food', amount_cents: 30000,
      expense_date: '2026-01-05', split_method: 'EQUAL', participants: [{ user_id: a.id }, { user_id: b.id }, { user_id: c.id }], client_request_id: randomUUID() })]);
    const bal = await balances(b);
    assert.deepEqual([net(bal, a), net(bal, b), net(bal, c)], [20000, -10000, -10000]);
    assert.equal(Number(bal[a.id].paid_for_group_cents), 30000);
    assert.equal(Number(bal[a.id].share_cents), 10000);
    assert.equal(Object.values(bal).reduce((s, r) => s + Number(r.net_cents), 0), 0);
  });
  test('a pending payment does NOT settle anything', async () => {
    const p = await pay(g.b, { recipient_id: g.a.id, amount_cents: 10000 });
    assert.equal(p.status, 'PENDING');
    const bal = await balances(g.a);
    assert.equal(net(bal, g.b), -10000);
    assert.equal(Number(bal[g.b.id].pending_out_cents), 10000);
    assert.equal(Number(bal[g.a.id].pending_in_cents), 10000);
    g.p1 = p;
  });
  test('recipient is notified; only the recipient can confirm', async () => {
    const n = await db.as(g.a, `select * from public.notifications where entity_id = $1`, [g.p1.id]);
    assert.equal(n[0].kind, 'payment.pending');
    assert.equal((await db.as(g.c, `select * from public.notifications where entity_id = $1`, [g.p1.id])).length, 0);
    await rejects(db.as(g.b, `select public.respond_payment($1,'CONFIRM')`, [g.p1.id]), /Only the recipient/);
    await rejects(db.as(g.c, `select public.respond_payment($1,'CONFIRM')`, [g.p1.id]), /Only the recipient/);
  });
  test('payments are visible only to the two parties', async () => {
    assert.equal((await db.as(g.c, 'select * from public.payments where id = $1', [g.p1.id])).length, 0);
    assert.equal((await db.as(g.a, 'select * from public.payments where id = $1', [g.p1.id])).length, 1);
  });
  test('confirmation settles the balance and locks the record permanently', async () => {
    const r = await db.asOne(g.a, `select * from public.respond_payment($1,'CONFIRM')`, [g.p1.id]);
    assert.equal(r.status, 'CONFIRMED');
    const bal = await balances(g.c);
    assert.deepEqual([net(bal, g.a), net(bal, g.b), net(bal, g.c)], [10000, 0, -10000]);
    // Immutable — even for the database owner (SQL editor / service role):
    await rejects(db.sql('update public.payments set amount_cents = 1 where id = $1', [g.p1.id]), /locked/);
    await rejects(db.sql(`update public.payments set status = 'PENDING' where id = $1`, [g.p1.id]), /locked/);
    await rejects(db.sql('update public.payments set created_at = now() - interval \'1 year\' where id = $1', [g.p1.id]), /locked/);
    await rejects(db.sql('delete from public.payments where id = $1', [g.p1.id]), /cannot be deleted/);
    await rejects(db.as(g.a, `select public.respond_payment($1,'DISPUTE','changed my mind')`, [g.p1.id]), /already confirmed/);
    await rejects(db.as(g.b, `select public.cancel_payment($1,'oops')`, [g.p1.id]), /Only pending or disputed/);
  });
  test('pending payments cannot have their amount or parties edited either', async () => {
    const p = await pay(g.c, { recipient_id: g.a.id, amount_cents: 500 });
    await rejects(db.sql('update public.payments set amount_cents = 5000 where id = $1', [p.id]), /cannot be changed/);
    await rejects(db.sql('update public.payments set recipient_id = $2 where id = $1', [p.id, g.b.id]), /cannot be changed/);
    await db.as(g.c, `select public.cancel_payment($1,'wrong amount')`, [p.id]);
  });
  test('dispute → sender cancels; disputed payments never count', async () => {
    const p = await pay(g.c, { recipient_id: g.a.id, amount_cents: 4000 });
    await rejects(db.as(g.a, `select public.respond_payment($1,'DISPUTE','')`, [p.id]), /why you are disputing/);
    const d = await db.asOne(g.a, `select * from public.respond_payment($1,'DISPUTE','Nothing arrived in GCash')`, [p.id]);
    assert.equal(d.status, 'DISPUTED');
    assert.equal(net(await balances(g.a), g.c), -10000);
    const c = await db.asOne(g.c, `select * from public.cancel_payment($1,'Will resend')`, [p.id]);
    assert.equal(c.status, 'CANCELLED');
    const hist = await db.as(g.c, 'select decision from public.payment_confirmations where payment_id = $1 order by id', [p.id]);
    assert.deepEqual(hist.map((h) => h.decision), ['DISPUTED', 'CANCELLED']);
  });
  test('duplicate and concurrent submissions are prevented', async () => {
    const req = randomUUID();
    const [x, y] = await Promise.all([pay(g.c, { recipient_id: g.b.id, amount_cents: 777, client_request_id: req }),
                                      pay(g.c, { recipient_id: g.b.id, amount_cents: 777, client_request_id: req })]);
    assert.equal(x.id, y.id);
    await rejects(pay(g.c, { recipient_id: g.b.id, amount_cents: 777 }), /same pending payment/);
    const z = await pay(g.c, { recipient_id: g.b.id, amount_cents: 777, allow_duplicate: true });
    assert.notEqual(z.id, x.id);
    for (const id of [x.id, z.id]) await db.as(g.c, `select public.cancel_payment($1,'test cleanup')`, [id]);
  });
  test('cannot pay yourself, zero, or a future date', async () => {
    await rejects(pay(g.a, { recipient_id: g.a.id, amount_cents: 100 }), /yourself/);
    await rejects(pay(g.a, { recipient_id: g.b.id, amount_cents: 0 }), /greater than zero/);
    await rejects(pay(g.a, { recipient_id: g.b.id, amount_cents: 100, payment_date: '2999-01-01' }), /future/);
  });
  test('reversal: requires the other party’s approval, preserves the original, restores balances', async () => {
    const adj = await db.asOne(g.b, `select * from public.request_adjustment($1::jsonb)`,
      [JSON.stringify({ kind: 'REVERSAL', payment_id: g.p1.id, reason: 'Sent to the wrong person' })]);
    assert.deepEqual([adj.from_user_id, adj.to_user_id, Number(adj.amount_cents), adj.status], [g.a.id, g.b.id, 10000, 'PENDING']);
    assert.equal(net(await balances(g.a), g.b), 0, 'pending adjustment has no effect');
    await rejects(db.as(g.b, 'select public.respond_adjustment($1, true)', [adj.id]), /own request/);
    await rejects(db.as(g.c, 'select public.respond_adjustment($1, true)', [adj.id]), /other party/);
    await rejects(db.as(g.a, `select public.request_adjustment($1::jsonb)`,
      [JSON.stringify({ kind: 'REVERSAL', payment_id: g.p1.id, reason: 'Second reversal attempt' })]), /already pending/);
    await db.as(g.a, `select public.respond_adjustment($1, true, 'Yes, refunded')`, [adj.id]);
    const bal = await balances(g.c);
    assert.deepEqual([net(bal, g.a), net(bal, g.b), net(bal, g.c)], [20000, -10000, -10000]);
    const orig = await db.asOne(g.a, 'select status, amount_cents::int a from public.payments where id = $1', [g.p1.id]);
    assert.deepEqual([orig.status, orig.a], ['CONFIRMED', 10000], 'original payment untouched');
    await rejects(db.sql(`update public.payment_adjustments set amount_cents = 1 where id = $1`, [adj.id]), /locked/);
    await rejects(db.sql(`delete from public.payment_adjustments where id = $1`, [adj.id]), /cannot be deleted/);
  });
  test('correction adjustments between the payment parties', async () => {
    const p = await pay(g.c, { recipient_id: g.a.id, amount_cents: 10000 });
    await db.as(g.a, `select public.respond_payment($1,'CONFIRM')`, [p.id]);
    await rejects(db.as(g.c, `select public.request_adjustment($1::jsonb)`, [JSON.stringify({ kind: 'CORRECTION', payment_id: p.id,
      from_user_id: g.a.id, to_user_id: g.b.id, amount_cents: 100, reason: 'Wrong people' })]), /same two people/);
    const adj = await db.asOne(g.c, `select * from public.request_adjustment($1::jsonb)`, [JSON.stringify({ kind: 'CORRECTION', payment_id: p.id,
      from_user_id: g.a.id, to_user_id: g.c.id, amount_cents: 1500, reason: 'I only owed ₱85, A returned ₱15' })]);
    await db.as(g.a, 'select public.respond_adjustment($1, true)', [adj.id]);
    const bal = await balances(g.a);
    // Cai: -10000 (lunch) + 10000 (paid) - 1500 (refund received) = -1500 ; Ana: 20000 - 10000 + 1500 = 11500
    assert.deepEqual([net(bal, g.a), net(bal, g.c)], [11500, -1500]);
    assert.equal(Object.values(bal).reduce((s, r) => s + Number(r.net_cents), 0), 0);
  });
  test('voided expenses drop out of balances', async () => {
    const e = await db.asOne(g.b, 'select * from public.create_expense($1::jsonb)', [JSON.stringify({ title: 'Taxi', category: 'Transportation',
      amount_cents: 600, expense_date: '2026-01-06', split_method: 'EQUAL', participants: [{ user_id: g.a.id }, { user_id: g.b.id }], client_request_id: randomUUID() })]);
    const before = net(await balances(g.a), g.b);
    await db.as(g.b, 'select public.void_expense($1, $2)', [e.id, 'Was a personal ride']);
    assert.equal(net(await balances(g.a), g.b), before - 300);
  });
  test('notifications are private to their owner and can be marked read', async () => {
    const mine = await db.as(g.a, 'select * from public.notifications');
    assert.ok(mine.length > 0 && mine.every((n) => n.user_id === g.a.id));
    const n = await db.asOne(g.a, 'select public.mark_notifications_read() as n');
    assert.ok(n.n > 0);
    assert.equal((await db.as(g.a, 'select * from public.notifications where read_at is null')).length, 0);
  });
  test('audit log is append-only and records financial rows', async () => {
    const rows = await db.sql(`select * from public.audit_logs where entity_type = 'payments'`);
    assert.ok(rows.length > 0);
    await rejects(db.sql('update public.audit_logs set action = $1', ['x']), /append-only/);
    await rejects(db.sql('delete from public.audit_logs'), /append-only/);
  });
  test('group activity feed contains shared summaries only', async () => {
    const feed = await db.as(g.c, 'select * from public.group_activity(50)');
    assert.ok(feed.length > 0);
    assert.ok(feed.every((f) => typeof f.summary === 'string' && !/Night ops|Typo/.test(f.summary)));
  });
});

// ---------------------------------------------------------------------------
describe('Storage policies (receipts & payment proofs)', () => {
  let s;
  before(async () => {
    db = await bootDb();
    const adm = await db.createUser('Admin', '9999', { role: 'admin' });
    s = { a: await db.createUser('Ana', '1111', { actor: adm }), b: await db.createUser('Ben', '2222', { actor: adm }),
          c: await db.createUser('Cai', '3333', { actor: adm }) };
  });
  const put = (u, bucket, name) => db.as(u, 'insert into storage.objects(bucket_id, name) values ($1, $2) returning name', [bucket, name]);
  const see = async (u, bucket, name) => (await db.as(u, 'select 1 from storage.objects where bucket_id = $1 and name = $2', [bucket, name])).length === 1;

  test('buckets are private with type and size limits', async () => {
    const b = await db.sql('select id, public, file_size_limit::int l, allowed_mime_types m from storage.buckets order by id');
    assert.deepEqual(b.map((x) => [x.id, x.public, x.l]), [['payment-proofs', false, 10485760], ['receipts', false, 10485760]]);
    assert.deepEqual(b[0].m, ['image/jpeg', 'image/png', 'application/pdf']);
  });
  test('uploads only into your own folder', async () => {
    await put(s.a, 'receipts', `${s.a.id}/r1.jpg`);
    await rejects(put(s.a, 'receipts', `${s.b.id}/evil.jpg`), /row-level security/);
    await rejects(put(s.a, 'receipts', `evil.jpg`), /row-level security/);
  });
  test('shared-expense receipts are visible to members; unattached uploads are not', async () => {
    assert.equal(await see(s.b, 'receipts', `${s.a.id}/r1.jpg`), false);
    await db.as(s.a, 'select public.create_expense($1::jsonb)', [JSON.stringify({ title: 'Ink', category: 'Supplies', amount_cents: 500,
      expense_date: '2026-01-05', split_method: 'EQUAL', participants: [{ user_id: s.a.id }, { user_id: s.b.id }],
      receipt_path: `${s.a.id}/r1.jpg`, client_request_id: randomUUID() })]);
    assert.equal(await see(s.b, 'receipts', `${s.a.id}/r1.jpg`), true);
    assert.equal(await see(s.c, 'receipts', `${s.a.id}/r1.jpg`), true, 'shared expense ⇒ group-visible');
  });
  test('payment proofs are visible only to sender and recipient', async () => {
    await put(s.a, 'payment-proofs', `${s.a.id}/proof.png`);
    await db.as(s.a, 'select public.create_payment($1::jsonb)', [JSON.stringify({ recipient_id: s.b.id, amount_cents: 250, method: 'GCash',
      proof_path: `${s.a.id}/proof.png`, client_request_id: randomUUID() })]);
    assert.equal(await see(s.b, 'payment-proofs', `${s.a.id}/proof.png`), true);
    assert.equal(await see(s.c, 'payment-proofs', `${s.a.id}/proof.png`), false);
  });
  test('attached files cannot be deleted; orphans can be cleaned up by their owner', async () => {
    const del = (u, b, n) => db.as(u, 'delete from storage.objects where bucket_id = $1 and name = $2 returning name', [b, n]);
    assert.equal((await del(s.a, 'receipts', `${s.a.id}/r1.jpg`)).length, 0);
    await put(s.a, 'receipts', `${s.a.id}/orphan.jpg`);
    assert.equal((await del(s.b, 'receipts', `${s.a.id}/orphan.jpg`)).length, 0);
    assert.equal((await del(s.a, 'receipts', `${s.a.id}/orphan.jpg`)).length, 1);
  });
});
