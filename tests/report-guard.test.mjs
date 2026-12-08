// Tests the anti-fabrication guard used by the generate-report Edge Function.
// The .ts module is pure (no Deno/npm imports), so Node can load it directly.
import { describe, test } from 'node:test';
import assert from 'node:assert/strict';
import { REPORT_SCHEMA, SYSTEM_PROMPT, buildUserPrompt, allowedNumbers, guardText, sanitizeAiReport } from '../supabase/functions/_shared/report-guard.ts';

const logs = [
  { work_date: '2026-12-07', accomplishments: 'Fixed 3 validation bugs on the permit form', tasks: 'Code review with the team', skills: 'Regex', challenges: null, remarks: null },
  { work_date: '2026-12-08', accomplishments: 'Migrated the inventory database to PostgreSQL 16', tasks: null, skills: 'SQL migrations', challenges: 'Slow VPN', remarks: 'Supervisor approved the plan' },
];

describe('Prompt', () => {
  test('sends only the intern’s own text — no hours, names or totals', () => {
    const p = buildUserPrompt(logs, '2026-12-07', '2026-12-13');
    assert.match(p, /Fixed 3 validation bugs/);
    assert.match(p, /<logs>[\s\S]*<\/logs>/);
    assert.doesNotMatch(p, /rendered|credited|minutes|hours/i);
  });
  test('system prompt forbids numbers/hours and treats logs as data', () => {
    assert.match(SYSTEM_PROMPT, /hours/i);
    assert.match(SYSTEM_PROMPT, /data/i);
  });
  test('output schema is strict JSON with the expected fields', () => {
    assert.equal(REPORT_SCHEMA.type, 'object');
    assert.equal(REPORT_SCHEMA.additionalProperties, false);
    assert.deepEqual([...REPORT_SCHEMA.required].sort(), ['accomplishments', 'challenges', 'daily', 'observations', 'skills', 'summary']);
  });
});

describe('Guard', () => {
  const allowed = allowedNumbers(logs);
  const logText = logs.map((l) => [l.accomplishments, l.tasks, l.skills, l.challenges, l.remarks].filter(Boolean).join(' ')).join(' ');
  test('numbers the intern wrote are allowed', () => {
    for (const n of ['3', '16', '2026-12-07']) assert.ok(allowed.has(n), n);
    for (const n of ['12', '07', '2026']) assert.ok(!allowed.has(n), `date fragment ${n} must not be allowed`);
  });
  test('drops sentences with invented numbers or durations, keeps the rest', () => {
    const { text, removed } = guardText('The intern fixed 3 validation bugs. They worked 42 hours this week. Productivity rose by 30%. The database was migrated.', allowed, logText);
    assert.equal(removed, 2);
    assert.match(text, /fixed 3 validation bugs/);
    assert.match(text, /database was migrated/);
    assert.doesNotMatch(text, /42|30%/);
  });
  test('a duration not stated in the logs is removed even with allowed digits', () => {
    const { removed } = guardText('The migration took 3 days.', allowed, logText);
    assert.equal(removed, 1);
  });
});

describe('sanitizeAiReport', () => {
  test('rejects invented dates, fills missing days from the logs, de-duplicates lists', () => {
    const raw = {
      summary: 'A productive week. The intern rendered 40 hours.',
      accomplishments: ['Fixed validation bugs', 'fixed validation bugs!', 'Completed 12 tickets'],
      skills: ['Regex'], challenges: ['Slow VPN'], observations: [],
      daily: [{ date: '2026-12-07', activities: 'Fixed form validation.' }, { date: '2026-12-09', activities: 'Invented day.' }],
    };
    const { report, removed } = sanitizeAiReport(raw, logs);
    assert.equal(report.summary, 'A productive week.');
    assert.deepEqual(report.accomplishments, ['Fixed validation bugs']);
    assert.deepEqual(report.daily.map((d) => d.date), ['2026-12-07', '2026-12-08']);
    assert.equal(report.daily[1].activities, logs[1].accomplishments);
    assert.ok(removed >= 2);
  });
  test('survives garbage model output', () => {
    for (const bad of [null, 'text', 42, [], { daily: 'x', accomplishments: 'y' }]) {
      const { report } = sanitizeAiReport(bad, logs);
      assert.equal(report.daily.length, 2);
      assert.deepEqual(report.accomplishments, []);
    }
  });
});
