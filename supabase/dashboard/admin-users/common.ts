// Shared helpers for OJT+ Edge Functions (Deno runtime on Supabase).
// Secrets come from `supabase secrets set …` — never from the browser.
import { createClient, type SupabaseClient } from 'npm:@supabase/supabase-js@2.119.2';

export const env = {
  url: Deno.env.get('SUPABASE_URL') ?? '',
  anonKey: Deno.env.get('SUPABASE_ANON_KEY') ?? Deno.env.get('SUPABASE_PUBLISHABLE_KEY') ?? '',
  serviceKey: Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? Deno.env.get('SUPABASE_SECRET_KEY') ?? '',
  pepper: Deno.env.get('PIN_PEPPER') ?? '',
  // Non-routable (RFC 2606) domain for the password-less shadow auth users.
  // Nobody can receive mail here, so magic links can never be intercepted.
  shadowDomain: Deno.env.get('SHADOW_EMAIL_DOMAIN') ?? 'pin.ojtplus.invalid',
  allowedOrigins: (Deno.env.get('ALLOWED_ORIGINS') ?? '*').split(',').map((s) => s.trim()).filter(Boolean),
};

export class HttpError extends Error {
  constructor(public status: number, public code: string, message: string, public extra: Record<string, unknown> = {}) {
    super(message);
  }
}

export function assertConfigured() {
  const missing = [];
  if (!env.url) missing.push('SUPABASE_URL');
  if (!env.anonKey) missing.push('SUPABASE_ANON_KEY');
  if (!env.serviceKey) missing.push('SUPABASE_SERVICE_ROLE_KEY');
  if (env.pepper.length < 32) missing.push('PIN_PEPPER (≥ 32 random characters)');
  if (missing.length) throw new HttpError(500, 'server_not_configured', `Server is missing: ${missing.join(', ')}`);
}

export function corsHeaders(req: Request): Record<string, string> {
  const origin = req.headers.get('origin') ?? '';
  const allow = env.allowedOrigins.includes('*') ? '*'
    : env.allowedOrigins.includes(origin) ? origin : env.allowedOrigins[0] ?? 'null';
  return {
    'Access-Control-Allow-Origin': allow,
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, OPTIONS',
    'Access-Control-Max-Age': '86400',
    'Vary': 'Origin',
  };
}

export function json(req: Request, body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders(req), 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  });
}

/** Wraps a handler with CORS preflight, JSON parsing, size limits and uniform errors. */
export function serve(handler: (req: Request, body: Record<string, unknown>) => Promise<unknown>) {
  Deno.serve(async (req) => {
    if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders(req) });
    if (req.method !== 'POST') return json(req, { error: 'method_not_allowed' }, 405);
    try {
      const origin = req.headers.get('origin');
      if (origin && !env.allowedOrigins.includes('*') && !env.allowedOrigins.includes(origin)) {
        throw new HttpError(403, 'origin_not_allowed', 'This site is not allowed to call the OJT+ server.');
      }
      const text = await req.text();
      if (text.length > 64_000) throw new HttpError(413, 'too_large', 'Request too large.');
      let body: Record<string, unknown> = {};
      try { body = text ? JSON.parse(text) : {}; } catch { throw new HttpError(400, 'bad_json', 'Invalid JSON body.'); }
      const result = await handler(req, body);
      return json(req, result ?? { ok: true });
    } catch (e) {
      if (e instanceof HttpError) return json(req, { error: e.code, message: e.message, ...e.extra }, e.status);
      console.error('Unhandled error', e);
      return json(req, { error: 'internal', message: 'Something went wrong on the server.' }, 500);
    }
  });
}

export function adminClient(): SupabaseClient {
  return createClient(env.url, env.serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
}

export function anonClient(): SupabaseClient {
  return createClient(env.url, env.anonKey, { auth: { persistSession: false, autoRefreshToken: false } });
}

/** A client that acts AS the caller (RLS applies). Throws 401 when no bearer token is present. */
export function callerClient(req: Request): SupabaseClient {
  const auth = req.headers.get('authorization') ?? '';
  if (!/^Bearer\s+\S+/i.test(auth)) throw new HttpError(401, 'unauthenticated', 'Please unlock with your PIN.');
  return createClient(env.url, env.anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: auth } },
  });
}

export type Me = { id: string; display_name: string; full_name: string | null; is_admin: boolean;
  agency: string | null; school: string | null; supervisor: string | null; settings: Record<string, unknown> };

/** Resolves the caller through public.me(), which enforces a live, unrevoked OJT+ session. */
export async function requireMember(req: Request): Promise<{ me: Me; db: SupabaseClient }> {
  const db = callerClient(req);
  const { data, error } = await db.rpc('me');
  if (error || !data) throw new HttpError(401, 'session_ended', 'Your session has ended. Please unlock with your PIN.');
  return { me: data as Me, db };
}

async function hmacHex(message: string): Promise<string> {
  const key = await crypto.subtle.importKey('raw', new TextEncoder().encode(env.pepper), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const sig = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(message));
  return Array.from(new Uint8Array(sig), (b) => b.toString(16).padStart(2, '0')).join('');
}

/** Deterministic, peppered lookup key: lets the DB find a user by PIN and enforce uniqueness
 *  without storing anything that can be brute-forced offline (the pepper never leaves the server). */
export const pinLookup = (pin: string) => hmacHex(`pin:${pin}`);
/** Client IPs are only ever stored as a peppered hash. */
export const ipKey = (ip: string) => hmacHex(`ip:${ip}`);

export function clientIp(req: Request): string {
  return (req.headers.get('x-forwarded-for') ?? '').split(',')[0].trim()
    || req.headers.get('cf-connecting-ip') || req.headers.get('x-real-ip') || 'unknown';
}

const WEAK_PINS = new Set(['1234', '4321', '0000', '1111', '2222', '3333', '4444', '5555', '6666', '7777', '8888', '9999',
  '1212', '1122', '1313', '2121', '1010', '2000', '2001', '6969', '1004', '0123', '3210', '9876', '6789', '2580', '0852',
  '1357', '2468', '1984', '1987', '1990', '2020', '2024', '2025', '2026', '1230', '0987']);

export function validatePin(pin: unknown): string {
  if (typeof pin !== 'string' || !/^\d{4}$/.test(pin)) throw new HttpError(400, 'invalid_pin_format', 'PIN must be exactly 4 digits.');
  return pin;
}

export function validateNewPin(pin: unknown): string {
  const p = validatePin(pin);
  if (WEAK_PINS.has(p) || /^(\d)\1{3}$/.test(p)) throw new HttpError(400, 'weak_pin', 'That PIN is too easy to guess. Choose another.');
  return p;
}

export function randomPin(): string {
  const a = new Uint32Array(1);
  for (;;) {
    crypto.getRandomValues(a);
    const p = String(a[0] % 10000).padStart(4, '0');
    if (!WEAK_PINS.has(p) && !/^(\d)\1{3}$/.test(p)) return p;
  }
}

export function timingSafeEqual(a: string, b: string): boolean {
  const x = new TextEncoder().encode(a), y = new TextEncoder().encode(b);
  let diff = x.length ^ y.length;
  for (let i = 0; i < Math.max(x.length, y.length); i++) diff |= (x[i] ?? 0) ^ (y[i] ?? 0);
  return diff === 0;
}

export function shadowEmail(userId: string) { return `${userId}@${env.shadowDomain}`; }

/** Create the password-less shadow auth user for an OJT+ user and link it. */
export async function ensureAuthUser(admin: SupabaseClient, userId: string, displayName: string): Promise<string> {
  const { data, error } = await admin.auth.admin.createUser({
    email: shadowEmail(userId), email_confirm: true,
    user_metadata: { ojt_user_id: userId, display_name: displayName },
    app_metadata: { provider: 'ojt-pin' },
  });
  if (error || !data.user) throw new HttpError(500, 'auth_user_failed', `Could not create the sign-in identity: ${error?.message}`);
  const link = await admin.rpc('svc_link_auth_user', { p_user_id: userId, p_auth_user_id: data.user.id });
  if (link.error) throw new HttpError(500, 'link_failed', link.error.message);
  return data.user.id;
}

function decodeJwtPayload(token: string): Record<string, unknown> {
  const part = token.split('.')[1] ?? '';
  const b64 = part.replace(/-/g, '+').replace(/_/g, '/').padEnd(Math.ceil(part.length / 4) * 4, '=');
  return JSON.parse(atob(b64));
}

/** Mint a real Supabase session for an already-verified user (no email is ever sent). */
export async function issueSession(req: Request, admin: SupabaseClient, userId: string) {
  const link = await admin.auth.admin.generateLink({ type: 'magiclink', email: shadowEmail(userId) });
  const tokenHash = link.data?.properties?.hashed_token;
  if (link.error || !tokenHash) throw new HttpError(500, 'session_failed', `Could not start a session: ${link.error?.message}`);
  const verify = await anonClient().auth.verifyOtp({ token_hash: tokenHash, type: 'magiclink' });
  const session = verify.data?.session;
  if (verify.error || !session) throw new HttpError(500, 'session_failed', `Could not start a session: ${verify.error?.message}`);
  const sessionId = decodeJwtPayload(session.access_token).session_id as string | undefined;
  if (!sessionId) throw new HttpError(500, 'session_failed', 'Session token has no session_id claim.');
  const reg = await admin.rpc('svc_register_session', {
    p_user_id: userId, p_session_id: sessionId, p_ip: await ipKey(clientIp(req)),
    p_user_agent: (req.headers.get('user-agent') ?? '').slice(0, 300),
  });
  if (reg.error) throw new HttpError(500, 'session_failed', reg.error.message);
  return {
    access_token: session.access_token, refresh_token: session.refresh_token,
    expires_at: session.expires_at, session_expires_at: reg.data,
  };
}
