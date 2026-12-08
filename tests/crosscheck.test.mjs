// The browser (OJTCore) previews hours and splits; PostgreSQL is the authority.
// These tests prove both implementations agree on a wide grid of inputs, so what
// a user sees before saving is exactly what the database stores.
import { describe, test, before } from 'node:test';
import assert from 'node:assert/strict';
import { bootDb } from './helpers/db.mjs';
import { loadCore } from './helpers/browser.mjs';

const C = loadCore();
let db;
before(async () => { db = await bootDb(); });

const hhmm = (m) => `${String(Math.floor(m / 60) % 24).padStart(2, '0')}:${String(m % 60).padStart(2, '0')}`;
async function sqlShift(i, bs, be, o) {
  try {
    const r = await db.one('select * from ojt_private.compute_shift($1::time, $2::time, $3::time, $4::time)', [i, bs, be, o]);
    return { ok: true, span: r.span_minutes, brk: r.break_minutes, rendered: r.rendered_minutes };
  } catch (e) { return { ok: false, msg: e.message }; }
}
function jsShift(i, bs, be, o) {
  try { const r = C.computeShift(i, bs, be, o); return { ok: true, span: r.span, brk: r.breakMinutes, rendered: r.rendered }; }
  catch (e) { return { ok: false, msg: e.message }; }
}

describe('computeShift: JavaScript ≡ SQL', () => {
  test('grid of shifts, breaks and overnight cases', async () => {
    const times = [0, 45, 360, 480, 495, 720, 780, 1020, 1110, 1320, 1439];
    let n = 0, errs = 0;
    for (const i of times) for (const o of times) {
      const breaks = [[null, null], [hhmm((i + 60) % 1440), hhmm((i + 90) % 1440)], [hhmm(720), hhmm(780)], [hhmm((o + 1380) % 1440), hhmm(o)], [hhmm(o), hhmm((o + 30) % 1440)]];
      for (const [bs, be] of breaks) {
        const a = jsShift(hhmm(i), bs, be, hhmm(o)), b = await sqlShift(hhmm(i), bs, be, hhmm(o));
        assert.deepEqual(a, b, `in=${hhmm(i)} break=${bs}-${be} out=${hhmm(o)}`);
        n++; if (!a.ok) errs++;
      }
    }
    assert.ok(n > 500 && errs > 20 && errs < n, `exercised ${n} cases including ${errs} rejections`);
  });
});

describe('allocateSplit: JavaScript ≡ SQL', () => {
  const ids = ['0f8fad5b-d9cb-469f-a165-70867728950e', '7c9e6679-7425-40de-944b-e07fc1f90ae7', 'C56A4180-65AA-42EC-A945-5FD21DEC0538', '16fd2706-8baf-433b-82eb-8c7fada847da', 'a3bb189e-8bf9-3888-9912-ace4e6543002'];
  const sqlSplit = async (amount, method, parts) => {
    try {
      const rows = await db.sql('select user_id::text as user_id, share_cents::bigint as share_cents, percent_bp from ojt_private.allocate_split($1, $2, $3::jsonb) order by user_id::text', [amount, method, JSON.stringify(parts)]);
      return { ok: true, rows: rows.map((r) => [r.user_id, Number(r.share_cents), r.percent_bp]) };
    } catch (e) { return { ok: false, msg: e.message }; }
  };
  const jsSplit = (amount, method, parts) => {
    try { return { ok: true, rows: JSON.parse(JSON.stringify(C.allocateSplit(amount, method, parts).map((r) => [r.user_id, r.share_cents, r.percent_bp]))) }; }
    catch (e) { return { ok: false, msg: e.message }; }
  };
  test('randomised EQUAL / PERCENT / CUSTOM / INDIVIDUAL cases agree to the centavo', async () => {
    let seed = 7; const rnd = () => (seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648;
    let n = 0;
    for (let k = 0; k < 400; k++) {
      const count = 1 + Math.floor(rnd() * ids.length);
      const amount = [1, 2, 3, 99, 100, 101, 41750, 128000, 999999999][Math.floor(rnd() * 9)] + (k % 3);
      const people = ids.slice(0, count);
      // EQUAL
      const eq = people.map((user_id) => ({ user_id }));
      assert.deepEqual(jsSplit(amount, 'EQUAL', eq), await sqlSplit(amount, 'EQUAL', eq), `EQUAL ${amount}/${count}`);
      // PERCENT (sums to 100%)
      let left = 10000;
      const pc = people.map((user_id, i) => { const bp = i === count - 1 ? left : 1 + Math.floor(rnd() * (left - (count - i))); left -= bp; return { user_id, percent_bp: bp }; });
      if (pc.every((p) => p.percent_bp >= 1)) assert.deepEqual(jsSplit(amount, 'PERCENT', pc), await sqlSplit(amount, 'PERCENT', pc), `PERCENT ${amount} ${JSON.stringify(pc)}`);
      // CUSTOM (valid when amount allows ≥1 centavo each)
      if (amount >= count) {
        let rest = amount;
        const cu = people.map((user_id, i) => { const c = i === count - 1 ? rest : 1 + Math.floor(rnd() * (rest - (count - i))); rest -= c; return { user_id, share_cents: c }; });
        assert.deepEqual(jsSplit(amount, 'CUSTOM', cu), await sqlSplit(amount, 'CUSTOM', cu), 'CUSTOM');
      }
      // INDIVIDUAL
      assert.deepEqual(jsSplit(amount, 'INDIVIDUAL', [{ user_id: people[0] }]), await sqlSplit(amount, 'INDIVIDUAL', [{ user_id: people[0] }]), 'INDIVIDUAL');
      n += 4;
    }
    assert.ok(n >= 1600);
  });
  test('both reject the same invalid inputs', async () => {
    const cases = [
      [100, 'PERCENT', [{ user_id: ids[0], percent_bp: 5000 }, { user_id: ids[1], percent_bp: 4999 }]],
      [100, 'CUSTOM', [{ user_id: ids[0], share_cents: 60 }, { user_id: ids[1], share_cents: 50 }]],
      [100, 'INDIVIDUAL', [{ user_id: ids[0] }, { user_id: ids[1] }]],
      [100, 'EQUAL', [{ user_id: ids[0] }, { user_id: ids[0] }]],
      [100, 'EQUAL', []],
    ];
    for (const [a, m, p] of cases) {
      const x = jsSplit(a, m, p), y = await sqlSplit(a, m, p);
      assert.equal(x.ok, false, `JS should reject ${m}`); assert.equal(y.ok, false, `SQL should reject ${m}`);
    }
  });
});
