-- OJT+ — Calendar events, reminders and member email addresses.
-- Run once in the Supabase SQL editor AFTER schema.sql (safe to re-run).
-- It only ADDS things: old Daily Logs, Weekly Reports and templates stay in the
-- database untouched (the app no longer shows them).
begin;

-- ---------------------------------------------------------------------------
-- 1. Member email (used to pre-fill Gmail recipients)
-- ---------------------------------------------------------------------------
alter table public.users add column if not exists email text
  check (email is null or (char_length(email) <= 254 and email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'));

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
    'supervisor', u.supervisor, 'start_date', u.start_date, 'avatar_color', u.avatar_color, 'email', u.email,
    'required_hours', coalesce(u.required_hours, (v_settings->>'required_hours')::numeric, 300),
    'session_expires_at', v_exp, 'today', ojt_private.local_today(), 'settings', v_settings);
end $$;

create or replace function public.update_my_profile(p jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user();
begin
  if p ? 'email' and nullif(btrim(p->>'email'), '') is not null
     and btrim(p->>'email') !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    raise exception using errcode = '22023', message = 'Enter a valid email address.';
  end if;
  update public.users set
    full_name    = case when p ? 'full_name'    then nullif(btrim(p->>'full_name'), '')    else full_name end,
    agency       = case when p ? 'agency'       then nullif(btrim(p->>'agency'), '')       else agency end,
    school       = case when p ? 'school'       then nullif(btrim(p->>'school'), '')       else school end,
    program      = case when p ? 'program'      then nullif(btrim(p->>'program'), '')      else program end,
    supervisor   = case when p ? 'supervisor'   then nullif(btrim(p->>'supervisor'), '')   else supervisor end,
    start_date   = case when p ? 'start_date'   then nullif(p->>'start_date', '')::date    else start_date end,
    email        = case when p ? 'email'        then lower(nullif(btrim(p->>'email'), '')) else email end,
    avatar_color = case when p ? 'avatar_color' then coalesce(nullif(p->>'avatar_color',''), avatar_color) else avatar_color end
  where id = v_uid;
  perform ojt_private.log_event(v_uid, 'profile.update', 'user', v_uid, '{}'::jsonb);
  return public.me();
end $$;

-- list_members() gains an email column; the return type changes, so drop first.
drop function if exists public.list_members();
create function public.list_members() returns table(id uuid, display_name text, avatar_color text, role text, email text)
language sql stable security definer set search_path = '' as $$
  select u.id, u.display_name, u.avatar_color, u.role, u.email
  from public.users u
  where u.is_active and ojt_private.current_user_id() is not null
  order by lower(u.display_name)
$$;

-- ---------------------------------------------------------------------------
-- 2. Shared group calendar
-- ---------------------------------------------------------------------------
create table if not exists public.events (
  id              uuid primary key default gen_random_uuid(),
  title           text not null check (char_length(btrim(title)) between 1 and 120),
  starts_on       date not null,
  ends_on         date not null,
  all_day         boolean not null default false,
  start_time      time,
  end_time        time,
  location        text check (location is null or char_length(location) <= 160),
  notes           text check (notes is null or char_length(notes) <= 2000),
  kind            text not null default 'EVENT' check (kind in ('EVENT','REMINDER')),
  remind_minutes  integer check (remind_minutes is null or remind_minutes between 0 and 20160),
  created_by      uuid not null references public.users(id),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),
  check (ends_on >= starts_on and ends_on - starts_on <= 31),
  check (all_day or start_time is not null),
  check (all_day or end_time is null or ends_on > starts_on or end_time >= start_time)
);
create index if not exists events_starts_on on public.events(starts_on);

alter table public.events enable row level security;
drop policy if exists events_member_read on public.events;
create policy events_member_read on public.events for select to authenticated
  using (ojt_private.current_user_id() is not null);
grant select on public.events to authenticated;

-- Create or edit an event. Members edit their own events; administrators edit any.
create or replace function public.save_event(p jsonb) returns public.events
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := ojt_private.require_user();
  v_id uuid := nullif(p->>'id', '')::uuid;
  v_row public.events;
  v_all boolean := coalesce((p->>'all_day')::boolean, false);
  v_start date := (p->>'starts_on')::date;
  v_end date := coalesce(nullif(p->>'ends_on', '')::date, (p->>'starts_on')::date);
  v_title text := btrim(coalesce(p->>'title', ''));
  v_kind text := coalesce(nullif(p->>'kind', ''), 'EVENT');
begin
  if v_title = '' then raise exception using errcode = '22023', message = 'Enter a title.'; end if;
  if v_start is null then raise exception using errcode = '22023', message = 'Choose a date.'; end if;
  if not v_all and nullif(p->>'start_time', '') is null then
    raise exception using errcode = '22023', message = 'Choose a start time, or mark it all-day.';
  end if;
  if v_id is null then
    insert into public.events(title, starts_on, ends_on, all_day, start_time, end_time, location, notes, kind, remind_minutes, created_by)
    values (v_title, v_start, v_end, v_all,
            case when v_all then null else (p->>'start_time')::time end,
            case when v_all then null else nullif(p->>'end_time', '')::time end,
            nullif(btrim(p->>'location'), ''), nullif(btrim(p->>'notes'), ''), v_kind,
            nullif(p->>'remind_minutes', '')::int, v_uid)
    returning * into v_row;
    insert into public.notifications(user_id, kind, title, body, entity_type, entity_id)
    select u.id, 'event.added', case when v_kind = 'REMINDER' then 'New group reminder' else 'New group event' end,
           (select display_name from public.users where id = v_uid) || ' added “' || v_row.title || '” on ' || to_char(v_row.starts_on, 'Mon FMDD') || '.',
           'event', v_row.id
    from public.users u where u.is_active and u.id <> v_uid;
    perform ojt_private.log_event(v_uid, 'event.create', 'event', v_row.id, '{}'::jsonb,
      'added ' || case when v_kind = 'REMINDER' then 'a reminder' else 'an event' end || ' “' || v_row.title || '” on ' || to_char(v_row.starts_on, 'Mon FMDD'));
  else
    select * into v_row from public.events where id = v_id for update;
    if not found then raise exception using errcode = 'P0002', message = 'Event not found.'; end if;
    if v_row.created_by <> v_uid and not ojt_private.is_admin() then
      raise exception using errcode = '42501', message = 'Only the person who added this event, or an administrator, can change it.';
    end if;
    update public.events set title = v_title, starts_on = v_start, ends_on = v_end, all_day = v_all,
      start_time = case when v_all then null else (p->>'start_time')::time end,
      end_time = case when v_all then null else nullif(p->>'end_time', '')::time end,
      location = nullif(btrim(p->>'location'), ''), notes = nullif(btrim(p->>'notes'), ''), kind = v_kind,
      remind_minutes = nullif(p->>'remind_minutes', '')::int, updated_at = now()
    where id = v_id returning * into v_row;
    perform ojt_private.log_event(v_uid, 'event.update', 'event', v_row.id, '{}'::jsonb);
  end if;
  return v_row;
end $$;

create or replace function public.delete_event(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_row public.events;
begin
  select * into v_row from public.events where id = p_id for update;
  if not found then raise exception using errcode = 'P0002', message = 'Event not found.'; end if;
  if v_row.created_by <> v_uid and not ojt_private.is_admin() then
    raise exception using errcode = '42501', message = 'Only the person who added this event, or an administrator, can delete it.';
  end if;
  delete from public.events where id = p_id;
  perform ojt_private.log_event(v_uid, 'event.delete', 'event', p_id, jsonb_build_object('title', v_row.title),
    'removed “' || v_row.title || '” from the calendar');
end $$;

-- AI email polish quota (separate counter from the old report quota).
create or replace function public.svc_ai_email_quota(p_user_id uuid, p_limit int default 30) returns boolean
language plpgsql security definer set search_path = '' as $$
begin
  perform pg_advisory_xact_lock(hashtextextended('ojt:ai-email:' || p_user_id::text, 0));
  if (select count(*) from public.audit_logs where actor_id = p_user_id and action = 'email.ai_enhance'
        and created_at > now() - interval '1 hour') >= p_limit then
    return false;
  end if;
  perform ojt_private.log_event(p_user_id, 'email.ai_enhance', 'user', p_user_id, '{}'::jsonb);
  return true;
end $$;

revoke execute on function public.list_members(), public.save_event(jsonb), public.delete_event(uuid),
  public.svc_ai_email_quota(uuid, int) from public, anon, authenticated;
grant execute on function public.me(), public.update_my_profile(jsonb), public.list_members(),
  public.save_event(jsonb), public.delete_event(uuid) to authenticated;
grant execute on function public.svc_ai_email_quota(uuid, int) to service_role;

commit;
