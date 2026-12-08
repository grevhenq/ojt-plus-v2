#!/usr/bin/env node
// Recompute the SHA-256 hashes of every inline <script> in index.html and write them into the
// Content-Security-Policy <meta>. Run after editing any inline script:  node tools/update-csp.mjs
// (The JSON config block is not executed, so editing it never requires this.)
import { readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';

const file = new URL('../index.html', import.meta.url);
const html = readFileSync(file, 'utf8');
const bodies = [...html.matchAll(/<script(?: id="[^"]*")?>([\s\S]*?)<\/script>/g)].map((m) => m[1]);
const hashes = bodies.map((b) => `'sha256-${createHash('sha256').update(b).digest('base64')}'`);
const re = /(script-src 'self' https:\/\/cdn\.jsdelivr\.net)((?: 'sha256-[A-Za-z0-9+/=]+')*)/;
if (!re.test(html)) { console.error('CSP script-src not found — was the <meta> tag edited?'); process.exit(1); }
const out = html.replace(re, `$1 ${hashes.join(' ')}`);
if (out === html) console.log(`CSP already up to date (${hashes.length} inline scripts).`);
else { writeFileSync(file, out); console.log(`Updated CSP with ${hashes.length} inline-script hashes.`); }
