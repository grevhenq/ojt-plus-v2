// enhance-email — polishes an email draft the member wrote in OJT+.
//
//   {subject, body, tone, recipients}
//     → {available:true, subject, body, model}
//     → {available:false, reason, message}   when AI is off / not configured / busy / declined.
//
// The draft is only rewritten, never sent: the member reviews the suggestion
// ("Use this" / "Keep mine") and sends it from Gmail themselves.
// The API key lives only in the ANTHROPIC_API_KEY secret.
import Anthropic from 'npm:@anthropic-ai/sdk@1.12.0';
import { adminClient, assertConfigured, HttpError, requireMember, serve } from '../_shared/common.ts';

const MODEL = Deno.env.get('AI_MODEL') ?? 'claude-opus-5-5';
const HOURLY_LIMIT = Number(Deno.env.get('AI_EMAIL_HOURLY_LIMIT') ?? '30');
const TONES = ['Professional', 'Friendly', 'Formal', 'Short and clear'];

const SYSTEM_PROMPT = `You polish email drafts for members of a small working group (interns, students, staff in the Philippines).
Rewrite the draft so it is clear, correct and well organised, in the requested tone.
Rules:
- Keep every fact exactly as written: names, dates, times, places, amounts, links and requests. Never add facts, promises, deadlines or details that are not in the draft.
- Keep the writer's intent and language (English, Filipino or Taglish — answer in the same language).
- Fix grammar, spelling and capitalisation; expand texting shortcuts ("pls", "ur") into full words.
- Use short paragraphs, a greeting and a sign-off line without inventing a name (end with "Thank you!" or similar if no name is given).
- The subject must be specific and under 80 characters. If the draft has no subject, write one from the body.
- Return only the JSON object.`;

const SCHEMA = {
  type: 'object',
  additionalProperties: false,
  properties: { subject: { type: 'string' }, body: { type: 'string' } },
  required: ['subject', 'body'],
};

const off = (reason: string, message: string) => ({ available: false, reason, message });

serve(async (req, body) => {
  assertConfigured();
  const { me } = await requireMember(req);

  const subject = String(body.subject ?? '').trim().slice(0, 200);
  const draft = String(body.body ?? '').trim();
  const tone = TONES.includes(String(body.tone)) ? String(body.tone) : 'Professional';
  if (!draft) throw new HttpError(400, 'empty', 'Write your message first.');
  if (draft.length > 8000) throw new HttpError(400, 'too_long', 'The message is too long to polish (8,000 characters max).');

  const apiKey = Deno.env.get('ANTHROPIC_API_KEY');
  if (!apiKey) return off('not_configured', 'AI isn’t set up on the server yet. Your draft is unchanged.');
  if (me.settings?.ai_reports_enabled === false) return off('disabled', 'The AI email assistant is turned off by an administrator.');

  const quota = await adminClient().rpc('svc_ai_email_quota', { p_user_id: me.id, p_limit: HOURLY_LIMIT });
  if (quota.error) throw new HttpError(500, 'quota_failed', quota.error.message);
  if (quota.data === false) return off('quota', `You’ve used AI ${HOURLY_LIMIT} times this hour. Try again later.`);

  const client = new Anthropic({ apiKey, timeout: 60_000, maxRetries: 1 });
  try {
    const response = await client.messages.create({
      model: MODEL,
      max_tokens: 4000,
      system: SYSTEM_PROMPT,
      messages: [{
        role: 'user',
        content: `Tone: ${tone}\nRecipients: ${Number(body.recipients) || 'not chosen yet'}\n\n<subject>${subject || '(none)'}</subject>\n<draft>\n${draft}\n</draft>`,
      }],
      output_config: { effort: 'low', format: { type: 'json_schema', schema: SCHEMA } },
    } as never);
    const msg = response as unknown as { stop_reason: string; model: string; content: { type: string; text?: string }[] };
    if (msg.stop_reason === 'refusal') return off('declined', 'AI couldn’t help with this message. Your draft is unchanged.');
    if (msg.stop_reason === 'max_tokens') return off('too_long', 'The message is too long to polish. Your draft is unchanged.');
    const text = msg.content.filter((b) => b.type === 'text').map((b) => b.text ?? '').join('');
    let out: { subject?: unknown; body?: unknown };
    try { out = JSON.parse(text); } catch { return off('bad_output', 'AI returned something unexpected. Try again.'); }
    const s = String(out.subject ?? '').trim().slice(0, 200), b = String(out.body ?? '').trim().slice(0, 10000);
    if (!b) return off('bad_output', 'AI returned an empty message. Try again.');
    return { available: true, subject: s || subject, body: b, model: msg.model };
  } catch (e) {
    if (e instanceof Anthropic.RateLimitError) return off('busy', 'AI is busy right now. Try again in a minute.');
    if (e instanceof Anthropic.AuthenticationError || e instanceof Anthropic.PermissionDeniedError) {
      console.error('AI credentials rejected');
      return off('not_configured', 'AI isn’t set up correctly on the server. Your draft is unchanged.');
    }
    if (e instanceof Anthropic.APIConnectionError) return off('unreachable', 'Couldn’t reach the AI service. Try again.');
    if (e instanceof Anthropic.APIError) { console.error('AI API error', e.status, e.message); return off('error', 'AI failed. Your draft is unchanged.'); }
    throw e;
  }
});
