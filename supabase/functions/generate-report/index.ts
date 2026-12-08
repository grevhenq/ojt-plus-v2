// generate-report — AI narrative for a weekly report, built ONLY from the caller's
// own submitted logs (fetched with the caller's token, so RLS guarantees isolation).
//
//   {period_start:"YYYY-MM-DD", period_end:"YYYY-MM-DD"}
//     → {available:true, source:"AI", model, content:{summary, accomplishments, skills,
//        challenges, observations, daily[]}, guard:{removed_sentences}}
//     → {available:false, reason}   when AI is not configured / declined / failed;
//                                   the browser then uses its deterministic template.
//
// The API key lives only in the ANTHROPIC_API_KEY secret. Hours are never sent to or
// taken from the model — the browser computes them from the database.
import Anthropic from 'npm:@anthropic-ai/sdk@1.12.0';
import { adminClient, assertConfigured, HttpError, requireMember, serve } from '../_shared/common.ts';
import { buildUserPrompt, REPORT_SCHEMA, sanitizeAiReport, type SourceLog, SYSTEM_PROMPT } from '../_shared/report-guard.ts';

const MODEL = Deno.env.get('AI_MODEL') ?? 'claude-opus-5-5';
const HOURLY_LIMIT = Number(Deno.env.get('AI_HOURLY_LIMIT') ?? '20');
const ISO = /^\d{4}-\d{2}-\d{2}$/;

serve(async (req, body) => {
  assertConfigured();
  const { me, db } = await requireMember(req);

  const start = String(body.period_start ?? ''), end = String(body.period_end ?? '');
  if (!ISO.test(start) || !ISO.test(end) || end < start) throw new HttpError(400, 'bad_period', 'Choose a valid reporting period.');
  if ((Date.parse(end) - Date.parse(start)) / 86_400_000 > 31) throw new HttpError(400, 'bad_period', 'A report can cover at most 31 days.');

  const apiKey = Deno.env.get('ANTHROPIC_API_KEY');
  if (!apiKey) return { available: false, reason: 'not_configured' };
  if (me.settings?.ai_reports_enabled === false) return { available: false, reason: 'disabled' };

  const { data: logs, error } = await db.from('ojt_logs')
    .select('work_date, accomplishments, tasks, skills, challenges, remarks')
    .gte('work_date', start).lte('work_date', end).neq('status', 'DRAFT')
    .order('work_date').order('shift_no');
  if (error) throw new HttpError(500, 'logs_failed', 'Could not read your logs.');
  if (!logs?.length) throw new HttpError(404, 'no_logs', 'No submitted logs in this period.');

  const quota = await adminClient().rpc('svc_ai_quota', { p_user_id: me.id, p_limit: HOURLY_LIMIT });
  if (quota.error) throw new HttpError(500, 'quota_failed', quota.error.message);
  if (quota.data === false) return { available: false, reason: 'quota' };

  const client = new Anthropic({ apiKey, timeout: 90_000, maxRetries: 1 });
  const useFallbacks = (Deno.env.get('AI_FALLBACKS') ?? 'on') !== 'off';
  try {
    const params = {
      model: MODEL,
      max_tokens: 8000,
      system: SYSTEM_PROMPT,
      messages: [{ role: 'user' as const, content: buildUserPrompt(logs as SourceLog[], start, end) }],
      output_config: { effort: 'medium' as const, format: { type: 'json_schema' as const, schema: REPORT_SCHEMA } },
    };
    // Server-side refusal fallback (beta): if the model declines, the API retries on a fallback model.
    const response = useFallbacks
      ? await client.beta.messages.create({ ...params, betas: ['server-side-fallback-2026-07-01'], fallbacks: 'default' } as never)
      : await client.messages.create(params as never);
    const msg = response as unknown as { stop_reason: string; model: string; content: { type: string; text?: string }[] };

    if (msg.stop_reason === 'refusal') return { available: false, reason: 'declined' };
    if (msg.stop_reason === 'max_tokens') return { available: false, reason: 'too_long' };
    const text = msg.content.filter((b) => b.type === 'text').map((b) => b.text ?? '').join('');
    let parsed: unknown;
    try { parsed = JSON.parse(text); } catch { return { available: false, reason: 'bad_output' }; }

    const { report, removed } = sanitizeAiReport(parsed, logs as SourceLog[]);
    return { available: true, source: 'AI', model: msg.model, content: report, guard: { removed_sentences: removed } };
  } catch (e) {
    if (e instanceof Anthropic.RateLimitError) return { available: false, reason: 'busy' };
    if (e instanceof Anthropic.AuthenticationError || e instanceof Anthropic.PermissionDeniedError) {
      console.error('AI credentials rejected');
      return { available: false, reason: 'not_configured' };
    }
    if (e instanceof Anthropic.APIConnectionError) return { available: false, reason: 'unreachable' };
    if (e instanceof Anthropic.APIError) {
      console.error('AI API error', e.status, e.message);
      return { available: false, reason: 'error' };
    }
    throw e;
  }
});
