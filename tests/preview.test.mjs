// The in-memory Preview backend (used only when OJT_CONFIG is empty) must enforce the same
// business rules as the database, so the demo never teaches users a workflow that the
// real backend would reject. Loaded straight from index.html.
import { describe, test, beforeEach } from 'node:test';
import assert from 'node:assert/strict';
import { loadBackends } from './helpers/browser.mjs';

const W = loadBackends();
let be;
const today = () => W.OJTCore.todayIn('Asia/Manila');
const as = async (pin) => { await be.lock(); await be.login(pin); return be.me(); };
beforeEach(() => { be = W.createBackend(); });

describe('Preview backend selection', () => {
  test('empty OJT_CONFIG → preview mode, never Supabase', () => assert.equal(be.mode, 'preview'));
  test('status reports preview', async () => assert.equal((await be.status()).preview, true));
});

describe('PIN sign-in', () => {
  test('correct PIN signs in the right member; wrong PIN is rejected', async () => {
    await assert.rejects(be.login('0000'), /didn’t match/);
    await be.login('7364');
    assert.equal((await be.me()).display_name, 'Jamie');
  });
  test('5 failures trigger a cooldown even for the correct PIN', async () => {
    for (let i = 0; i < 5; i++) await assert.rejects(be.login('9999'));
    await assert.rejects(be.login('4821'), (e) => e.code === 'rate_limited' && e.retryAfter > 0);
  });
  test('locked session cannot read data', async () => {
    await be.login('4821'); await be.lock();
    await assert.rejects(be.myLogs(), (e) => e.sessionEnded === true);
  });
});

describe('Logs', () => {
  test('one log per day unless multiple shifts are allowed', async () => {
    await as('5193');
    const d = W.OJTCore.addDays(today(), -60);
    await be.saveLog({ work_date: d, time_in: '08:00', break_start: '12:00', break_end: '13:00', time_out: '17:00', accomplishments: 'A', submit: true });
    await assert.rejects(be.saveLog({ work_date: d, time_in: '18:00', time_out: '20:00', accomplishments: 'B' }), /already have a log/);
  });
  test('future dates are rejected', async () => {
    await as('5193');
    await assert.rejects(be.saveLog({ work_date: W.OJTCore.addDays(today(), 1), time_in: '08:00', time_out: '17:00', accomplishments: 'x' }), /future/);
  });
  test('submit requires time out and accomplishments; submitted logs are locked', async () => {
    await as('5193');
    const d = W.OJTCore.addDays(today(), -61);
    const draft = await be.saveLog({ work_date: d, time_in: '08:00', accomplishments: '' });
    await assert.rejects(be.submitLog(draft.id), /time out/);
    const filled = await be.saveLog({ id: draft.id, work_date: d, time_in: '08:00', time_out: '17:00', accomplishments: '' });
    await assert.rejects(be.submitLog(filled.id), /accomplishments/);
    const sub = await be.saveLog({ id: draft.id, work_date: d, time_in: '08:00', time_out: '17:00', accomplishments: 'Done', submit: true });
    assert.equal(sub.status, 'SUBMITTED');
    assert.equal(sub.credited_minutes, 480);
    await assert.rejects(be.saveLog({ id: sub.id, work_date: d, time_in: '07:00', time_out: '17:00', accomplishments: 'Done' }), /correction/);
    await assert.rejects(be.deleteDraft(sub.id), /drafts/);
  });
  test('corrections need a reason, keep a revision snapshot and cannot change the date', async () => {
    await as('5193');
    const d = W.OJTCore.addDays(today(), -62);
    const l = await be.saveLog({ work_date: d, time_in: '08:00', time_out: '17:00', accomplishments: 'Done', submit: true });
    await assert.rejects(be.correctLog(l.id, { work_date: d, time_in: '08:00', time_out: '18:00', accomplishments: 'Done' }, 'no'), /at least 5/);
    await assert.rejects(be.correctLog(l.id, { work_date: W.OJTCore.addDays(d, -1), time_in: '08:00', time_out: '18:00', accomplishments: 'Done' }, 'Wrong date'), /date/);
    const c = await be.correctLog(l.id, { work_date: d, time_in: '08:00', time_out: '18:30', accomplishments: 'Done' }, 'Stayed late');
    assert.equal(c.status, 'CORRECTED');
    assert.equal(c.overtime_minutes, 150);   // 08:00–18:30 with no break = 630 min, 150 past 8 h
    const revs = await be.revisions(l.id);
    assert.equal(revs.length, 1);
    assert.equal(revs[0].snapshot.time_out, '17:00:00');
  });
});

describe('Money', () => {
  test('balances across all members always sum to zero', async () => {
    await as('4821');
    const sum = (await be.balances()).reduce((s, b) => s + b.net_cents, 0);
    assert.equal(sum, 0);
  });
  test('only the recipient can confirm; confirmed payments are final', async () => {
    const jamie = await as('7364');
    const alex = (await be.members()).find((m) => m.display_name === 'Alex');
    const p = await be.createPayment({ recipient_id: alex.id, amount_cents: 1234, method: 'Cash', client_request_id: W.uuid() });
    await assert.rejects(be.respondPayment(p.id, 'CONFIRM'), /Only the recipient/);
    await as('4821');
    await be.respondPayment(p.id, 'CONFIRM');
    await assert.rejects(be.respondPayment(p.id, 'DISPUTE', 'changed my mind'), /already confirmed/);
    await as('7364');
    await assert.rejects(be.cancelPayment(p.id), /Only pending or disputed/);
    assert.ok(jamie.id);
  });
  test('idempotent create: retrying with the same client_request_id does not double-charge', async () => {
    await as('7364');
    const alex = (await be.members()).find((m) => m.display_name === 'Alex');
    const req = W.uuid();
    const a = await be.createPayment({ recipient_id: alex.id, amount_cents: 777, method: 'Cash', client_request_id: req });
    const b = await be.createPayment({ recipient_id: alex.id, amount_cents: 777, method: 'Cash', client_request_id: req });
    assert.equal(a.id, b.id);
  });
  test('reversal requires the other party’s approval and restores balances', async () => {
    await as('7364');
    const alex = (await be.members()).find((m) => m.display_name === 'Alex');
    const before = Object.fromEntries((await be.balances()).map((b) => [b.display_name, b.net_cents]));
    const p = await be.createPayment({ recipient_id: alex.id, amount_cents: 5000, method: 'GCash', client_request_id: W.uuid() });
    await as('4821'); await be.respondPayment(p.id, 'CONFIRM');
    await as('7364');
    const adj = await be.requestAdjustment({ kind: 'REVERSAL', payment_id: p.id, reason: 'Sent to the wrong person' });
    await assert.rejects(be.respondAdjustment(adj.id, true), /cannot approve your own/);
    await as('4821'); await be.respondAdjustment(adj.id, true);
    const after = Object.fromEntries((await be.balances()).map((b) => [b.display_name, b.net_cents]));
    assert.equal(after.Jamie, before.Jamie);
    assert.equal(after.Alex, before.Alex);
  });
  test('expenses split to the exact centavo and individual expenses stay private', async () => {
    const chris = await as('3047');
    const e = await be.createExpense({ title: 'Load', category: 'Communication', amount_cents: 101, expense_date: today(), payer_id: chris.id, split_method: 'INDIVIDUAL', participants: [{ user_id: chris.id }], client_request_id: W.uuid() });
    assert.equal(e.expense_splits[0].share_cents, 101);
    await as('7364');
    assert.ok(!(await be.expenses()).some((x) => x.id === e.id), 'a member cannot see another member’s individual expense');
  });
});

describe('Admin', () => {
  test('members cannot use admin functions', async () => {
    await as('7364');
    await assert.rejects(be.adminUsers(), /Administrator/);
    await assert.rejects(be.adminSettings({ required_hours: 1 }), /Administrator/);
  });
  test('weak and duplicate PINs are rejected; generated PINs are strong and unique', async () => {
    await as('4821');
    await assert.rejects(be.adminCreateUser({ display_name: 'Weak', pin: '1111' }), /too easy/);
    await assert.rejects(be.adminCreateUser({ display_name: 'Dup', pin: '7364' }), /already assigned/);
    await assert.rejects(be.adminCreateUser({ display_name: 'jamie' }), /already exists/);
    const r = await be.adminCreateUser({ display_name: 'Morgan' });
    assert.match(r.pin, /^\d{4}$/);
    await be.lock(); await be.login(r.pin);
    assert.equal((await be.me()).display_name, 'Morgan');
  });
  test('admins cannot demote or deactivate themselves', async () => {
    const me = await as('4821');
    await assert.rejects(be.adminUpdateUser(me.id, { role: 'member' }), /yourself/);
  });
});
