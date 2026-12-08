// Static checks on the shipped index.html: nothing secret is published, third-party
// scripts are pinned with Subresource Integrity, and no inline handlers bypass escaping.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';

const html = readFileSync(new URL('../index.html', import.meta.url), 'utf8');

test('no service-role keys, AI keys, database passwords or JWTs in the page', () => {
  const forbidden = {
    'Supabase secret key (sb_secret_…)': /sb_secret_[A-Za-z0-9_-]{8,}/,
    'Anthropic API key': /sk-ant-[A-Za-z0-9_-]{8,}/,
    'any JWT (legacy anon/service_role keys are JWTs; the config ships empty)': /eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\./,
    'Postgres connection string with password': /postgres(ql)?:\/\/[^\s'"@]+:[^\s'"@]+@/i,
    'hard-coded API key assignment': /(api[_-]?key|secret|password)\s*[:=]\s*['"][A-Za-z0-9_\-]{16,}['"]/i,
  };
  for (const [what, re] of Object.entries(forbidden)) assert.ok(!re.test(html), `found ${what}`);
});

test('deploy config is a valid, empty JSON block (Preview mode) until the deployer fills it in', () => {
  const m = html.match(/<script type="application\/json" id="ojt-config">([\s\S]*?)<\/script>/);
  assert.ok(m, 'config block exists');
  const cfg = JSON.parse(m[1]);
  assert.deepEqual(Object.keys(cfg).sort(), ['supabaseAnonKey', 'supabaseUrl']);
  assert.equal(cfg.supabaseUrl, '');
  assert.equal(cfg.supabaseAnonKey, '');
});

test('every external script and stylesheet carries SRI + crossorigin', () => {
  const tags = html.match(/<(script|link)\b[^>]*\b(src|href)=["']https?:\/\/[^>]*>/gi) ?? [];
  for (const t of tags) {
    if (/rel=["']?(preconnect|dns-prefetch)/i.test(t)) continue;
    assert.match(t, /integrity=["']sha(256|384|512)-/, t);
    assert.match(t, /crossorigin=/, t);
  }
  const lazy = [...html.matchAll(/loadScript\(\s*['"]https?:[^'"]+['"]\s*,\s*['"]([^'"]*)['"]/g)];
  for (const [, sri] of lazy) assert.match(sri, /^sha(256|384|512)-/, 'lazy-loaded scripts are pinned');
});

test('no inline event-handler attributes in the markup', () => {
  const m = html.match(/\son(click|load|error|input|change|submit|keydown|focus|blur)\s*=\s*["'][^"']{0,60}/i);
  assert.equal(m?.[0] ?? null, null, 'inline handlers are blocked by the CSP and bypass escaping');
});

test('CSP pins every inline script by hash and allows no unsafe-inline/eval scripts', () => {
  const csp = html.match(/http-equiv="Content-Security-Policy" content="([^"]+)"/)?.[1];
  assert.ok(csp, 'CSP meta present');
  const scriptSrc = csp.split(';').map((d) => d.trim()).find((d) => d.startsWith('script-src'));
  assert.doesNotMatch(scriptSrc, /unsafe-inline|unsafe-eval|\*/);
  for (const d of ["object-src 'none'", "base-uri 'none'", "form-action 'none'"]) assert.ok(csp.includes(d), d);
  const inline = [...html.matchAll(/<script(?: id="[^"]*")?>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
  assert.ok(inline.length >= 8);
  for (const body of inline) {
    const h = `'sha256-${createHash('sha256').update(body).digest('base64')}'`;
    assert.ok(scriptSrc.includes(h), `inline script starting ${JSON.stringify(body.slice(0, 40))} is hashed`);
  }
});

test('viewport allows safe areas and is not zoom-locked', () => {
  const vp = html.match(/<meta name="viewport" content="([^"]+)"/)?.[1] ?? '';
  assert.match(vp, /viewport-fit=cover/);
  assert.doesNotMatch(vp, /user-scalable=no|maximum-scale=1(?!\d)/);
});

test('root schema.sql is identical to the migration (single source of truth)', () => {
  const a = readFileSync(new URL('../schema.sql', import.meta.url), 'utf8');
  const b = readFileSync(new URL('../supabase/migrations/20261208000000_ojt_plus_v2.sql', import.meta.url), 'utf8');
  assert.ok(a === b, 'run: cp supabase/migrations/20261208000000_ojt_plus_v2.sql schema.sql');
});
