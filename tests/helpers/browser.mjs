// Loads code straight out of the shipped index.html so tests exercise exactly what users run.
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import path from 'node:path';
import { webcrypto } from 'node:crypto';
import { fileURLToPath } from 'node:url';

// No database dependency here, so the logic suites run without `npm install`.
const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');

export const INDEX = path.join(ROOT, 'index.html');
export const html = () => readFileSync(INDEX, 'utf8');

/** Inline <script> blocks in document order: [{ id, code }]. */
export function scripts(source = html()) {
  return [...source.matchAll(/<script(?:\s+id="([^"]*)")?>([\s\S]*?)<\/script>/g)].map((m) => ({ id: m[1] || null, code: m[2] }));
}

/** The pure OJTCore module (<script id="ojt-core">). */
export function loadCore() {
  const block = scripts().find((s) => s.id === 'ojt-core');
  if (!block) throw new Error('index.html has no <script id="ojt-core"> block');
  const ctx = vm.createContext({ Intl, Date, Math, Number, String, Array, Object, Set, Map, JSON, RegExp, Error, TypeError });
  ctx.window = ctx;
  vm.runInContext(block.code, ctx, { filename: 'index.html#ojt-core' });
  return ctx.OJTCore;
}

/** OJTCore + the data layer (SupabaseBackend / PreviewBackend) in a minimal window-like sandbox. */
export function loadBackends() {
  const all = scripts();
  const core = all.find((s) => s.id === 'ojt-core');
  const backend = all.find((s) => s.code.includes('class PreviewBackend'));
  const ctx = vm.createContext({
    Intl, Date, Math, Number, String, Array, Object, Set, Map, JSON, RegExp, Error, TypeError, Promise, setTimeout, clearTimeout,
    crypto: webcrypto, URL: { createObjectURL: () => 'blob:test' }, console,
  });
  ctx.window = ctx;
  ctx.OJT_CONFIG = { supabaseUrl: '', supabaseAnonKey: '' };
  ctx.OJT_DEMO = true; // the Preview tests run against the built-in demo data
  ctx.queueMicrotask = queueMicrotask;
  vm.runInContext(core.code, ctx, { filename: 'index.html#ojt-core' });
  vm.runInContext(backend.code, ctx, { filename: 'index.html#backend' });
  return ctx;
}
