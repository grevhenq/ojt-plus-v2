-- ============================================================================
-- OJT+ 2.0 — complete database migration (Supabase PostgreSQL 15+)
-- ============================================================================
-- Run this ONCE in a fresh Supabase project (SQL Editor → paste → Run), or via
-- `supabase db push`. It is idempotent where practical (IF NOT EXISTS / OR REPLACE)
-- but it is designed as a single forward migration.
--
-- Upgrading a project that already ran the OJT+ *starter* schema? Run
-- `supabase/upgrade_from_starter.sql` FIRST. It moves the starter tables into a
-- backup schema so nothing is dropped, then run this file.
--
-- Security model (summary — see docs/SECURITY.md):
--   * Browsers hold only the anon/publishable key. All table access is governed
--     by RLS, keyed on ojt_private.current_user_id(), which requires BOTH a valid
--     Supabase JWT AND a live, unrevoked row in public.user_sessions.
--   * Writes to financial tables and OJT logs happen ONLY through SECURITY
--     DEFINER RPCs that take the actor from the session, never from parameters.
--   * Triggers enforce immutability (confirmed payments, approved adjustments,
--     expenses, splits, submitted logs, audit log) even against direct SQL.
--   * svc_* functions are executable by service_role only (Edge Functions).
-- ============================================================================

begin;

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;
-- A database that ran the starter schema (or any plain `create extension pgcrypto`) has pgcrypto in
-- `public`; the line above is then a no-op and extensions.crypt() would not exist. pgcrypto is
-- relocatable, so move it. (Hosted Supabase already keeps it in `extensions`: this is a no-op there.)
do $$
begin
  if (select n.nspname from pg_extension e join pg_namespace n on n.oid = e.extnamespace where e.extname = 'pgcrypto') <> 'extensions' then
    execute 'alter extension pgcrypto set schema extensions';
  end if;
end $$;

create schema if not exists ojt_private;
revoke all on schema ojt_private from public;
grant usage on schema ojt_private to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 1. Tables
-- ---------------------------------------------------------------------------

create table if not exists public.users (
  id              uuid primary key default gen_random_uuid(),
  auth_user_id    uuid unique,                       -- shadow auth.users row (no password)
  display_name    text not null check (char_length(btrim(display_name)) between 1 and 40),
  full_name       text check (full_name is null or char_length(full_name) <= 120),
  role            text not null default 'member' check (role in ('member','admin')),
  is_active       boolean not null default true,
  pin_lookup      text not null unique,              -- HMAC-SHA256(PIN_PEPPER, pin), hex
  pin_hash        text not null,                     -- bcrypt(pin) with per-row salt
  pin_set_at      timestamptz not null default now(),
  required_hours  numeric(7,2) check (required_hours is null or required_hours between 1 and 5000),
  agency          text check (agency is null or char_length(agency) <= 160),
  school          text check (school is null or char_length(school) <= 160),
  program         text check (program is null or char_length(program) <= 160),
  supervisor      text check (supervisor is null or char_length(supervisor) <= 120),
  start_date      date,
  avatar_color    text not null default '#2563EB' check (avatar_color ~ '^#[0-9A-Fa-f]{6}$'),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);
create unique index if not exists users_display_name_ci on public.users (lower(btrim(display_name)));

create table if not exists public.user_sessions (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid not null references public.users(id) on delete cascade,
  auth_session_id  uuid not null unique,             -- JWT "session_id" claim
  ip_hash          text,
  user_agent       text check (user_agent is null or char_length(user_agent) <= 300),
  created_at       timestamptz not null default now(),
  last_seen_at     timestamptz not null default now(),
  expires_at       timestamptz not null,
  revoked_at       timestamptz,
  revoked_reason   text
);
create index if not exists user_sessions_user on public.user_sessions(user_id) where revoked_at is null;

create table if not exists public.pin_attempts (
  id          bigint generated always as identity primary key,
  ip_hash     text not null,
  user_id     uuid references public.users(id) on delete set null,  -- only in name+PIN mode
  success     boolean not null,
  created_at  timestamptz not null default now()
);
create index if not exists pin_attempts_ip_time on public.pin_attempts(ip_hash, created_at desc);
create index if not exists pin_attempts_time on public.pin_attempts(created_at desc) where not success;
create index if not exists pin_attempts_user on public.pin_attempts(user_id, created_at desc);

create table if not exists public.app_settings (
  key         text primary key check (key ~ '^[a-z_]{2,40}$'),
  value       jsonb not null,
  updated_at  timestamptz not null default now(),
  updated_by  uuid references public.users(id) on delete set null
);

create table if not exists public.report_templates (
  id              uuid primary key default gen_random_uuid(),
  name            text not null check (char_length(name) between 1 and 80),
  institution     text check (institution is null or char_length(institution) <= 160),
  department      text check (department is null or char_length(department) <= 160),
  report_title    text not null default 'Weekly Accomplishment Report' check (char_length(report_title) <= 120),
  sections        jsonb not null,                    -- [{key,title,enabled}]
  signatories     jsonb not null default '[]'::jsonb,-- [{label,name}]
  footer_note     text check (footer_note is null or char_length(footer_note) <= 400),
  is_default      boolean not null default false,
  created_by      uuid references public.users(id) on delete set null,
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  check (jsonb_typeof(sections) = 'array'),
  check (jsonb_typeof(signatories) = 'array')
);
create unique index if not exists report_templates_one_default on public.report_templates(is_default) where is_default;

create table if not exists public.ojt_logs (
  id                 uuid primary key default gen_random_uuid(),
  user_id            uuid not null references public.users(id),
  work_date          date not null,
  shift_no           smallint not null default 1 check (shift_no between 1 and 4),
  time_in            time not null,
  break_start        time,
  break_end          time,
  time_out           time,                           -- null only while a DRAFT is "clocked in"
  break_minutes      integer not null default 0 check (break_minutes >= 0),
  rendered_minutes   integer not null default 0 check (rendered_minutes between 0 and 1440),
  credited_minutes   integer not null default 0 check (credited_minutes >= 0),
  overtime_minutes   integer not null default 0 check (overtime_minutes >= 0),
  accomplishments    text not null default '' check (char_length(accomplishments) <= 5000),
  tasks              text check (tasks is null or char_length(tasks) <= 5000),
  skills             text check (skills is null or char_length(skills) <= 3000),
  challenges         text check (challenges is null or char_length(challenges) <= 3000),
  remarks            text check (remarks is null or char_length(remarks) <= 3000),
  status             text not null default 'DRAFT' check (status in ('DRAFT','SUBMITTED','CORRECTED')),
  revision           integer not null default 0,
  submitted_at       timestamptz,
  corrected_at       timestamptz,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now(),
  unique (user_id, work_date, shift_no),
  check ((break_start is null) = (break_end is null)),
  check (credited_minutes <= rendered_minutes),
  check (status = 'DRAFT' or (time_out is not null and rendered_minutes > 0
                              and char_length(btrim(accomplishments)) > 0 and submitted_at is not null))
);
create index if not exists ojt_logs_user_date on public.ojt_logs(user_id, work_date desc);
create index if not exists ojt_logs_date_status on public.ojt_logs(work_date) where status <> 'DRAFT';

create table if not exists public.ojt_log_revisions (
  id          bigint generated always as identity primary key,
  log_id      uuid not null references public.ojt_logs(id),
  revision    integer not null,
  snapshot    jsonb not null,                        -- full row BEFORE the correction
  reason      text not null check (char_length(btrim(reason)) between 5 and 500),
  changed_by  uuid not null references public.users(id),
  changed_at  timestamptz not null default now(),
  unique (log_id, revision)
);

create table if not exists public.weekly_reports (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references public.users(id),
  template_id     uuid references public.report_templates(id) on delete set null,
  period_start    date not null,
  period_end      date not null,
  title           text not null check (char_length(title) between 1 and 160),
  content         jsonb not null,                    -- {sections:[{key,title,body}], daily:[...]}
  total_minutes   integer not null default 0 check (total_minutes >= 0),
  days_logged     integer not null default 0 check (days_logged >= 0),
  source          text not null default 'TEMPLATE' check (source in ('AI','TEMPLATE','MANUAL')),
  status          text not null default 'DRAFT' check (status in ('DRAFT','FINAL')),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  check (period_end >= period_start and period_end - period_start <= 62),
  check (jsonb_typeof(content) = 'object'),
  check (octet_length(content::text) <= 200000)
);
create index if not exists weekly_reports_user on public.weekly_reports(user_id, period_start desc);

create table if not exists public.expenses (
  id                 uuid primary key default gen_random_uuid(),
  title              text not null check (char_length(btrim(title)) between 1 and 120),
  category           text not null check (category in ('Transportation','Food','Accommodation','Supplies',
                       'Printing & Documentation','Communication','Utilities','Other')),
  amount_cents       bigint not null check (amount_cents between 1 and 1000000000),
  currency           text not null default 'PHP' check (currency = 'PHP'),
  expense_date       date not null,
  payer_id           uuid not null references public.users(id),
  split_method       text not null check (split_method in ('EQUAL','CUSTOM','PERCENT','INDIVIDUAL')),
  description        text check (description is null or char_length(description) <= 1000),
  receipt_path       text check (receipt_path is null or receipt_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,120}$'),
  status             text not null default 'ACTIVE' check (status in ('ACTIVE','VOIDED')),
  void_reason        text,
  voided_at          timestamptz,
  voided_by          uuid references public.users(id),
  created_by         uuid not null references public.users(id),
  client_request_id  uuid not null,
  created_at         timestamptz not null default now(),
  unique (created_by, client_request_id),
  check ((status = 'VOIDED') = (voided_at is not null and voided_by is not null and void_reason is not null))
);
create index if not exists expenses_date on public.expenses(expense_date desc);

create table if not exists public.expense_splits (
  id           uuid primary key default gen_random_uuid(),
  expense_id   uuid not null references public.expenses(id),
  user_id      uuid not null references public.users(id),
  share_cents  bigint not null check (share_cents >= 0),
  percent_bp   integer check (percent_bp is null or percent_bp between 1 and 10000),
  created_at   timestamptz not null default now(),
  unique (expense_id, user_id)
);
create index if not exists expense_splits_user on public.expense_splits(user_id);

create table if not exists public.payments (
  id                 uuid primary key default gen_random_uuid(),
  sender_id          uuid not null references public.users(id),
  recipient_id       uuid not null references public.users(id),
  amount_cents       bigint not null check (amount_cents between 1 and 1000000000),
  currency           text not null default 'PHP' check (currency = 'PHP'),
  payment_date       date not null,
  method             text not null check (method in ('GCash','Maya','Bank transfer','Cash','Other')),
  reference_number   text check (reference_number is null or char_length(reference_number) <= 80),
  proof_path         text check (proof_path is null or proof_path ~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,120}$'),
  remarks            text check (remarks is null or char_length(remarks) <= 500),
  status             text not null default 'PENDING' check (status in ('PENDING','CONFIRMED','DISPUTED','CANCELLED')),
  dispute_reason     text,
  cancel_reason      text,
  decided_at         timestamptz,
  decided_by         uuid references public.users(id),
  client_request_id  uuid not null,
  created_at         timestamptz not null default now(),
  unique (sender_id, client_request_id),
  check (sender_id <> recipient_id),
  check ((status = 'PENDING') = (decided_at is null))
);
create index if not exists payments_sender on public.payments(sender_id, status);
create index if not exists payments_recipient on public.payments(recipient_id, status);

create table if not exists public.payment_confirmations (
  id          bigint generated always as identity primary key,
  payment_id  uuid not null references public.payments(id),
  actor_id    uuid not null references public.users(id),
  decision    text not null check (decision in ('CONFIRMED','DISPUTED','CANCELLED')),
  note        text check (note is null or char_length(note) <= 500),
  created_at  timestamptz not null default now()
);
create index if not exists payment_confirmations_payment on public.payment_confirmations(payment_id);

create table if not exists public.payment_adjustments (
  id                   uuid primary key default gen_random_uuid(),
  kind                 text not null check (kind in ('REVERSAL','CORRECTION')),
  original_payment_id  uuid references public.payments(id),
  from_user_id         uuid not null references public.users(id),  -- treated like a payment from → to
  to_user_id           uuid not null references public.users(id),
  amount_cents         bigint not null check (amount_cents between 1 and 1000000000),
  reason               text not null check (char_length(btrim(reason)) between 5 and 500),
  status               text not null default 'PENDING' check (status in ('PENDING','APPROVED','REJECTED')),
  requested_by         uuid not null references public.users(id),
  decided_by           uuid references public.users(id),
  decision_note        text check (decision_note is null or char_length(decision_note) <= 500),
  decided_at           timestamptz,
  created_at           timestamptz not null default now(),
  check (from_user_id <> to_user_id),
  check (kind <> 'REVERSAL' or original_payment_id is not null),
  check ((status = 'PENDING') = (decided_at is null)),
  check (decided_by is null or decided_by <> requested_by)
);
create unique index if not exists payment_adjustments_one_reversal
  on public.payment_adjustments(original_payment_id)
  where kind = 'REVERSAL' and status in ('PENDING','APPROVED');

create table if not exists public.notifications (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null references public.users(id) on delete cascade,
  kind         text not null,
  title        text not null,
  body         text,
  entity_type  text,
  entity_id    uuid,
  read_at      timestamptz,
  created_at   timestamptz not null default now()
);
create index if not exists notifications_user on public.notifications(user_id, created_at desc);

create table if not exists public.audit_logs (
  id              bigint generated always as identity primary key,
  actor_id        uuid references public.users(id) on delete set null,
  action          text not null,
  entity_type     text not null,
  entity_id       uuid,
  details         jsonb not null default '{}'::jsonb,
  shared_summary  text,              -- non-null ⇒ appears in the group activity feed
  created_at      timestamptz not null default now()
);
create index if not exists audit_logs_time on public.audit_logs(created_at desc);
create index if not exists audit_logs_shared on public.audit_logs(created_at desc) where shared_summary is not null;

-- ---------------------------------------------------------------------------
-- 2. Default settings and template
-- ---------------------------------------------------------------------------

insert into public.app_settings(key, value) values
  ('group_name',             to_jsonb('OJT+ Practicum Group'::text)),
  ('required_hours',         to_jsonb(240)),
  ('standard_daily_minutes', to_jsonb(480)),
  ('credit_overtime',        to_jsonb(false)),
  ('allow_multiple_shifts',  to_jsonb(false)),
  ('session_hours',          to_jsonb(12)),
  ('idle_lock_minutes',      to_jsonb(15)),
  ('login_mode',             to_jsonb('name_and_pin'::text)),  -- stronger default: per-member lockout; admins may switch to pin_only
  ('timezone',               to_jsonb('Asia/Manila'::text)),
  ('report_due_weekday',     to_jsonb(5)),           -- 0=Sun … 6=Sat; null disables
  ('report_due_time',        to_jsonb('17:00'::text)),
  ('default_agency',         to_jsonb(''::text)),
  ('ai_reports_enabled',     to_jsonb(true))
on conflict (key) do nothing;

insert into public.report_templates (name, institution, report_title, sections, signatories, is_default)
select 'PSA-SMU weekly report', 'Philippine Statistics Authority', 'Weekly Practicum Accomplishment and Technical Progress Report',
  '[{"key":"student_info","title":"Intern Information","enabled":true},
    {"key":"weekly_accomplishments","title":"Weekly Accomplishment Summary","enabled":true},
    {"key":"daily_activities","title":"Daily Activities and Accomplishments","enabled":true},
    {"key":"total_hours","title":"Total Hours Rendered","enabled":true},
    {"key":"skills","title":"Technical and Professional Competencies Developed","enabled":true},
    {"key":"challenges","title":"Challenges Encountered and Actions Taken","enabled":true},
    {"key":"observations","title":"Important Observations","enabled":false},
    {"key":"reflection","title":"Key Learnings and Professional Reflection","enabled":true},
    {"key":"supervisor_remarks","title":"Supervisor Remarks","enabled":false}]'::jsonb,
  '[{"label":"Prepared by","name":"{{student}}"},{"label":"Noted by","name":"{{supervisor}}"}]'::jsonb,
  true
where not exists (select 1 from public.report_templates);

-- ---------------------------------------------------------------------------
-- 3. Private helpers (not exposed through the API)
-- ---------------------------------------------------------------------------

create or replace function ojt_private.current_user_id() returns uuid
language sql stable security definer set search_path = '' as $$
  select u.id
  from public.users u
  join public.user_sessions s on s.user_id = u.id
  where u.auth_user_id = auth.uid()
    and u.is_active
    and s.auth_session_id = nullif(auth.jwt() ->> 'session_id', '')::uuid
    and s.revoked_at is null
    and s.expires_at > now()
  limit 1
$$;

create or replace function ojt_private.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.users u
                 where u.id = ojt_private.current_user_id() and u.role = 'admin')
$$;

create or replace function ojt_private.require_user() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare v uuid := ojt_private.current_user_id();
begin
  if v is null then
    raise exception using errcode = '28000', message = 'Your session has ended. Please unlock with your PIN.';
  end if;
  return v;
end $$;

create or replace function ojt_private.require_admin() returns uuid
language plpgsql stable security definer set search_path = '' as $$
declare v uuid := ojt_private.require_user();
begin
  if not ojt_private.is_admin() then
    raise exception using errcode = '42501', message = 'Administrator permission is required.';
  end if;
  return v;
end $$;

create or replace function ojt_private.setting(p_key text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select value from public.app_settings where key = p_key
$$;

create or replace function ojt_private.setting_int(p_key text, p_default int) returns int
language sql stable security definer set search_path = '' as $$
  select coalesce((select (value #>> '{}')::int from public.app_settings
                   where key = p_key and jsonb_typeof(value) = 'number'), p_default)
$$;

create or replace function ojt_private.setting_bool(p_key text, p_default boolean) returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select (value #>> '{}')::boolean from public.app_settings
                   where key = p_key and jsonb_typeof(value) = 'boolean'), p_default)
$$;

create or replace function ojt_private.local_today() returns date
language sql stable security definer set search_path = '' as $$
  select (now() at time zone coalesce(
            (select value #>> '{}' from public.app_settings where key = 'timezone'), 'Asia/Manila'))::date
$$;

create or replace function ojt_private.user_name(p_id uuid) returns text
language sql stable security definer set search_path = '' as $$
  select coalesce((select display_name from public.users where id = p_id), 'Unknown member')
$$;

create or replace function ojt_private.peso(p_cents bigint) returns text
language sql immutable set search_path = '' as $$
  select '₱' || to_char(p_cents / 100.0, 'FM999,999,999,990.00')
$$;

create or replace function ojt_private.log_event(p_actor uuid, p_action text, p_entity text, p_entity_id uuid,
                                                 p_details jsonb default '{}'::jsonb, p_shared text default null)
returns void language sql security definer set search_path = '' as $$
  insert into public.audit_logs(actor_id, action, entity_type, entity_id, details, shared_summary)
  values (p_actor, p_action, p_entity, p_entity_id, coalesce(p_details, '{}'::jsonb), p_shared)
$$;

create or replace function ojt_private.notify(p_user uuid, p_kind text, p_title text, p_body text,
                                              p_entity text default null, p_entity_id uuid default null)
returns void language sql security definer set search_path = '' as $$
  insert into public.notifications(user_id, kind, title, body, entity_type, entity_id)
  values (p_user, p_kind, p_title, p_body, p_entity, p_entity_id)
$$;

create or replace function ojt_private.minutes_of(p time) returns int
language sql immutable set search_path = '' as $$
  select (extract(hour from p)::int * 60 + extract(minute from p)::int)
$$;

-- Canonical shift calculation. Mirrored exactly by OJTCore.computeShift() in
-- index.html; tests/db.test.mjs cross-checks the two on a grid of inputs.
--   * span = time_out − time_in; if time_out ≤ time_in the shift crosses midnight.
--   * A break must lie entirely inside the shift (offsets measured from time_in).
--   * rendered = span − break (whole minutes; seconds are ignored).
create or replace function ojt_private.compute_shift(p_in time, p_bs time, p_be time, p_out time,
  out span_minutes int, out break_minutes int, out rendered_minutes int)
language plpgsql immutable set search_path = '' as $$
declare v_in int; v_out int; v_bs int; v_be int;
begin
  if p_in is null or p_out is null then
    raise exception using errcode = '22023', message = 'Time in and time out are required.';
  end if;
  v_in  := ojt_private.minutes_of(p_in);
  v_out := ojt_private.minutes_of(p_out);
  if v_out = v_in then
    raise exception using errcode = '22023', message = 'Time out must be different from time in.';
  end if;
  span_minutes := ((v_out - v_in) % 1440 + 1440) % 1440;
  if (p_bs is null) <> (p_be is null) then
    raise exception using errcode = '22023', message = 'Enter both break start and break end, or leave both empty.';
  end if;
  break_minutes := 0;
  if p_bs is not null then
    v_bs := ((ojt_private.minutes_of(p_bs) - v_in) % 1440 + 1440) % 1440;
    v_be := ((ojt_private.minutes_of(p_be) - v_in) % 1440 + 1440) % 1440;
    if v_be = 0 and ojt_private.minutes_of(p_be) = v_out then v_be := span_minutes; end if;
    if not (v_bs < v_be and v_be <= span_minutes) then
      raise exception using errcode = '22023', message = 'The break must start and end within the shift.';
    end if;
    break_minutes := v_be - v_bs;
  end if;
  rendered_minutes := span_minutes - break_minutes;
  if rendered_minutes <= 0 then
    raise exception using errcode = '22023', message = 'Rendered time must be greater than zero.';
  end if;
end $$;

-- Deterministic split allocation (integer centavos). Mirrored by OJTCore.allocateSplit().
--   EQUAL:      floor(amount / n) each; leftover centavos go one each to participants
--               in ascending user_id order.
--   PERCENT:    basis points (1% = 100) must total 10000; floor shares, then the
--               leftover centavos go to the largest fractional remainders
--               (ties → ascending user_id). "Largest remainder method".
--   CUSTOM:     explicit centavo amounts, each > 0, must total exactly the amount.
--   INDIVIDUAL: exactly one participant who owes the whole amount.
create or replace function ojt_private.allocate_split(p_amount bigint, p_method text, p_participants jsonb)
returns table(user_id uuid, share_cents bigint, percent_bp int)
language plpgsql immutable set search_path = '' as $$
declare
  n int; n_distinct int; v_total bigint; v_bp_sum bigint; v_bad int;
begin
  if p_amount is null or p_amount <= 0 then
    raise exception using errcode = '22023', message = 'Amount must be greater than zero.';
  end if;
  if p_participants is null or jsonb_typeof(p_participants) <> 'array' or jsonb_array_length(p_participants) = 0 then
    raise exception using errcode = '22023', message = 'Select at least one participant.';
  end if;
  select count(*), count(distinct e->>'user_id'),
         sum(case when jsonb_typeof(e->'share_cents') = 'number' then (e->>'share_cents')::bigint end),
         sum(case when jsonb_typeof(e->'percent_bp') = 'number' then (e->>'percent_bp')::bigint end)
    into n, n_distinct, v_total, v_bp_sum
    from jsonb_array_elements(p_participants) e;
  if n <> n_distinct then
    raise exception using errcode = '22023', message = 'Each participant can only be listed once.';
  end if;

  if p_method = 'EQUAL' then
    return query
      with o as (select (e->>'user_id')::uuid as uid,
                        row_number() over (order by ((e->>'user_id')::uuid)::text) as rn
                 from jsonb_array_elements(p_participants) e)
      select o.uid, (p_amount / n) + case when o.rn <= p_amount % n then 1 else 0 end, null::int
      from o order by o.uid::text;

  elsif p_method = 'PERCENT' then
    select count(*) into v_bad from jsonb_array_elements(p_participants) e
     where jsonb_typeof(e->'percent_bp') is distinct from 'number'
        or (e->>'percent_bp')::numeric <> trunc((e->>'percent_bp')::numeric)
        or (e->>'percent_bp')::numeric not between 1 and 10000;
    if v_bad > 0 then
      raise exception using errcode = '22023', message = 'Each percentage must be greater than 0% and at most 100% (two decimals).';
    end if;
    if v_bp_sum <> 10000 then
      raise exception using errcode = '22023', message = 'Percentages must add up to exactly 100%.';
    end if;
    return query
      with b as (select (e->>'user_id')::uuid as uid, (e->>'percent_bp')::int as bp,
                        (p_amount * (e->>'percent_bp')::bigint) / 10000 as base,
                        (p_amount * (e->>'percent_bp')::bigint) % 10000 as frac
                 from jsonb_array_elements(p_participants) e),
           r as (select b.*, row_number() over (order by b.frac desc, b.uid::text) as rn from b),
           l as (select p_amount - sum(base) as leftover from b)
      select r.uid, r.base + case when r.rn <= (select leftover from l) then 1 else 0 end, r.bp
      from r order by r.uid::text;

  elsif p_method = 'CUSTOM' then
    select count(*) into v_bad from jsonb_array_elements(p_participants) e
     where jsonb_typeof(e->'share_cents') is distinct from 'number'
        or (e->>'share_cents')::numeric <> trunc((e->>'share_cents')::numeric)
        or (e->>'share_cents')::numeric <= 0;
    if v_bad > 0 then
      raise exception using errcode = '22023', message = 'Each custom share must be a positive amount.';
    end if;
    if v_total <> p_amount then
      raise exception using errcode = '22023',
        message = format('Custom shares total %s but the expense is %s.', ojt_private.peso(v_total), ojt_private.peso(p_amount));
    end if;
    return query select (e->>'user_id')::uuid, (e->>'share_cents')::bigint, null::int
                 from jsonb_array_elements(p_participants) e order by ((e->>'user_id')::uuid)::text;

  elsif p_method = 'INDIVIDUAL' then
    if n <> 1 then
      raise exception using errcode = '22023', message = 'An individual expense has exactly one responsible person.';
    end if;
    return query select (e->>'user_id')::uuid, p_amount, null::int from jsonb_array_elements(p_participants) e;

  else
    raise exception using errcode = '22023', message = 'Unknown split method.';
  end if;
end $$;

-- Visibility of a shared expense (used by RLS on expenses, splits and receipts).
-- SECURITY DEFINER so the expenses ⇄ splits policies do not recurse.
create or replace function ojt_private.can_see_expense(p_id uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  with me as (select ojt_private.current_user_id() as id)
  select exists (
    select 1 from public.expenses e, me
    where e.id = p_id and me.id is not null and (
          e.split_method <> 'INDIVIDUAL' or e.payer_id = me.id or e.created_by = me.id
       or exists (select 1 from public.expense_splits s where s.expense_id = e.id and s.user_id = me.id)
       or ojt_private.is_admin()))
$$;

-- ---------------------------------------------------------------------------
-- 4. Integrity triggers
-- ---------------------------------------------------------------------------

create or replace function ojt_private.touch_updated_at() returns trigger
language plpgsql set search_path = '' as $$
begin new.updated_at := now(); return new; end $$;

drop trigger if exists trg_users_touch on public.users;
create trigger trg_users_touch before update on public.users for each row execute function ojt_private.touch_updated_at();
drop trigger if exists trg_reports_touch on public.weekly_reports;
create trigger trg_reports_touch before update on public.weekly_reports for each row execute function ojt_private.touch_updated_at();
drop trigger if exists trg_templates_touch on public.report_templates;
create trigger trg_templates_touch before update on public.report_templates for each row execute function ojt_private.touch_updated_at();

-- Append-only tables: no UPDATE, no DELETE, for anyone (including service_role).
create or replace function ojt_private.forbid_change() returns trigger
language plpgsql set search_path = '' as $$
begin
  -- the one exception: an intern deleting their own log also removes that log's edit history
  if tg_op = 'DELETE' and tg_table_name = 'ojt_log_revisions' and coalesce(current_setting('ojt.delete_log', true), '') = 'on' then
    return old;
  end if;
  raise exception using errcode = '42501',
    message = format('%s records are append-only and cannot be %s.', tg_table_name,
                     case tg_op when 'DELETE' then 'deleted' else 'modified' end);
end $$;

do $$
declare t text;
begin
  foreach t in array array['audit_logs','ojt_log_revisions','payment_confirmations','expense_splits'] loop
    execute format('drop trigger if exists trg_%1$s_append_only on public.%1$s', t);
    execute format('create trigger trg_%1$s_append_only before update or delete on public.%1$s
                    for each row execute function ojt_private.forbid_change()', t);
  end loop;
end $$;

-- Submitted / corrected OJT logs: only correct_ojt_log() may change them
-- (it sets the transaction-local flag ojt.correction = 'on' and writes a revision).
create or replace function ojt_private.guard_ojt_log() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' then
    if old.status <> 'DRAFT' and coalesce(current_setting('ojt.delete_log', true), '') <> 'on' then
      raise exception using errcode = '42501', message = 'Use delete_ojt_log() to delete a submitted log.';
    end if;
    return old;
  end if;
  if new.user_id <> old.user_id or new.id <> old.id or new.created_at <> old.created_at then
    raise exception using errcode = '42501', message = 'Log ownership and identity cannot change.';
  end if;
  if old.status <> 'DRAFT' then
    if coalesce(current_setting('ojt.correction', true), '') <> 'on' then
      raise exception using errcode = '42501', message = 'Submitted logs are locked. Use the correction workflow.';
    end if;
    if new.status = 'DRAFT' then
      raise exception using errcode = '42501', message = 'A submitted log cannot return to draft.';
    end if;
    if new.revision <> old.revision + 1
       or not exists (select 1 from public.ojt_log_revisions r where r.log_id = old.id and r.revision = new.revision) then
      raise exception using errcode = '42501', message = 'Corrections must record a revision.';
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

drop trigger if exists trg_ojt_logs_guard on public.ojt_logs;
create trigger trg_ojt_logs_guard before update or delete on public.ojt_logs
  for each row execute function ojt_private.guard_ojt_log();

-- Expenses: never deleted; the only permitted change is ACTIVE → VOIDED.
create or replace function ojt_private.guard_expense() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'DELETE' then
    raise exception using errcode = '42501', message = 'Expenses cannot be deleted. Void the expense instead.';
  end if;
  if old.status = 'VOIDED' then
    raise exception using errcode = '42501', message = 'A voided expense is final.';
  end if;
  if (to_jsonb(new) - array['status','void_reason','voided_at','voided_by'])
     is distinct from (to_jsonb(old) - array['status','void_reason','voided_at','voided_by']) then
    raise exception using errcode = '42501', message = 'Expense details cannot be edited. Void it and record a new one.';
  end if;
  if new.status <> 'VOIDED' then
    raise exception using errcode = '42501', message = 'The only allowed change to an expense is voiding it.';
  end if;
  return new;
end $$;

drop trigger if exists trg_expenses_guard on public.expenses;
create trigger trg_expenses_guard before update or delete on public.expenses
  for each row execute function ojt_private.guard_expense();

-- Splits must always sum to the expense amount. Checked at COMMIT so that the
-- expense row and its splits can be inserted in one transaction.
create or replace function ojt_private.check_split_total() returns trigger
language plpgsql set search_path = '' as $$
declare v_id uuid; v_amount bigint; v_sum bigint; v_n int;
begin
  if tg_table_name = 'expenses' then
    v_id := (to_jsonb(new) ->> 'id')::uuid;
  else
    v_id := (to_jsonb(new) ->> 'expense_id')::uuid;
  end if;
  select amount_cents into v_amount from public.expenses where id = v_id;
  select coalesce(sum(share_cents), 0), count(*) into v_sum, v_n from public.expense_splits where expense_id = v_id;
  if v_amount is null then
    raise exception using errcode = '23503', message = 'Split references a missing expense.';
  end if;
  if v_n = 0 or v_sum <> v_amount then
    raise exception using errcode = '23514',
      message = format('Expense splits (%s) must equal the expense amount (%s).', v_sum, v_amount);
  end if;
  return null;
end $$;

drop trigger if exists trg_expense_split_total on public.expenses;
create constraint trigger trg_expense_split_total after insert on public.expenses
  deferrable initially deferred for each row execute function ojt_private.check_split_total();
drop trigger if exists trg_split_total on public.expense_splits;
create constraint trigger trg_split_total after insert on public.expense_splits
  deferrable initially deferred for each row execute function ojt_private.check_split_total();

-- Payments: core fields never change; only legal status transitions; never deleted.
create or replace function ojt_private.guard_payment() returns trigger
language plpgsql set search_path = '' as $$
declare core text[] := array['status','dispute_reason','cancel_reason','decided_at','decided_by'];
begin
  if tg_op = 'DELETE' then
    raise exception using errcode = '42501', message = 'Payment records cannot be deleted.';
  end if;
  if old.status = 'CONFIRMED' then
    raise exception using errcode = '42501', message = 'Confirmed payments are locked. Request a reversal or correction instead.';
  end if;
  if old.status = 'CANCELLED' then
    raise exception using errcode = '42501', message = 'Cancelled payments are final.';
  end if;
  if (to_jsonb(new) - core) is distinct from (to_jsonb(old) - core) then
    raise exception using errcode = '42501', message = 'Payment amount, parties, date and details cannot be changed.';
  end if;
  if not ((old.status = 'PENDING'  and new.status in ('CONFIRMED','DISPUTED','CANCELLED'))
       or (old.status = 'DISPUTED' and new.status = 'CANCELLED')) then
    raise exception using errcode = '42501', message = format('Invalid payment status change %s → %s.', old.status, new.status);
  end if;
  return new;
end $$;

drop trigger if exists trg_payment_immutable on public.payments;
drop trigger if exists trg_payments_guard on public.payments;
create trigger trg_payments_guard before update or delete on public.payments
  for each row execute function ojt_private.guard_payment();

create or replace function ojt_private.guard_adjustment() returns trigger
language plpgsql set search_path = '' as $$
declare core text[] := array['status','decided_by','decision_note','decided_at'];
begin
  if tg_op = 'DELETE' then
    raise exception using errcode = '42501', message = 'Adjustment records cannot be deleted.';
  end if;
  if old.status <> 'PENDING' then
    raise exception using errcode = '42501', message = 'This adjustment has already been decided and is locked.';
  end if;
  if (to_jsonb(new) - core) is distinct from (to_jsonb(old) - core) then
    raise exception using errcode = '42501', message = 'Adjustment details cannot be changed.';
  end if;
  if new.status not in ('APPROVED','REJECTED') then
    raise exception using errcode = '42501', message = 'Invalid adjustment status change.';
  end if;
  return new;
end $$;

drop trigger if exists trg_adjustments_guard on public.payment_adjustments;
create trigger trg_adjustments_guard before update or delete on public.payment_adjustments
  for each row execute function ojt_private.guard_adjustment();

-- Row-level audit trail for every financial table, regardless of write path.
create or replace function ojt_private.audit_row() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.audit_logs(actor_id, action, entity_type, entity_id, details)
  values (ojt_private.current_user_id(), 'row.' || lower(tg_op), tg_table_name,
          case when tg_op = 'DELETE' then (to_jsonb(old)->>'id')::uuid else (to_jsonb(new)->>'id')::uuid end,
          jsonb_build_object('new', case when tg_op <> 'DELETE' then to_jsonb(new) end,
                             'old', case when tg_op <> 'INSERT' then to_jsonb(old) end));
  return null;
end $$;

do $$
declare t text;
begin
  foreach t in array array['expenses','payments','payment_adjustments'] loop
    execute format('drop trigger if exists trg_%1$s_audit on public.%1$s', t);
    execute format('create trigger trg_%1$s_audit after insert or update on public.%1$s
                    for each row execute function ojt_private.audit_row()', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- 5. Row Level Security
-- ---------------------------------------------------------------------------

alter table public.users                 enable row level security;
alter table public.user_sessions         enable row level security;
alter table public.pin_attempts          enable row level security;
alter table public.app_settings          enable row level security;
alter table public.report_templates      enable row level security;
alter table public.ojt_logs              enable row level security;
alter table public.ojt_log_revisions     enable row level security;
alter table public.weekly_reports        enable row level security;
alter table public.expenses              enable row level security;
alter table public.expense_splits        enable row level security;
alter table public.payments              enable row level security;
alter table public.payment_confirmations enable row level security;
alter table public.payment_adjustments   enable row level security;
alter table public.notifications         enable row level security;
alter table public.audit_logs            enable row level security;

-- users / user_sessions / pin_attempts: no policies ⇒ no direct access. Use RPCs.

drop policy if exists settings_read on public.app_settings;
create policy settings_read on public.app_settings for select to authenticated
  using (ojt_private.current_user_id() is not null);

drop policy if exists templates_read on public.report_templates;
create policy templates_read on public.report_templates for select to authenticated
  using (ojt_private.current_user_id() is not null);
drop policy if exists templates_admin_insert on public.report_templates;
create policy templates_admin_insert on public.report_templates for insert to authenticated
  with check (ojt_private.is_admin());
drop policy if exists templates_admin_update on public.report_templates;
create policy templates_admin_update on public.report_templates for update to authenticated
  using (ojt_private.is_admin()) with check (ojt_private.is_admin());
drop policy if exists templates_admin_delete on public.report_templates;
create policy templates_admin_delete on public.report_templates for delete to authenticated
  using (ojt_private.is_admin() and not is_default);

-- PRIVATE: only the owner. Administrators deliberately get NO access to log text.
drop policy if exists logs_owner_read on public.ojt_logs;
create policy logs_owner_read on public.ojt_logs for select to authenticated
  using (user_id = ojt_private.current_user_id());

drop policy if exists revisions_owner_read on public.ojt_log_revisions;
create policy revisions_owner_read on public.ojt_log_revisions for select to authenticated
  using (exists (select 1 from public.ojt_logs l where l.id = log_id and l.user_id = ojt_private.current_user_id()));

drop policy if exists reports_owner_all on public.weekly_reports;
create policy reports_owner_all on public.weekly_reports for all to authenticated
  using (user_id = ojt_private.current_user_id())
  with check (user_id = ojt_private.current_user_id());

-- SHARED (group members): expenses, except individual expenses, which only
-- the people involved can see.
drop policy if exists expenses_member_read on public.expenses;
create policy expenses_member_read on public.expenses for select to authenticated
  using (ojt_private.can_see_expense(id));

drop policy if exists splits_member_read on public.expense_splits;
create policy splits_member_read on public.expense_splits for select to authenticated
  using (ojt_private.can_see_expense(expense_id));

-- PAYMENTS: only the two parties (and administrators).
drop policy if exists payments_party_read on public.payments;
create policy payments_party_read on public.payments for select to authenticated
  using (sender_id = ojt_private.current_user_id()
      or recipient_id = ojt_private.current_user_id()
      or ojt_private.is_admin());

drop policy if exists confirmations_party_read on public.payment_confirmations;
create policy confirmations_party_read on public.payment_confirmations for select to authenticated
  using (exists (select 1 from public.payments p where p.id = payment_id));  -- inherits payments RLS

drop policy if exists adjustments_party_read on public.payment_adjustments;
create policy adjustments_party_read on public.payment_adjustments for select to authenticated
  using (from_user_id = ojt_private.current_user_id()
      or to_user_id = ojt_private.current_user_id()
      or requested_by = ojt_private.current_user_id()
      or ojt_private.is_admin());

drop policy if exists notifications_owner_read on public.notifications;
create policy notifications_owner_read on public.notifications for select to authenticated
  using (user_id = ojt_private.current_user_id());

drop policy if exists audit_admin_read on public.audit_logs;
create policy audit_admin_read on public.audit_logs for select to authenticated
  using (ojt_private.is_admin());

-- ---------------------------------------------------------------------------
-- 6. User-facing RPCs (SECURITY DEFINER; actor always from the session)
-- ---------------------------------------------------------------------------

create or replace function public.me() returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); u public.users; v_exp timestamptz; v_settings jsonb;
begin
  select * into u from public.users where id = v_uid;
  select expires_at into v_exp from public.user_sessions
    where auth_session_id = nullif(auth.jwt() ->> 'session_id','')::uuid;
  select coalesce(jsonb_object_agg(key, value), '{}'::jsonb) into v_settings from public.app_settings;
  return jsonb_build_object(
    'id', u.id, 'display_name', u.display_name, 'full_name', u.full_name, 'role', u.role,
    'is_admin', u.role = 'admin', 'agency', u.agency, 'school', u.school, 'program', u.program,
    'supervisor', u.supervisor, 'start_date', u.start_date, 'avatar_color', u.avatar_color,
    'required_hours', coalesce(u.required_hours, (v_settings->>'required_hours')::numeric, 300),
    'session_expires_at', v_exp, 'today', ojt_private.local_today(), 'settings', v_settings);
end $$;

create or replace function public.update_my_profile(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user();
begin
  update public.users set
    full_name    = case when p ? 'full_name'    then nullif(btrim(p->>'full_name'), '')    else full_name end,
    agency       = case when p ? 'agency'       then nullif(btrim(p->>'agency'), '')       else agency end,
    school       = case when p ? 'school'       then nullif(btrim(p->>'school'), '')       else school end,
    program      = case when p ? 'program'      then nullif(btrim(p->>'program'), '')      else program end,
    supervisor   = case when p ? 'supervisor'   then nullif(btrim(p->>'supervisor'), '')   else supervisor end,
    start_date   = case when p ? 'start_date'   then nullif(p->>'start_date', '')::date    else start_date end,
    avatar_color = case when p ? 'avatar_color' then coalesce(nullif(p->>'avatar_color',''), avatar_color) else avatar_color end
  where id = v_uid;
  perform ojt_private.log_event(v_uid, 'profile.update', 'user', v_uid, '{}'::jsonb);
  return public.me();
end $$;

create or replace function public.list_members() returns table(id uuid, display_name text, avatar_color text, role text)
language sql stable security definer set search_path = '' as $$
  select u.id, u.display_name, u.avatar_color, u.role
  from public.users u
  where u.is_active and ojt_private.current_user_id() is not null
  order by lower(u.display_name)
$$;

create or replace function public.revoke_current_session() returns void
language sql security definer set search_path = '' as $$
  update public.user_sessions set revoked_at = now(), revoked_reason = 'user_lock'
  where auth_session_id = nullif(auth.jwt() ->> 'session_id','')::uuid and revoked_at is null
$$;

create or replace function public.touch_session() returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare v_exp timestamptz;
begin
  perform ojt_private.require_user();
  update public.user_sessions set last_seen_at = now()
  where auth_session_id = nullif(auth.jwt() ->> 'session_id','')::uuid
  returning expires_at into v_exp;
  return v_exp;
end $$;

-- ---- OJT logs ----

create or replace function ojt_private.apply_log_values(p_uid uuid, p_id uuid, p_date date, p jsonb,
  out o_time_in time, out o_bs time, out o_be time, out o_time_out time,
  out o_break int, out o_rendered int, out o_credited int, out o_overtime int)
language plpgsql security definer set search_path = '' as $$
declare
  v_std int := ojt_private.setting_int('standard_daily_minutes', 480);
  v_credit_ot boolean := ojt_private.setting_bool('credit_overtime', false);
  v_other int; v_avail int; s record;
  v_start timestamp; v_end timestamp;
begin
  o_time_in  := nullif(p->>'time_in','')::time;
  o_bs       := nullif(p->>'break_start','')::time;
  o_be       := nullif(p->>'break_end','')::time;
  o_time_out := nullif(p->>'time_out','')::time;
  if o_time_in is null then
    raise exception using errcode = '22023', message = 'Time in is required.';
  end if;
  if p_date is null then
    raise exception using errcode = '22023', message = 'Date is required.';
  end if;
  if p_date > ojt_private.local_today() then
    raise exception using errcode = '22023', message = 'You cannot log a future date.';
  end if;
  o_break := 0; o_rendered := 0; o_credited := 0; o_overtime := 0;
  if o_time_out is null then
    if o_bs is not null or o_be is not null then
      raise exception using errcode = '22023', message = 'Add a time out before recording a break.';
    end if;
    return;
  end if;
  select * into s from ojt_private.compute_shift(o_time_in, o_bs, o_be, o_time_out);
  o_break := s.break_minutes; o_rendered := s.rendered_minutes;

  -- Overlap check against the user's other shifts (handles overnight shifts on adjacent days).
  v_start := p_date + o_time_in;
  v_end   := v_start + make_interval(mins => s.span_minutes);
  if exists (
    select 1 from public.ojt_logs l
    where l.user_id = p_uid and l.id is distinct from p_id
      and l.work_date between p_date - 1 and p_date + 1 and l.time_out is not null
      and tsrange(l.work_date + l.time_in,
                  l.work_date + l.time_in + make_interval(mins => l.rendered_minutes + l.break_minutes))
          && tsrange(v_start, v_end)) then
    raise exception using errcode = '23P01', message = 'This shift overlaps another log you already recorded.';
  end if;

  select coalesce(sum(rendered_minutes), 0) into v_other from public.ojt_logs
   where user_id = p_uid and work_date = p_date and id is distinct from p_id and status <> 'DRAFT';
  v_avail := greatest(0, v_std - v_other);
  o_overtime := greatest(0, o_rendered - v_avail);
  o_credited := case when v_credit_ot then o_rendered else o_rendered - o_overtime end;
end $$;

-- Create or update a DRAFT; optionally submit it in the same call.
create or replace function public.save_ojt_log(p jsonb) returns public.ojt_logs
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := ojt_private.require_user();
  v_id uuid := nullif(p->>'id','')::uuid;
  v_date date := nullif(p->>'work_date','')::date;
  v_submit boolean := coalesce((p->>'submit')::boolean, false);
  v_multi boolean := ojt_private.setting_bool('allow_multiple_shifts', false);
  v_old public.ojt_logs; v_row public.ojt_logs; v_shift int; c record;
begin
  if v_id is not null then
    select * into v_old from public.ojt_logs where id = v_id and user_id = v_uid for update;
    if not found then raise exception using errcode = 'P0002', message = 'Log not found.'; end if;
    if v_old.status <> 'DRAFT' then
      raise exception using errcode = '42501', message = 'This log was already submitted. Use “Request correction” to change it.';
    end if;
  end if;

  if exists (select 1 from public.ojt_logs where user_id = v_uid and work_date = v_date
             and id is distinct from v_id) then
    if not v_multi then
      raise exception using errcode = '23505',
        message = 'You already have a log for this date. Open it to edit or correct it.';
    end if;
  end if;
  if v_old.id is not null and v_old.work_date = v_date then
    v_shift := v_old.shift_no;
  else
    select coalesce(max(shift_no), 0) + 1 into v_shift from public.ojt_logs where user_id = v_uid and work_date = v_date;
    if v_shift > 4 then raise exception using errcode = '22023', message = 'At most 4 shifts per day.'; end if;
  end if;

  select * into c from ojt_private.apply_log_values(v_uid, v_id, v_date, p);

  if v_id is null then
    insert into public.ojt_logs(user_id, work_date, shift_no, time_in, break_start, break_end, time_out,
      break_minutes, rendered_minutes, credited_minutes, overtime_minutes,
      accomplishments, tasks, skills, challenges, remarks)
    values (v_uid, v_date, v_shift, c.o_time_in, c.o_bs, c.o_be, c.o_time_out,
      c.o_break, c.o_rendered, c.o_credited, c.o_overtime,
      coalesce(btrim(p->>'accomplishments'), ''), nullif(btrim(p->>'tasks'),''), nullif(btrim(p->>'skills'),''),
      nullif(btrim(p->>'challenges'),''), nullif(btrim(p->>'remarks'),''))
    returning * into v_row;
  else
    update public.ojt_logs set work_date = v_date, shift_no = v_shift,
      time_in = c.o_time_in, break_start = c.o_bs, break_end = c.o_be, time_out = c.o_time_out,
      break_minutes = c.o_break, rendered_minutes = c.o_rendered, credited_minutes = c.o_credited,
      overtime_minutes = c.o_overtime,
      accomplishments = coalesce(btrim(p->>'accomplishments'), ''), tasks = nullif(btrim(p->>'tasks'),''),
      skills = nullif(btrim(p->>'skills'),''), challenges = nullif(btrim(p->>'challenges'),''),
      remarks = nullif(btrim(p->>'remarks'),'')
    where id = v_id returning * into v_row;
  end if;

  if v_submit then
    return public.submit_ojt_log(v_row.id);
  end if;
  perform ojt_private.log_event(v_uid, case when v_id is null then 'log.draft_create' else 'log.draft_update' end,
    'ojt_log', v_row.id, jsonb_build_object('work_date', v_row.work_date, 'rendered_minutes', v_row.rendered_minutes));
  return v_row;
end $$;

create or replace function public.submit_ojt_log(p_id uuid) returns public.ojt_logs
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_row public.ojt_logs;
begin
  select * into v_row from public.ojt_logs where id = p_id and user_id = v_uid for update;
  if not found then raise exception using errcode = 'P0002', message = 'Log not found.'; end if;
  if v_row.status <> 'DRAFT' then return v_row; end if;
  if v_row.time_out is null then
    raise exception using errcode = '22023', message = 'Add your time out before submitting.';
  end if;
  if char_length(btrim(v_row.accomplishments)) = 0 then
    raise exception using errcode = '22023', message = 'Describe your daily accomplishments before submitting.';
  end if;
  update public.ojt_logs set status = 'SUBMITTED', submitted_at = now() where id = p_id returning * into v_row;
  perform ojt_private.log_event(v_uid, 'log.submit', 'ojt_log', p_id,
    jsonb_build_object('work_date', v_row.work_date, 'rendered_minutes', v_row.rendered_minutes,
                       'credited_minutes', v_row.credited_minutes),
    format('logged %s OJT hours', to_char(v_row.credited_minutes / 60.0, 'FM990.0#')));
  return v_row;
end $$;

create or replace function public.correct_ojt_log(p_id uuid, p jsonb, p_reason text) returns public.ojt_logs
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_old public.ojt_logs; v_row public.ojt_logs; c record;
        v_date date := nullif(p->>'work_date','')::date;
begin
  -- the note is optional; edits are still recorded as revisions
  if p_reason is null or char_length(btrim(p_reason)) < 5 then p_reason := 'Edited by the intern'; end if;
  select * into v_old from public.ojt_logs where id = p_id and user_id = v_uid for update;
  if not found then raise exception using errcode = 'P0002', message = 'Log not found.'; end if;
  if v_old.status = 'DRAFT' then
    raise exception using errcode = '22023', message = 'Drafts can be edited directly; corrections are for submitted logs.';
  end if;
  if v_date is null then
    raise exception using errcode = '22023', message = 'Date is required.';
  end if;
  if v_date <> v_old.work_date and not ojt_private.setting_bool('allow_multiple_shifts', false)
     and exists (select 1 from public.ojt_logs where user_id = v_uid and work_date = v_date and id <> p_id) then
    raise exception using errcode = '23505', message = 'You already have a log for this date.';
  end if;
  if nullif(p->>'time_out','') is null then
    raise exception using errcode = '22023', message = 'Time out is required.';
  end if;
  if char_length(btrim(coalesce(p->>'accomplishments',''))) = 0 then
    raise exception using errcode = '22023', message = 'Accomplishments cannot be empty.';
  end if;
  select * into c from ojt_private.apply_log_values(v_uid, p_id, v_date, p);

  insert into public.ojt_log_revisions(log_id, revision, snapshot, reason, changed_by)
  values (p_id, v_old.revision + 1, to_jsonb(v_old), btrim(p_reason), v_uid);

  perform set_config('ojt.correction', 'on', true);
  update public.ojt_logs set
    time_in = c.o_time_in, break_start = c.o_bs, break_end = c.o_be, time_out = c.o_time_out,
    break_minutes = c.o_break, rendered_minutes = c.o_rendered, credited_minutes = c.o_credited,
    overtime_minutes = c.o_overtime,
    work_date = v_date,
    accomplishments = btrim(p->>'accomplishments'), tasks = nullif(btrim(p->>'tasks'),''),
    skills = nullif(btrim(p->>'skills'),''), challenges = nullif(btrim(p->>'challenges'),''),
    remarks = nullif(btrim(p->>'remarks'),''),
    status = 'CORRECTED', revision = v_old.revision + 1, corrected_at = now()
  where id = p_id returning * into v_row;
  perform set_config('ojt.correction', 'off', true);

  perform ojt_private.log_event(v_uid, 'log.correct', 'ojt_log', p_id,
    jsonb_build_object('work_date', v_row.work_date, 'revision', v_row.revision,
      'rendered_before', v_old.rendered_minutes, 'rendered_after', v_row.rendered_minutes));
  return v_row;
end $$;

create or replace function public.delete_draft_log(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user();
begin
  delete from public.ojt_logs where id = p_id and user_id = v_uid and status = 'DRAFT';
  if not found then
    raise exception using errcode = 'P0002', message = 'Only your own drafts can be deleted.';
  end if;
  perform ojt_private.log_event(v_uid, 'log.draft_delete', 'ojt_log', p_id);
end $$;

-- Interns may delete any of their own logs (draft or submitted); the log's edit history goes with it.
create or replace function public.delete_ojt_log(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_old public.ojt_logs;
begin
  select * into v_old from public.ojt_logs where id = p_id and user_id = v_uid for update;
  if not found then raise exception using errcode = 'P0002', message = 'Only your own logs can be deleted.'; end if;
  perform set_config('ojt.delete_log', 'on', true);
  delete from public.ojt_log_revisions where log_id = p_id;
  delete from public.ojt_logs where id = p_id;
  perform set_config('ojt.delete_log', 'off', true);
  perform ojt_private.log_event(v_uid, 'log.delete', 'ojt_log', p_id,
    jsonb_build_object('work_date', v_old.work_date, 'status', v_old.status, 'credited_minutes', v_old.credited_minutes));
end $$;

-- ---- Shared dashboard (aggregates only — never log text) ----

create or replace function public.group_overview()
returns table(user_id uuid, display_name text, avatar_color text, credited_minutes bigint, rendered_minutes bigint,
              days_logged bigint, required_minutes bigint, week_minutes bigint, last_log_date date, logged_today boolean)
language sql stable security definer set search_path = '' as $$
  with me as (select ojt_private.require_user() as id),
       wk as (select ojt_private.local_today() - ((extract(isodow from ojt_private.local_today())::int) - 1) as start)
  select u.id, u.display_name, u.avatar_color,
         coalesce(sum(l.credited_minutes), 0)::bigint,
         coalesce(sum(l.rendered_minutes), 0)::bigint,
         count(distinct l.work_date)::bigint,
         (coalesce(u.required_hours, (select (value #>> '{}')::numeric from public.app_settings where key = 'required_hours'), 300) * 60)::bigint,
         coalesce(sum(l.credited_minutes) filter (where l.work_date >= (select start from wk)), 0)::bigint,
         max(l.work_date),
         coalesce(bool_or(l.work_date = ojt_private.local_today()), false)
  from public.users u
  cross join me
  left join public.ojt_logs l on l.user_id = u.id and l.status <> 'DRAFT'
  where u.is_active
  group by u.id
  order by 4 desc, lower(u.display_name)
$$;

create or replace function public.group_calendar(p_from date, p_to date)
returns table(work_date date, user_id uuid, display_name text, avatar_color text)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform ojt_private.require_user();
  if p_to < p_from or p_to - p_from > 62 then
    raise exception using errcode = '22023', message = 'Calendar range must be 1–62 days.';
  end if;
  return query
    select distinct l.work_date, u.id, u.display_name, u.avatar_color
    from public.ojt_logs l join public.users u on u.id = l.user_id
    where l.status <> 'DRAFT' and u.is_active and l.work_date between p_from and p_to
    order by 1, 3;
end $$;

create or replace function public.group_activity(p_limit int default 20)
returns table(created_at timestamptz, actor_name text, avatar_color text, summary text)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform ojt_private.require_user();
  return query
    select a.created_at, coalesce(u.display_name, 'System'), coalesce(u.avatar_color, '#64748B'), a.shared_summary
    from public.audit_logs a left join public.users u on u.id = a.actor_id
    where a.shared_summary is not null
    order by a.created_at desc
    limit least(greatest(coalesce(p_limit, 20), 1), 100);
end $$;

-- ---- Finance ----

create or replace function public.group_balances()
returns table(user_id uuid, display_name text, avatar_color text,
              paid_for_group_cents bigint, share_cents bigint,
              payments_sent_cents bigint, payments_received_cents bigint,
              adjustments_out_cents bigint, adjustments_in_cents bigint,
              pending_out_cents bigint, pending_in_cents bigint, net_cents bigint)
language sql stable security definer set search_path = '' as $$
  with me as (select ojt_private.require_user() as id),
  paid as (select payer_id uid, sum(amount_cents) c from public.expenses where status = 'ACTIVE' group by payer_id),
  owed as (select s.user_id uid, sum(s.share_cents) c from public.expense_splits s
             join public.expenses e on e.id = s.expense_id and e.status = 'ACTIVE' group by s.user_id),
  sent as (select sender_id uid, sum(amount_cents) c from public.payments where status = 'CONFIRMED' group by sender_id),
  recv as (select recipient_id uid, sum(amount_cents) c from public.payments where status = 'CONFIRMED' group by recipient_id),
  aout as (select from_user_id uid, sum(amount_cents) c from public.payment_adjustments where status = 'APPROVED' group by from_user_id),
  ain  as (select to_user_id uid, sum(amount_cents) c from public.payment_adjustments where status = 'APPROVED' group by to_user_id),
  pout as (select sender_id uid, sum(amount_cents) c from public.payments where status = 'PENDING' group by sender_id),
  pin  as (select recipient_id uid, sum(amount_cents) c from public.payments where status = 'PENDING' group by recipient_id)
  select u.id, u.display_name, u.avatar_color,
    coalesce(paid.c,0)::bigint, coalesce(owed.c,0)::bigint,
    coalesce(sent.c,0)::bigint, coalesce(recv.c,0)::bigint,
    coalesce(aout.c,0)::bigint, coalesce(ain.c,0)::bigint,
    coalesce(pout.c,0)::bigint, coalesce(pin.c,0)::bigint,
    (coalesce(paid.c,0) - coalesce(owed.c,0) + coalesce(sent.c,0) - coalesce(recv.c,0)
       + coalesce(aout.c,0) - coalesce(ain.c,0))::bigint
  from public.users u cross join me
  left join paid on paid.uid = u.id left join owed on owed.uid = u.id
  left join sent on sent.uid = u.id left join recv on recv.uid = u.id
  left join aout on aout.uid = u.id left join ain on ain.uid = u.id
  left join pout on pout.uid = u.id left join pin on pin.uid = u.id
  where u.is_active or paid.c is not null or owed.c is not null or sent.c is not null or recv.c is not null
  order by lower(u.display_name)
$$;

create or replace function ojt_private.check_storage_path(p_path text, p_uid uuid) returns text
language plpgsql immutable set search_path = '' as $$
begin
  if p_path is null or p_path = '' then return null; end if;
  if split_part(p_path, '/', 1) <> p_uid::text or p_path !~ '^[0-9a-f-]{36}/[A-Za-z0-9._-]{1,120}$' then
    raise exception using errcode = '42501', message = 'Attachments must be uploaded to your own folder.';
  end if;
  return p_path;
end $$;

create or replace function public.create_expense(p jsonb) returns public.expenses
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := ojt_private.require_user();
  v_req uuid := coalesce(nullif(p->>'client_request_id','')::uuid, gen_random_uuid());
  v_amount bigint := (p->>'amount_cents')::bigint;
  v_method text := upper(coalesce(p->>'split_method', 'EQUAL'));
  v_payer uuid := coalesce(nullif(p->>'payer_id','')::uuid, v_uid);
  v_exp public.expenses; v_bad int; s record;
begin
  select * into v_exp from public.expenses where created_by = v_uid and client_request_id = v_req;
  if found then return v_exp; end if;   -- idempotent retry

  if v_amount is null or v_amount <= 0 then
    raise exception using errcode = '22023', message = 'Amount must be greater than zero.';
  end if;
  if nullif(p->>'expense_date','')::date > ojt_private.local_today() then
    raise exception using errcode = '22023', message = 'Expense date cannot be in the future.';
  end if;
  if not exists (select 1 from public.users where id = v_payer and is_active) then
    raise exception using errcode = '22023', message = 'The payer must be an active member.';
  end if;
  select count(*) into v_bad
    from jsonb_array_elements(coalesce(p->'participants','[]'::jsonb)) e
    left join public.users u on u.id = (e->>'user_id')::uuid and u.is_active
    where u.id is null;
  if v_bad > 0 then
    raise exception using errcode = '22023', message = 'Every participant must be an active member.';
  end if;

  insert into public.expenses(title, category, amount_cents, expense_date, payer_id, split_method,
                              description, receipt_path, created_by, client_request_id)
  values (btrim(p->>'title'), p->>'category', v_amount, (p->>'expense_date')::date, v_payer, v_method,
          nullif(btrim(p->>'description'),''), ojt_private.check_storage_path(p->>'receipt_path', v_uid), v_uid, v_req)
  returning * into v_exp;

  for s in select * from ojt_private.allocate_split(v_amount, v_method, p->'participants') loop
    insert into public.expense_splits(expense_id, user_id, share_cents, percent_bp)
    values (v_exp.id, s.user_id, s.share_cents, s.percent_bp);
    if s.user_id <> v_uid then
      perform ojt_private.notify(s.user_id, 'expense.added', 'New shared expense',
        format('%s added “%s” (%s). Your share: %s.', ojt_private.user_name(v_uid), v_exp.title,
               ojt_private.peso(v_amount), ojt_private.peso(s.share_cents)), 'expense', v_exp.id);
    end if;
  end loop;

  perform ojt_private.log_event(v_uid, 'expense.create', 'expense', v_exp.id,
    jsonb_build_object('amount_cents', v_amount, 'split_method', v_method, 'payer_id', v_payer),
    case when v_method = 'INDIVIDUAL' then null
         else format('added a shared expense “%s” (%s)', v_exp.title, ojt_private.peso(v_amount)) end);
  return v_exp;
end $$;

create or replace function public.void_expense(p_id uuid, p_reason text) returns public.expenses
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_exp public.expenses; r record;
begin
  if p_reason is null or char_length(btrim(p_reason)) < 5 then
    raise exception using errcode = '22023', message = 'Give a reason for voiding (at least 5 characters).';
  end if;
  select * into v_exp from public.expenses where id = p_id for update;
  if not found then raise exception using errcode = 'P0002', message = 'Expense not found.'; end if;
  if not (v_exp.created_by = v_uid or v_exp.payer_id = v_uid or ojt_private.is_admin()) then
    raise exception using errcode = '42501', message = 'Only the creator, the payer, or an administrator can void this expense.';
  end if;
  update public.expenses set status = 'VOIDED', void_reason = btrim(p_reason), voided_at = now(), voided_by = v_uid
   where id = p_id returning * into v_exp;
  for r in select distinct s.user_id from public.expense_splits s where s.expense_id = p_id and s.user_id <> v_uid loop
    perform ojt_private.notify(r.user_id, 'expense.voided', 'Expense voided',
      format('%s voided “%s” (%s). Reason: %s', ojt_private.user_name(v_uid), v_exp.title,
             ojt_private.peso(v_exp.amount_cents), btrim(p_reason)), 'expense', p_id);
  end loop;
  perform ojt_private.log_event(v_uid, 'expense.void', 'expense', p_id, jsonb_build_object('reason', btrim(p_reason)),
    case when v_exp.split_method = 'INDIVIDUAL' then null
         else format('voided the expense “%s”', v_exp.title) end);
  return v_exp;
end $$;

create or replace function public.create_payment(p jsonb) returns public.payments
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := ojt_private.require_user();
  v_req uuid := coalesce(nullif(p->>'client_request_id','')::uuid, gen_random_uuid());
  v_to uuid := nullif(p->>'recipient_id','')::uuid;
  v_amount bigint := (p->>'amount_cents')::bigint;
  v_date date := coalesce(nullif(p->>'payment_date','')::date, ojt_private.local_today());
  v_row public.payments;
begin
  perform pg_advisory_xact_lock(hashtextextended('payment:' || v_uid::text, 0));
  select * into v_row from public.payments where sender_id = v_uid and client_request_id = v_req;
  if found then return v_row; end if;     -- idempotent retry (double tap, flaky network)

  if v_to is null or not exists (select 1 from public.users where id = v_to and is_active) then
    raise exception using errcode = '22023', message = 'Choose an active recipient.';
  end if;
  if v_to = v_uid then
    raise exception using errcode = '22023', message = 'You cannot send a payment to yourself.';
  end if;
  if v_amount is null or v_amount <= 0 then
    raise exception using errcode = '22023', message = 'Amount must be greater than zero.';
  end if;
  if v_date > ojt_private.local_today() then
    raise exception using errcode = '22023', message = 'Payment date cannot be in the future.';
  end if;
  if not coalesce((p->>'allow_duplicate')::boolean, false) and exists (
       select 1 from public.payments where sender_id = v_uid and recipient_id = v_to
         and amount_cents = v_amount and status = 'PENDING' and created_at > now() - interval '10 minutes') then
    raise exception using errcode = '23505', hint = 'possible_duplicate',
      message = 'You recorded the same pending payment a few minutes ago. Submit again only if this is a separate payment.';
  end if;

  insert into public.payments(sender_id, recipient_id, amount_cents, payment_date, method,
                              reference_number, proof_path, remarks, client_request_id)
  values (v_uid, v_to, v_amount, v_date, coalesce(p->>'method','Other'), nullif(btrim(p->>'reference_number'),''),
          ojt_private.check_storage_path(p->>'proof_path', v_uid), nullif(btrim(p->>'remarks'),''), v_req)
  returning * into v_row;

  perform ojt_private.notify(v_to, 'payment.pending', 'Payment awaiting your confirmation',
    format('%s says they sent you %s via %s. Please confirm or dispute.', ojt_private.user_name(v_uid),
           ojt_private.peso(v_amount), v_row.method), 'payment', v_row.id);
  perform ojt_private.log_event(v_uid, 'payment.create', 'payment', v_row.id,
    jsonb_build_object('amount_cents', v_amount, 'recipient_id', v_to),
    format('recorded a payment to %s (pending confirmation)', ojt_private.user_name(v_to)));
  return v_row;
end $$;

create or replace function public.respond_payment(p_id uuid, p_decision text, p_note text default null)
returns public.payments
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_row public.payments; v_dec text := upper(coalesce(p_decision,''));
begin
  select * into v_row from public.payments where id = p_id for update;
  if not found then raise exception using errcode = 'P0002', message = 'Payment not found.'; end if;
  if v_row.recipient_id <> v_uid then
    raise exception using errcode = '42501', message = 'Only the recipient can confirm or dispute this payment.';
  end if;
  if v_row.status <> 'PENDING' then
    raise exception using errcode = '22023', message = format('This payment is already %s.', lower(v_row.status));
  end if;
  if v_dec = 'CONFIRM' then
    update public.payments set status = 'CONFIRMED', decided_at = now(), decided_by = v_uid where id = p_id returning * into v_row;
    insert into public.payment_confirmations(payment_id, actor_id, decision, note) values (p_id, v_uid, 'CONFIRMED', nullif(btrim(p_note),''));
    perform ojt_private.notify(v_row.sender_id, 'payment.confirmed', 'Payment confirmed',
      format('%s confirmed receiving %s from you.', ojt_private.user_name(v_uid), ojt_private.peso(v_row.amount_cents)), 'payment', p_id);
    perform ojt_private.log_event(v_uid, 'payment.confirm', 'payment', p_id, jsonb_build_object('amount_cents', v_row.amount_cents),
      format('confirmed a payment from %s', ojt_private.user_name(v_row.sender_id)));
  elsif v_dec = 'DISPUTE' then
    if p_note is null or char_length(btrim(p_note)) < 5 then
      raise exception using errcode = '22023', message = 'Tell the sender why you are disputing (at least 5 characters).';
    end if;
    update public.payments set status = 'DISPUTED', dispute_reason = btrim(p_note), decided_at = now(), decided_by = v_uid
     where id = p_id returning * into v_row;
    insert into public.payment_confirmations(payment_id, actor_id, decision, note) values (p_id, v_uid, 'DISPUTED', btrim(p_note));
    perform ojt_private.notify(v_row.sender_id, 'payment.disputed', 'Payment disputed',
      format('%s disputed your %s payment: %s', ojt_private.user_name(v_uid), ojt_private.peso(v_row.amount_cents), btrim(p_note)), 'payment', p_id);
    perform ojt_private.log_event(v_uid, 'payment.dispute', 'payment', p_id, jsonb_build_object('reason', btrim(p_note)));
  else
    raise exception using errcode = '22023', message = 'Decision must be CONFIRM or DISPUTE.';
  end if;
  return v_row;
end $$;

create or replace function public.cancel_payment(p_id uuid, p_reason text default null) returns public.payments
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_row public.payments;
begin
  select * into v_row from public.payments where id = p_id for update;
  if not found then raise exception using errcode = 'P0002', message = 'Payment not found.'; end if;
  if v_row.sender_id <> v_uid then
    raise exception using errcode = '42501', message = 'Only the sender can cancel this payment record.';
  end if;
  if v_row.status not in ('PENDING','DISPUTED') then
    raise exception using errcode = '22023', message = 'Only pending or disputed payments can be cancelled.';
  end if;
  update public.payments set status = 'CANCELLED', cancel_reason = nullif(btrim(p_reason),''),
         decided_at = coalesce(decided_at, now()), decided_by = coalesce(decided_by, v_uid)
   where id = p_id returning * into v_row;
  insert into public.payment_confirmations(payment_id, actor_id, decision, note) values (p_id, v_uid, 'CANCELLED', nullif(btrim(p_reason),''));
  perform ojt_private.notify(v_row.recipient_id, 'payment.cancelled', 'Payment record cancelled',
    format('%s cancelled a %s payment record.', ojt_private.user_name(v_uid), ojt_private.peso(v_row.amount_cents)), 'payment', p_id);
  perform ojt_private.log_event(v_uid, 'payment.cancel', 'payment', p_id, jsonb_build_object('reason', p_reason));
  return v_row;
end $$;

create or replace function public.request_adjustment(p jsonb) returns public.payment_adjustments
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := ojt_private.require_user();
  v_kind text := upper(coalesce(p->>'kind',''));
  v_pid uuid := nullif(p->>'payment_id','')::uuid;
  v_pay public.payments; v_from uuid; v_to uuid; v_amount bigint; v_row public.payment_adjustments;
  v_admin boolean := ojt_private.is_admin();
begin
  if v_pid is not null then
    select * into v_pay from public.payments where id = v_pid for update;
    if not found then raise exception using errcode = 'P0002', message = 'Payment not found.'; end if;
    if v_pay.status <> 'CONFIRMED' then
      raise exception using errcode = '22023', message = 'Only confirmed payments need an adjustment. Pending payments can simply be cancelled.';
    end if;
    if not (v_uid in (v_pay.sender_id, v_pay.recipient_id) or v_admin) then
      raise exception using errcode = '42501', message = 'Only the payment parties or an administrator can request this.';
    end if;
  end if;

  if v_kind = 'REVERSAL' then
    if v_pid is null then raise exception using errcode = '22023', message = 'Choose the payment to reverse.'; end if;
    v_from := v_pay.recipient_id; v_to := v_pay.sender_id; v_amount := v_pay.amount_cents;
  elsif v_kind = 'CORRECTION' then
    v_from := nullif(p->>'from_user_id','')::uuid; v_to := nullif(p->>'to_user_id','')::uuid;
    v_amount := (p->>'amount_cents')::bigint;
    if v_from is null or v_to is null or v_from = v_to then
      raise exception using errcode = '22023', message = 'Choose two different members.';
    end if;
    if v_amount is null or v_amount <= 0 then
      raise exception using errcode = '22023', message = 'Amount must be greater than zero.';
    end if;
    if v_pid is not null and not (array[v_from, v_to] <@ array[v_pay.sender_id, v_pay.recipient_id]) then
      raise exception using errcode = '22023', message = 'A correction must be between the same two people as the payment.';
    end if;
    if not (v_uid in (v_from, v_to) or v_admin) then
      raise exception using errcode = '42501', message = 'You can only request corrections that involve you.';
    end if;
  else
    raise exception using errcode = '22023', message = 'Adjustment kind must be REVERSAL or CORRECTION.';
  end if;

  begin
    insert into public.payment_adjustments(kind, original_payment_id, from_user_id, to_user_id, amount_cents, reason, requested_by)
    values (v_kind, v_pid, v_from, v_to, v_amount, btrim(coalesce(p->>'reason','')), v_uid)
    returning * into v_row;
  exception when unique_violation then
    raise exception using errcode = '23505', message = 'A reversal for this payment is already pending or approved.';
  end;

  perform ojt_private.notify(x, 'adjustment.pending', 'Adjustment needs your approval',
      format('%s requested a %s of %s: %s', ojt_private.user_name(v_uid), lower(v_kind), ojt_private.peso(v_amount), v_row.reason),
      'payment_adjustment', v_row.id)
  from unnest(array[v_from, v_to]) x where x <> v_uid;
  perform ojt_private.log_event(v_uid, 'adjustment.request', 'payment_adjustment', v_row.id,
    jsonb_build_object('kind', v_kind, 'amount_cents', v_amount, 'payment_id', v_pid));
  return v_row;
end $$;

create or replace function public.respond_adjustment(p_id uuid, p_approve boolean, p_note text default null)
returns public.payment_adjustments
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_row public.payment_adjustments;
begin
  select * into v_row from public.payment_adjustments where id = p_id for update;
  if not found then raise exception using errcode = 'P0002', message = 'Adjustment not found.'; end if;
  if v_row.status <> 'PENDING' then
    raise exception using errcode = '22023', message = 'This adjustment was already decided.';
  end if;
  if v_uid = v_row.requested_by then
    raise exception using errcode = '42501', message = 'You cannot approve your own request. The other party must respond.';
  end if;
  if not (v_uid in (v_row.from_user_id, v_row.to_user_id) or ojt_private.is_admin()) then
    raise exception using errcode = '42501', message = 'Only the other party or an administrator can decide this adjustment.';
  end if;
  update public.payment_adjustments
     set status = case when p_approve then 'APPROVED' else 'REJECTED' end,
         decided_by = v_uid, decision_note = nullif(btrim(p_note),''), decided_at = now()
   where id = p_id returning * into v_row;
  perform ojt_private.notify(v_row.requested_by, 'adjustment.decided',
    case when p_approve then 'Adjustment approved' else 'Adjustment rejected' end,
    format('%s %s your %s request (%s).', ojt_private.user_name(v_uid), lower(v_row.status), lower(v_row.kind),
           ojt_private.peso(v_row.amount_cents)), 'payment_adjustment', p_id);
  perform ojt_private.log_event(v_uid, 'adjustment.' || lower(v_row.status), 'payment_adjustment', p_id,
    jsonb_build_object('note', p_note));
  return v_row;
end $$;

create or replace function public.mark_notifications_read(p_ids uuid[] default null) returns int
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); n int;
begin
  update public.notifications set read_at = now()
   where user_id = v_uid and read_at is null and (p_ids is null or id = any(p_ids));
  get diagnostics n = row_count;
  return n;
end $$;

-- ---------------------------------------------------------------------------
-- 7. Administrator RPCs (role checked in the database, not the UI)
-- ---------------------------------------------------------------------------

create or replace function public.admin_list_users()
returns table(id uuid, display_name text, full_name text, role text, is_active boolean, required_hours numeric,
              agency text, school text, program text, supervisor text, start_date date, avatar_color text,
              pin_set_at timestamptz, last_seen_at timestamptz, active_sessions bigint, created_at timestamptz)
language plpgsql stable security definer set search_path = '' as $$
begin
  perform ojt_private.require_admin();
  return query
    select u.id, u.display_name, u.full_name, u.role, u.is_active, u.required_hours, u.agency, u.school, u.program,
           u.supervisor, u.start_date, u.avatar_color, u.pin_set_at,
           (select max(s.last_seen_at) from public.user_sessions s where s.user_id = u.id),
           (select count(*) from public.user_sessions s where s.user_id = u.id and s.revoked_at is null and s.expires_at > now()),
           u.created_at
    from public.users u order by u.is_active desc, lower(u.display_name);
end $$;

create or replace function public.admin_update_user(p_user_id uuid, p jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_admin(); v_old public.users;
begin
  select * into v_old from public.users where id = p_user_id for update;
  if not found then raise exception using errcode = 'P0002', message = 'User not found.'; end if;
  if p_user_id = v_uid and ((p ? 'is_active' and not (p->>'is_active')::boolean) or (p ? 'role' and p->>'role' <> 'admin')) then
    raise exception using errcode = '42501', message = 'You cannot deactivate or demote yourself.';
  end if;
  update public.users set
    display_name   = coalesce(nullif(btrim(p->>'display_name'),''), display_name),
    full_name      = case when p ? 'full_name' then nullif(btrim(p->>'full_name'),'') else full_name end,
    role           = coalesce(nullif(p->>'role',''), role),
    is_active      = coalesce((p->>'is_active')::boolean, is_active),
    required_hours = case when p ? 'required_hours' then nullif(p->>'required_hours','')::numeric else required_hours end,
    agency         = case when p ? 'agency' then nullif(btrim(p->>'agency'),'') else agency end,
    school         = case when p ? 'school' then nullif(btrim(p->>'school'),'') else school end,
    program        = case when p ? 'program' then nullif(btrim(p->>'program'),'') else program end,
    supervisor     = case when p ? 'supervisor' then nullif(btrim(p->>'supervisor'),'') else supervisor end,
    start_date     = case when p ? 'start_date' then nullif(p->>'start_date','')::date else start_date end
  where id = p_user_id;
  if not exists (select 1 from public.users where role = 'admin' and is_active) then
    raise exception using errcode = '42501', message = 'At least one active administrator is required.';
  end if;
  if v_old.is_active and coalesce((p->>'is_active')::boolean, true) = false then
    update public.user_sessions set revoked_at = now(), revoked_reason = 'deactivated'
     where user_id = p_user_id and revoked_at is null;
  end if;
  perform ojt_private.log_event(v_uid, 'admin.user_update', 'user', p_user_id,
    jsonb_build_object('changes', p - 'pin'));
end $$;

create or replace function public.admin_revoke_sessions(p_user_id uuid) returns int
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_admin(); n int;
begin
  update public.user_sessions set revoked_at = now(), revoked_reason = 'admin_revoke'
   where user_id = p_user_id and revoked_at is null;
  get diagnostics n = row_count;
  perform ojt_private.log_event(v_uid, 'admin.revoke_sessions', 'user', p_user_id, jsonb_build_object('count', n));
  return n;
end $$;

create or replace function public.admin_update_settings(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := ojt_private.require_admin();
  k text; v jsonb;
  allowed jsonb := '{"group_name":"string","required_hours":"number","standard_daily_minutes":"number",
    "credit_overtime":"boolean","allow_multiple_shifts":"boolean","session_hours":"number","idle_lock_minutes":"number",
    "login_mode":"string","timezone":"string","report_due_weekday":"number|null","report_due_time":"string",
    "default_agency":"string","ai_reports_enabled":"boolean"}'::jsonb;
begin
  for k, v in select * from jsonb_each(p) loop
    if not allowed ? k then
      raise exception using errcode = '22023', message = format('Unknown setting “%s”.', k);
    end if;
    if position(jsonb_typeof(v) in allowed->>k) = 0 then
      raise exception using errcode = '22023', message = format('Setting “%s” must be a %s.', k, allowed->>k);
    end if;
    case k
      when 'required_hours' then
        if not ((v #>> '{}')::numeric between 1 and 5000) then
          raise exception using errcode = '22023', message = 'Required hours must be between 1 and 5000.'; end if;
      when 'standard_daily_minutes' then
        if not ((v #>> '{}')::numeric between 60 and 1440) then
          raise exception using errcode = '22023', message = 'Standard day must be 1–24 hours.'; end if;
      when 'session_hours' then
        if not ((v #>> '{}')::numeric between 1 and 168) then
          raise exception using errcode = '22023', message = 'Session length must be 1–168 hours.'; end if;
      when 'idle_lock_minutes' then
        if not ((v #>> '{}')::numeric between 1 and 240) then
          raise exception using errcode = '22023', message = 'Auto-lock must be 1–240 minutes.'; end if;
      when 'login_mode' then
        if v #>> '{}' not in ('pin_only','name_and_pin') then
          raise exception using errcode = '22023', message = 'Login mode must be pin_only or name_and_pin.'; end if;
      when 'report_due_weekday' then
        if jsonb_typeof(v) = 'number' and not ((v #>> '{}')::numeric between 0 and 6) then
          raise exception using errcode = '22023', message = 'Weekday must be 0 (Sunday) to 6 (Saturday).'; end if;
      when 'report_due_time' then
        if v #>> '{}' !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' then
          raise exception using errcode = '22023', message = 'Due time must look like 17:00.'; end if;
      when 'timezone' then
        if not exists (select 1 from pg_catalog.pg_timezone_names where name = v #>> '{}') then
          raise exception using errcode = '22023', message = 'Unknown timezone.'; end if;
      when 'group_name' then
        if char_length(btrim(v #>> '{}')) not between 1 and 60 then
          raise exception using errcode = '22023', message = 'Group name must be 1–60 characters.'; end if;
      else null;
    end case;
    insert into public.app_settings(key, value, updated_at, updated_by) values (k, v, now(), v_uid)
    on conflict (key) do update set value = excluded.value, updated_at = now(), updated_by = v_uid;
  end loop;
  perform ojt_private.log_event(v_uid, 'admin.settings_update', 'app_settings', null, p);
  return (select jsonb_object_agg(key, value) from public.app_settings);
end $$;

create or replace function public.admin_set_default_template(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_admin();
begin
  if not exists (select 1 from public.report_templates where id = p_id) then
    raise exception using errcode = 'P0002', message = 'Template not found.';
  end if;
  update public.report_templates set is_default = false where is_default and id <> p_id;
  update public.report_templates set is_default = true where id = p_id;
  perform ojt_private.log_event(v_uid, 'admin.template_default', 'report_template', p_id);
end $$;

-- ---------------------------------------------------------------------------
-- 8. Service-role RPCs (called only by Edge Functions holding the service key)
-- ---------------------------------------------------------------------------

create or replace function public.svc_status() returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'initialized', exists (select 1 from public.users),
    'login_mode', coalesce((select value #>> '{}' from public.app_settings where key = 'login_mode'), 'pin_only'),
    'group_name', coalesce((select value #>> '{}' from public.app_settings where key = 'group_name'), 'OJT+'))
$$;

-- Rate-limited PIN verification. Serialised with an advisory lock so that a burst
-- of parallel guesses cannot slip past the counters.
--   * per IP:     5 failures / 15 min  → blocked until the window clears
--   * global:    30 failures / 60 min  → all PIN logins paused (defends against IP rotation)
--   * per user (name_and_pin mode only): 5 consecutive failures → 5 min lock,
--     doubling with each further failure (max 24 h)
create or replace function public.svc_pin_login(p_ip text, p_lookup text, p_pin text, p_name text default null)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_ip text := encode(extensions.digest(coalesce(p_ip,'unknown'), 'sha256'), 'hex');
  v_mode text := coalesce((select value #>> '{}' from public.app_settings where key = 'login_mode'), 'pin_only');
  v_fails int; v_oldest timestamptz; v_retry int; u public.users; v_target public.users; v_ok boolean := false;
  v_consec int; v_last_fail timestamptz; v_lock_until timestamptz;
begin
  perform pg_advisory_xact_lock(hashtextextended('ojt:pin_login', 0));
  delete from public.pin_attempts where created_at < now() - interval '7 days';

  if p_pin is null or p_pin !~ '^[0-9]{4}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid_format');
  end if;

  select count(*), min(created_at) into v_fails, v_oldest from public.pin_attempts
   where ip_hash = v_ip and not success and created_at > now() - interval '15 minutes';
  if v_fails >= 5 then
    v_retry := ceil(extract(epoch from (v_oldest + interval '15 minutes' - now())));
    return jsonb_build_object('ok', false, 'error', 'rate_limited', 'retry_after', greatest(v_retry, 1));
  end if;
  select count(*), min(created_at) into v_fails, v_oldest from public.pin_attempts
   where not success and created_at > now() - interval '60 minutes';
  if v_fails >= 30 then
    v_retry := ceil(extract(epoch from (v_oldest + interval '60 minutes' - now())));
    return jsonb_build_object('ok', false, 'error', 'global_rate_limited', 'retry_after', greatest(v_retry, 1));
  end if;

  if v_mode = 'name_and_pin' then
    select * into v_target from public.users where lower(btrim(display_name)) = lower(btrim(coalesce(p_name,''))) and is_active;
    if v_target.id is not null then
      select count(*), max(created_at) into v_consec, v_last_fail from public.pin_attempts a
       where a.user_id = v_target.id and not a.success
         and a.created_at > coalesce((select max(created_at) from public.pin_attempts b
                                      where b.user_id = v_target.id and b.success), '-infinity'::timestamptz)
         and a.created_at > now() - interval '24 hours';
      if v_consec >= 5 then
        v_lock_until := v_last_fail + least(interval '24 hours', interval '5 minutes' * power(2, v_consec - 5));
        if v_lock_until > now() then
          return jsonb_build_object('ok', false, 'error', 'account_locked',
                                    'retry_after', ceil(extract(epoch from v_lock_until - now())));
        end if;
      end if;
      if v_target.pin_lookup = p_lookup and v_target.pin_hash = extensions.crypt(p_pin, v_target.pin_hash) then
        u := v_target; v_ok := true;
      end if;
    else
      perform extensions.crypt(p_pin, extensions.gen_salt('bf', 10));   -- equalise timing
    end if;
  else
    select * into u from public.users where pin_lookup = p_lookup and is_active;
    if u.id is not null then
      v_ok := (u.pin_hash = extensions.crypt(p_pin, u.pin_hash));
    else
      perform extensions.crypt(p_pin, extensions.gen_salt('bf', 10));   -- equalise timing
    end if;
  end if;

  insert into public.pin_attempts(ip_hash, user_id, success)
  values (v_ip, case when v_ok then u.id else v_target.id end, v_ok);

  if not v_ok then
    return jsonb_build_object('ok', false, 'error', 'invalid_pin',
      'remaining', greatest(0, 5 - (select count(*) from public.pin_attempts where ip_hash = v_ip and not success
                                    and created_at > now() - interval '15 minutes')));
  end if;
  return jsonb_build_object('ok', true, 'user_id', u.id, 'auth_user_id', u.auth_user_id, 'display_name', u.display_name);
end $$;

create or replace function public.svc_register_session(p_user_id uuid, p_session_id uuid, p_ip text, p_user_agent text)
returns timestamptz
language plpgsql security definer set search_path = '' as $$
declare v_exp timestamptz := now() + make_interval(hours => ojt_private.setting_int('session_hours', 12));
begin
  insert into public.user_sessions(user_id, auth_session_id, ip_hash, user_agent, expires_at)
  values (p_user_id, p_session_id, encode(extensions.digest(coalesce(p_ip,'unknown'), 'sha256'), 'hex'),
          left(p_user_agent, 300), v_exp)
  on conflict (auth_session_id) do update set revoked_at = null, expires_at = excluded.expires_at, last_seen_at = now();
  perform ojt_private.log_event(p_user_id, 'auth.login', 'user', p_user_id, '{}'::jsonb);
  return v_exp;
end $$;

create or replace function public.svc_create_user(p_display_name text, p_lookup text, p_pin text, p_role text,
                                                  p_actor uuid default null, p_profile jsonb default '{}'::jsonb)
returns uuid
language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  if p_pin !~ '^[0-9]{4}$' then raise exception using errcode = '22023', message = 'PIN must be exactly 4 digits.'; end if;
  if p_actor is not null and not exists (select 1 from public.users where id = p_actor and role = 'admin' and is_active) then
    raise exception using errcode = '42501', message = 'Administrator permission is required.';
  end if;
  if p_actor is null and exists (select 1 from public.users) then
    raise exception using errcode = '42501', message = 'Setup has already been completed.';
  end if;
  begin
    insert into public.users(display_name, role, pin_lookup, pin_hash, full_name, required_hours, agency, school,
                             program, supervisor, start_date, avatar_color)
    values (btrim(p_display_name), coalesce(p_role,'member'), p_lookup, extensions.crypt(p_pin, extensions.gen_salt('bf', 10)),
            nullif(btrim(p_profile->>'full_name'),''), nullif(p_profile->>'required_hours','')::numeric,
            nullif(btrim(p_profile->>'agency'),''), nullif(btrim(p_profile->>'school'),''),
            nullif(btrim(p_profile->>'program'),''), nullif(btrim(p_profile->>'supervisor'),''),
            nullif(p_profile->>'start_date','')::date, coalesce(nullif(p_profile->>'avatar_color',''), '#2563EB'))
    returning id into v_id;
  exception when unique_violation then
    if exists (select 1 from public.users where pin_lookup = p_lookup) then
      raise exception using errcode = '23505', hint = 'pin_taken', message = 'That PIN is already assigned. Choose a different PIN.';
    end if;
    raise exception using errcode = '23505', hint = 'name_taken', message = 'A member with that display name already exists.';
  end;
  perform ojt_private.log_event(coalesce(p_actor, v_id), case when p_actor is null then 'admin.bootstrap' else 'admin.user_create' end,
    'user', v_id, jsonb_build_object('display_name', p_display_name, 'role', p_role),
    format('%s joined the group', btrim(p_display_name)));
  return v_id;
end $$;

create or replace function public.svc_link_auth_user(p_user_id uuid, p_auth_user_id uuid) returns void
language sql security definer set search_path = '' as $$
  update public.users set auth_user_id = p_auth_user_id where id = p_user_id
$$;

create or replace function public.svc_delete_unlinked_user(p_user_id uuid) returns void
language sql security definer set search_path = '' as $$
  -- Compensating action when auth-user creation fails right after svc_create_user.
  -- Users are never hard-deleted (audit rows reference them); the row is retired instead.
  update public.users set is_active = false, display_name = display_name || ' (setup failed ' || left(id::text, 4) || ')',
         pin_lookup = 'void:' || id::text
  where id = p_user_id and auth_user_id is null
$$;

create or replace function public.svc_set_pin(p_user_id uuid, p_lookup text, p_pin text, p_actor uuid) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_pin !~ '^[0-9]{4}$' then raise exception using errcode = '22023', message = 'PIN must be exactly 4 digits.'; end if;
  if not exists (select 1 from public.users where id = p_actor and role = 'admin' and is_active) then
    raise exception using errcode = '42501', message = 'Administrator permission is required.';
  end if;
  begin
    update public.users set pin_lookup = p_lookup, pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf', 10)),
                            pin_set_at = now()
     where id = p_user_id;
  exception when unique_violation then
    raise exception using errcode = '23505', hint = 'pin_taken', message = 'That PIN is already assigned. Choose a different PIN.';
  end;
  if not found then raise exception using errcode = 'P0002', message = 'User not found.'; end if;
  update public.user_sessions set revoked_at = now(), revoked_reason = 'pin_reset'
   where user_id = p_user_id and revoked_at is null;
  perform ojt_private.log_event(p_actor, 'admin.pin_reset', 'user', p_user_id, '{}'::jsonb);
end $$;

-- Per-user AI quota (default 20 generations / hour). Records the use in the audit log.
create or replace function public.svc_ai_quota(p_user_id uuid, p_limit int default 20) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('ojt:ai:' || p_user_id::text, 0));
  if (select count(*) from public.audit_logs where actor_id = p_user_id and action = 'report.ai_generate'
        and created_at > now() - interval '1 hour') >= p_limit then
    return false;
  end if;
  perform ojt_private.log_event(p_user_id, 'report.ai_generate', 'weekly_report', null, '{}'::jsonb);
  return true;
end $$;

create or replace function public.svc_pin_taken(p_lookup text, p_except uuid default null) returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.users where pin_lookup = p_lookup and id is distinct from p_except)
$$;

-- ---------------------------------------------------------------------------
-- 9. Storage (private buckets + policies)
-- ---------------------------------------------------------------------------

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('receipts', 'receipts', false, 10485760, array['image/jpeg','image/png','application/pdf']),
       ('payment-proofs', 'payment-proofs', false, 10485760, array['image/jpeg','image/png','application/pdf'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit,
                               allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists ojt_upload_own_folder on storage.objects;
create policy ojt_upload_own_folder on storage.objects for insert to authenticated
  with check (bucket_id in ('receipts','payment-proofs')
              and ojt_private.current_user_id() is not null
              and (storage.foldername(name))[1] = ojt_private.current_user_id()::text);

drop policy if exists ojt_receipts_read on storage.objects;
create policy ojt_receipts_read on storage.objects for select to authenticated
  using (bucket_id = 'receipts' and ojt_private.current_user_id() is not null and (
           (storage.foldername(name))[1] = ojt_private.current_user_id()::text
        or exists (select 1 from public.expenses e where e.receipt_path = name)));   -- inherits expenses RLS

drop policy if exists ojt_proofs_read on storage.objects;
create policy ojt_proofs_read on storage.objects for select to authenticated
  using (bucket_id = 'payment-proofs' and ojt_private.current_user_id() is not null and (
           (storage.foldername(name))[1] = ojt_private.current_user_id()::text
        or exists (select 1 from public.payments p where p.proof_path = name)));     -- inherits payments RLS

-- Owners may delete only orphan uploads (e.g. the form failed after upload).
drop policy if exists ojt_delete_orphans on storage.objects;
create policy ojt_delete_orphans on storage.objects for delete to authenticated
  using (bucket_id in ('receipts','payment-proofs')
         and (storage.foldername(name))[1] = ojt_private.current_user_id()::text
         and not exists (select 1 from public.expenses e where e.receipt_path = name)
         and not exists (select 1 from public.payments p where p.proof_path = name));

-- ---------------------------------------------------------------------------
-- 10. Privileges — deny by default, then grant precisely
-- ---------------------------------------------------------------------------

revoke all on all tables    in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;
revoke execute on all functions in schema public      from public, anon, authenticated;
revoke execute on all functions in schema ojt_private from public, anon;

grant select on public.app_settings, public.report_templates, public.ojt_logs, public.ojt_log_revisions,
                public.weekly_reports, public.expenses, public.expense_splits, public.payments,
                public.payment_confirmations, public.payment_adjustments, public.notifications, public.audit_logs
  to authenticated;
grant insert, update, delete on public.weekly_reports   to authenticated;
grant insert, update, delete on public.report_templates to authenticated;

grant execute on function
  public.me(), public.update_my_profile(jsonb), public.list_members(), public.revoke_current_session(),
  public.touch_session(),
  public.save_ojt_log(jsonb), public.submit_ojt_log(uuid), public.correct_ojt_log(uuid, jsonb, text),
  public.delete_draft_log(uuid),
  public.delete_ojt_log(uuid),
  public.group_overview(), public.group_calendar(date, date), public.group_activity(int), public.group_balances(),
  public.create_expense(jsonb), public.void_expense(uuid, text),
  public.create_payment(jsonb), public.respond_payment(uuid, text, text), public.cancel_payment(uuid, text),
  public.request_adjustment(jsonb), public.respond_adjustment(uuid, boolean, text),
  public.mark_notifications_read(uuid[]),
  public.admin_list_users(), public.admin_update_user(uuid, jsonb), public.admin_revoke_sessions(uuid),
  public.admin_update_settings(jsonb), public.admin_set_default_template(uuid)
  to authenticated;

grant execute on function
  public.svc_status(), public.svc_pin_login(text, text, text, text), public.svc_register_session(uuid, uuid, text, text),
  public.svc_create_user(text, text, text, text, uuid, jsonb), public.svc_link_auth_user(uuid, uuid),
  public.svc_delete_unlinked_user(uuid), public.svc_set_pin(uuid, text, text, uuid), public.svc_pin_taken(text, uuid),
  public.svc_ai_quota(uuid, int)
  to service_role;

-- Helpers used inside RLS policies must be executable by the querying role.
grant execute on function ojt_private.current_user_id(), ojt_private.is_admin(), ojt_private.can_see_expense(uuid)
  to authenticated;
grant execute on all functions in schema ojt_private to service_role;

-- Future objects created by migrations should also be closed by default.
alter default privileges in schema public revoke execute on functions from public, anon, authenticated;
alter default privileges in schema public revoke all on tables from anon, authenticated;

commit;
