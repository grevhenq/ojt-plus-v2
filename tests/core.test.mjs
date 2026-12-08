// Unit tests for the pure OJTCore module, loaded straight from index.html.
import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { loadCore } from './helpers/browser.mjs';

const C = loadCore();
const plain = (x) => JSON.parse(JSON.stringify(x));   // normalise objects created in the vm realm
const A = '00000000-0000-4000-8000-00000000000a', B = '00000000-0000-4000-8000-00000000000b', D = '00000000-0000-4000-8000-00000000000d';

describe('Shift calculation', () => {
  test('standard day with lunch break', () => {
    assert.deepEqual(plain(C.computeShift('08:00', '12:00', '13:00', '17:00')), { span: 540, breakMinutes: 60, rendered: 480, overnight: false });
  });
  test('no break', () => assert.equal(C.computeShift('09:15', null, null, '12:45').rendered, 210));
  test('overnight shift crosses midnight', () => {
    assert.deepEqual(plain(C.computeShift('22:00', '02:00', '02:30', '06:00')), { span: 480, breakMinutes: 30, rendered: 450, overnight: true });
  });
  test('break ending exactly at time out counts', () => assert.equal(C.computeShift('08:00', '16:00', '17:00', '17:00').rendered, 480));
  test('accepts HH:MM:SS from the database', () => assert.equal(C.computeShift('08:00:00', '12:00:00', '13:00:00', '17:00:00').rendered, 480));
  for (const [label, args, msg] of [
    ['equal in/out', ['08:00', null, null, '08:00'], /different/],
    ['missing time out', ['08:00', null, null, null], /required/],
    ['only break start', ['08:00', '12:00', null, '17:00'], /both/],
    ['break outside shift', ['08:00', '18:00', '18:30', '17:00'], /within the shift/],
    ['break end before start', ['08:00', '13:00', '12:00', '17:00'], /within the shift/],
    ['break covers entire shift', ['08:00', '08:00', '17:00', '17:00'], /greater than zero/],
  ]) test(`rejects: ${label}`, () => assert.throws(() => C.computeShift(...args), msg));
});

describe('Credited vs rendered hours', () => {
  test('overtime beyond the standard day is not credited by default', () => assert.deepEqual(plain(C.creditFor(570, 0, 480, false)), { overtime: 90, credited: 480 }));
  test('credit_overtime counts everything but still reports overtime', () => assert.deepEqual(plain(C.creditFor(570, 0, 480, true)), { overtime: 90, credited: 570 }));
  test('second shift on the same day only gets the remaining standard time', () => assert.deepEqual(plain(C.creditFor(240, 300, 480, false)), { overtime: 60, credited: 180 }));
  test('other shifts already over the standard day → all overtime', () => assert.deepEqual(plain(C.creditFor(120, 600, 480, false)), { overtime: 120, credited: 0 }));
});

describe('Money parsing and formatting (integer centavos)', () => {
  for (const [input, cents] of [['250', 25000], ['250.5', 25050], ['250.05', 25005], ['₱1,234.56', 123456], ['PHP 99', 9900], ['.5', 50], ['0.01', 1]])
    test(`parse ${JSON.stringify(input)} → ${cents}`, () => assert.equal(C.parsePesoToCents(input), cents));
  for (const bad of ['', 'abc', '1.234', '-5', '1e3', '12.3.4', '10000000000'])
    test(`reject ${JSON.stringify(bad)}`, () => assert.equal(C.parsePesoToCents(bad), null));
  test('no floating-point drift on classic cases', () => {
    assert.equal(C.parsePesoToCents('0.29'), 29);
    assert.equal(C.parsePesoToCents('1.15'), 115);
    assert.equal(C.parsePesoToCents('4.35'), 435);
  });
  test('percent → basis points', () => {
    assert.equal(C.parsePercentToBp('33.33'), 3333);
    assert.equal(C.parsePercentToBp('100'), 10000);
    assert.equal(C.parsePercentToBp('100.01'), null);
    assert.equal(C.parsePercentToBp('1.234'), null);
  });
  test('format', () => {
    assert.equal(C.formatPeso(123456), '₱1,234.56');
    assert.equal(C.formatPeso(-5), '−₱0.05');
    assert.equal(C.formatPeso(100, { sign: true }), '+₱1.00');
    assert.equal(C.formatPeso(0, { sign: true }), '₱0.00');
  });
});

describe('Split allocation', () => {
  const sum = (r) => r.reduce((s, x) => s + x.share_cents, 0);
  test('equal split gives leftover centavos to lowest user ids, deterministic regardless of input order', () => {
    const r1 = plain(C.allocateSplit(100, 'EQUAL', [{ user_id: D }, { user_id: A }, { user_id: B }]));
    const r2 = plain(C.allocateSplit(100, 'EQUAL', [{ user_id: B }, { user_id: D }, { user_id: A }]));
    assert.deepEqual(r1, r2);
    assert.deepEqual(r1.map((x) => [x.user_id, x.share_cents]), [[A, 34], [B, 33], [D, 33]]);
  });
  test('percent split uses largest remainder and always reconciles', () => {
    const r = plain(C.allocateSplit(41750, 'PERCENT', [{ user_id: A, percent_bp: 4000 }, { user_id: B, percent_bp: 3000 }, { user_id: D, percent_bp: 3000 }]));
    assert.deepEqual(r.map((x) => x.share_cents), [16700, 12525, 12525]);
    assert.equal(sum(r), 41750);
    const odd = plain(C.allocateSplit(1, 'PERCENT', [{ user_id: A, percent_bp: 3333 }, { user_id: B, percent_bp: 3333 }, { user_id: D, percent_bp: 3334 }]));
    assert.equal(sum(odd), 1);
    assert.equal(odd.find((x) => x.share_cents === 1).user_id, D);
  });
  test('randomised: every method always sums exactly to the amount', () => {
    let seed = 42; const rnd = () => (seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648;
    const ids = [A, B, D, '00000000-0000-4000-8000-0000000000ff', 'ffffffff-0000-4000-8000-000000000001'];
    for (let i = 0; i < 2000; i++) {
      const n = 1 + Math.floor(rnd() * ids.length), amount = 1 + Math.floor(rnd() * 5_000_000);
      const ps = ids.slice(0, n).map((user_id) => ({ user_id }));
      assert.equal(sum(C.allocateSplit(amount, 'EQUAL', ps)), amount);
      let left = 10000;
      const pct = ps.map((p, k) => { const bp = k === n - 1 ? left : Math.max(1, Math.min(left - (n - 1 - k), Math.floor(rnd() * left))); left -= bp; return { ...p, percent_bp: bp }; });
      if (pct.every((p) => p.percent_bp >= 1)) assert.equal(sum(C.allocateSplit(amount, 'PERCENT', pct)), amount);
    }
  });
  test('custom split must match the amount exactly', () => {
    assert.throws(() => C.allocateSplit(1000, 'CUSTOM', [{ user_id: A, share_cents: 500 }, { user_id: B, share_cents: 499 }]), /total/);
    assert.equal(sum(C.allocateSplit(1000, 'CUSTOM', [{ user_id: A, share_cents: 500 }, { user_id: B, share_cents: 500 }])), 1000);
  });
  test('rejects invalid input', () => {
    assert.throws(() => C.allocateSplit(0, 'EQUAL', [{ user_id: A }]), /greater than zero/);
    assert.throws(() => C.allocateSplit(10.5, 'EQUAL', [{ user_id: A }]), /greater than zero/);
    assert.throws(() => C.allocateSplit(100, 'EQUAL', [{ user_id: A }, { user_id: A.toUpperCase() }]), /once/);
    assert.throws(() => C.allocateSplit(100, 'PERCENT', [{ user_id: A, percent_bp: 5000 }, { user_id: B, percent_bp: 4000 }]), /100%/);
    assert.throws(() => C.allocateSplit(100, 'INDIVIDUAL', [{ user_id: A }, { user_id: B }]), /exactly one/);
    assert.throws(() => C.allocateSplit(100, 'WHATEVER', [{ user_id: A }]), /Unknown/);
  });
});

describe('Settle-up suggestions', () => {
  test('clears all balances with at most n-1 transfers', () => {
    const nets = { [A]: 39475, [B]: -8000, [D]: -12525, x: -18950 };
    const s = plain(C.suggestSettlements(nets));
    assert.ok(s.length <= 3);
    const after = { ...nets };
    for (const t of s) { after[t.from] += t.cents; after[t.to] -= t.cents; }
    assert.ok(Object.values(after).every((v) => v === 0));
  });
  test('nothing to do when everyone is settled', () => assert.deepEqual(plain(C.suggestSettlements({ [A]: 0, [B]: 0 })), []));
});

describe('Dates and analytics', () => {
  test('week starts on Monday', () => { assert.equal(C.weekStart('2026-12-08'), '2026-12-07'); assert.equal(C.weekStart('2026-12-13'), '2026-12-07'); });
  test('month end handles leap years', () => { assert.equal(C.monthEnd('2028-02-10'), '2028-02-29'); assert.equal(C.monthEnd('2026-02-10'), '2026-02-28'); });
  test('todayIn respects the configured timezone', () => {
    const t = new Date('2026-12-07T17:30:00Z');   // 01:30 on Dec 8 in Manila
    assert.equal(C.todayIn('Asia/Manila', t), '2026-12-08');
    assert.equal(C.todayIn('America/Los_Angeles', t), '2026-12-07');
  });
  test('streak skips weekends but breaks on a missed weekday', () => {
    assert.equal(C.currentStreak(['2026-12-04', '2026-12-07', '2026-12-08'], '2026-12-08'), 3);   // Fri, Mon, Tue
    assert.equal(C.currentStreak(['2026-12-03', '2026-12-07', '2026-12-08'], '2026-12-08'), 2);   // Fri missing
    assert.equal(C.currentStreak(['2026-12-07'], '2026-12-08'), 1);                               // today not yet logged
  });
  test('projected completion counts weekdays only', () => {
    const logs = ['2026-12-07', '2026-12-08'].map((d) => ({ work_date: d, credited_minutes: 480 }));
    assert.deepEqual(plain(C.projectCompletion(960, logs, '2026-12-08')), { done: false, date: '2026-12-10', perDay: 480 });
    assert.equal(C.projectCompletion(0, logs, '2026-12-08').done, true);
    assert.equal(C.projectCompletion(960, logs.slice(0, 1), '2026-12-08'), null);
  });
  test('next deadline', () => {
    assert.deepEqual(plain(C.nextDeadline('2026-12-08', 5, '17:00')), { date: '2026-12-11', time: '17:00' });
    assert.equal(C.nextDeadline('2026-12-08', null, '17:00'), null);
  });
});

describe('Report builder never invents facts', () => {
  const logs = [
    { work_date: '2026-12-07', shift_no: 1, time_in: '08:00:00', time_out: '17:00:00', rendered_minutes: 480, credited_minutes: 480, overtime_minutes: 0, accomplishments: 'Fixed login bug\nWrote tests', tasks: 'Code review', skills: 'Jest', challenges: '', remarks: '' },
    { work_date: '2026-12-08', shift_no: 1, time_in: '08:00:00', time_out: '18:30:00', rendered_minutes: 570, credited_minutes: 480, overtime_minutes: 90, accomplishments: 'Deployed the app', tasks: '', skills: 'Docker; Jest', challenges: 'Slow network', remarks: '' },
  ];
  const template = { id: 't1', name: 'T', institution: 'CSU', department: 'CoE', report_title: 'Weekly Report', footer_note: '',
    sections: [{ key: 'student_info', title: 'Student', enabled: true }, { key: 'daily_activities', title: 'Daily', enabled: true }, { key: 'total_hours', title: 'Hours', enabled: true },
      { key: 'skills', title: 'Skills', enabled: true }, { key: 'observations', title: 'Obs', enabled: false }, { key: 'reflection', title: 'Reflection', enabled: true }],
    signatories: [{ label: 'Prepared by', name: '{{student}}' }, { label: 'Noted by', name: '{{supervisor}}' }] };
  const student = { display_name: 'Ana', full_name: 'Ana Cruz', supervisor: 'Engr. Santos', school: 'CSU', program: 'BSIT', agency: 'ICT Office' };

  test('totals are exactly the sum of the logs', () => {
    const r = C.buildReport({ logs, template, student, periodStart: '2026-12-07', periodEnd: '2026-12-13' });
    assert.deepEqual(plain(r.totals), { rendered_minutes: 1050, credited_minutes: 960, overtime_minutes: 90, days: 2 });
    assert.deepEqual(plain(r.daily.map((d) => d.credited_minutes)), [480, 480]);
  });
  test('template order and enabled flags are respected; signatories are filled', () => {
    const r = C.buildReport({ logs, template, student, periodStart: '2026-12-07', periodEnd: '2026-12-13' });
    assert.deepEqual(r.sections.map((s) => s.key), ['student_info', 'daily_activities', 'total_hours', 'skills', 'reflection']);
    assert.deepEqual(plain(r.signatories), [{ label: 'Prepared by', name: 'Ana Cruz' }, { label: 'Noted by', name: 'Engr. Santos' }]);
    assert.match(r.sections.find((s) => s.key === 'skills').body, /Jest/);
    assert.equal((r.sections.find((s) => s.key === 'skills').body.match(/Jest/g) || []).length, 1, 'skills are de-duplicated');
    assert.equal(r.sections.find((s) => s.key === 'reflection').body, '', 'reflection is left for the student');
  });
  test('AI narrative is used for prose only — hours still come from logs', () => {
    const ai = { summary: 'A productive week.', accomplishments: ['Shipped auth'], skills: [], challenges: [], observations: [], daily: [{ date: '2026-12-07', activities: 'Fixed the login bug.' }] };
    const r = C.buildReport({ logs, template, student, periodStart: '2026-12-07', periodEnd: '2026-12-13', ai });
    assert.equal(r.daily[0].activities, 'Fixed the login bug.');
    assert.equal(r.daily[1].activities, 'Deployed the app.');
    assert.equal(r.totals.credited_minutes, 960);
  });
  test('plain-text export contains every enabled section', () => {
    const r = C.buildReport({ logs, template, student, periodStart: '2026-12-07', periodEnd: '2026-12-13' });
    const t = C.reportToText(r, 'Weekly Report');
    for (const s of ['STUDENT: ANA CRUZ'.toLowerCase(), 'daily', 'hours', 'skills', 'prepared by: ana cruz']) assert.ok(t.toLowerCase().includes(s), s);
    assert.ok(!t.includes('OBS'), 'disabled section omitted');
  });
});
