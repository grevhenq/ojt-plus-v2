-- OJT+ — Calendar attendees: events for the whole group, for chosen people, or just for you.
-- Run once in the Supabase SQL editor AFTER 20261210000000_calendar_email.sql (safe to re-run).
--   attendees = null            → whole group (as before; existing events stay shared)
--   attendees = {creator}       → personal ("Just me"): only the creator sees it
--   attendees = {creator, ...}  → only those members see it
begin;

alter table public.events add column if not exists attendees uuid[];

-- Who can see an event.
create or replace function ojt_private.can_see_event(p_attendees uuid[], p_created_by uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select ojt_private.current_user_id() is not null
     and (p_attendees is null
          or p_created_by = ojt_private.current_user_id()
          or ojt_private.current_user_id() = any(p_attendees))
$$;

drop policy if exists events_member_read on public.events;
create policy events_member_read on public.events for select to authenticated
  using (ojt_private.can_see_event(attendees, created_by));

-- Create or edit an event. Members edit their own events; administrators edit any event they can see.
create or replace function public.save_event(p jsonb) returns public.events
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := ojt_private.require_user();
  v_id uuid := nullif(p->>'id', '')::uuid;
  v_row public.events;
  v_old uuid[];
  v_owner uuid;
  v_att uuid[];
  v_all boolean := coalesce((p->>'all_day')::boolean, false);
  v_start date := (p->>'starts_on')::date;
  v_end date := coalesce(nullif(p->>'ends_on', '')::date, (p->>'starts_on')::date);
  v_title text := btrim(coalesce(p->>'title', ''));
  v_kind text := coalesce(nullif(p->>'kind', ''), 'EVENT');
  v_who text;
begin
  if v_title = '' then raise exception using errcode = '22023', message = 'Enter a title.'; end if;
  if v_start is null then raise exception using errcode = '22023', message = 'Choose a date.'; end if;
  if not v_all and nullif(p->>'start_time', '') is null then
    raise exception using errcode = '22023', message = 'Choose a start time, or mark it all-day.';
  end if;

  if v_id is not null then
    select * into v_row from public.events where id = v_id for update;
    if not found or not ojt_private.can_see_event(v_row.attendees, v_row.created_by) then
      raise exception using errcode = 'P0002', message = 'Event not found.';
    end if;
    if v_row.created_by <> v_uid and not ojt_private.is_admin() then
      raise exception using errcode = '42501', message = 'Only the person who added this event, or an administrator, can change it.';
    end if;
    v_owner := v_row.created_by;
    v_old := v_row.attendees;
  else
    v_owner := v_uid;
  end if;

  -- attendees: JSON null / missing = whole group; otherwise the owner plus the chosen active members.
  if jsonb_typeof(p->'attendees') = 'array' then
    select array_agg(distinct x) into v_att
    from (select v_owner as x union select (e)::uuid from jsonb_array_elements_text(p->'attendees') e) s;
    if exists (select 1 from unnest(v_att) a where not exists (select 1 from public.users u where u.id = a and u.is_active)) then
      raise exception using errcode = '22023', message = 'Pick active members only.';
    end if;
  end if;

  if v_id is null then
    insert into public.events(title, starts_on, ends_on, all_day, start_time, end_time, location, notes, kind, remind_minutes, attendees, created_by)
    values (v_title, v_start, v_end, v_all,
            case when v_all then null else (p->>'start_time')::time end,
            case when v_all then null else nullif(p->>'end_time', '')::time end,
            nullif(btrim(p->>'location'), ''), nullif(btrim(p->>'notes'), ''), v_kind,
            nullif(p->>'remind_minutes', '')::int, v_att, v_uid)
    returning * into v_row;
    select display_name into v_who from public.users where id = v_uid;
    insert into public.notifications(user_id, kind, title, body, entity_type, entity_id)
    select u.id, 'event.added',
           case when v_att is not null then 'You’re invited: ' || v_row.title
                when v_kind = 'REMINDER' then 'New group reminder' else 'New group event' end,
           v_who || ' added ' || case when v_att is not null then 'you to ' else '' end || '“' || v_row.title || '” on ' || to_char(v_row.starts_on, 'Mon FMDD') || '.',
           'event', v_row.id
    from public.users u
    where u.is_active and u.id <> v_uid and (v_att is null or u.id = any(v_att));
    -- Only whole-group events appear in the group's Recent activity.
    perform ojt_private.log_event(v_uid, 'event.create', 'event', v_row.id, '{}'::jsonb,
      case when v_att is null then 'added ' || case when v_kind = 'REMINDER' then 'a reminder' else 'an event' end
           || ' “' || v_row.title || '” on ' || to_char(v_row.starts_on, 'Mon FMDD') end);
  else
    update public.events set title = v_title, starts_on = v_start, ends_on = v_end, all_day = v_all,
      start_time = case when v_all then null else (p->>'start_time')::time end,
      end_time = case when v_all then null else nullif(p->>'end_time', '')::time end,
      location = nullif(btrim(p->>'location'), ''), notes = nullif(btrim(p->>'notes'), ''), kind = v_kind,
      remind_minutes = nullif(p->>'remind_minutes', '')::int, attendees = v_att, updated_at = now()
    where id = v_id returning * into v_row;
    -- Tell people who were just added (not everyone again).
    if v_att is not null then
      select display_name into v_who from public.users where id = v_uid;
      insert into public.notifications(user_id, kind, title, body, entity_type, entity_id)
      select u.id, 'event.added', 'You’re invited: ' || v_row.title,
             v_who || ' added you to “' || v_row.title || '” on ' || to_char(v_row.starts_on, 'Mon FMDD') || '.', 'event', v_row.id
      from public.users u
      where u.is_active and u.id <> v_uid and u.id = any(v_att) and v_old is not null and not (u.id = any(v_old));
    end if;
    perform ojt_private.log_event(v_uid, 'event.update', 'event', v_row.id, '{}'::jsonb);
  end if;
  return v_row;
end $$;

create or replace function public.delete_event(p_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := ojt_private.require_user(); v_row public.events;
begin
  select * into v_row from public.events where id = p_id for update;
  if not found or not ojt_private.can_see_event(v_row.attendees, v_row.created_by) then
    raise exception using errcode = 'P0002', message = 'Event not found.';
  end if;
  if v_row.created_by <> v_uid and not ojt_private.is_admin() then
    raise exception using errcode = '42501', message = 'Only the person who added this event, or an administrator, can delete it.';
  end if;
  delete from public.events where id = p_id;
  perform ojt_private.log_event(v_uid, 'event.delete', 'event', p_id, jsonb_build_object('title', v_row.title),
    case when v_row.attendees is null then 'removed “' || v_row.title || '” from the calendar' end);
end $$;

revoke execute on function ojt_private.can_see_event(uuid[], uuid) from public, anon;
grant execute on function ojt_private.can_see_event(uuid[], uuid) to authenticated;
revoke execute on function public.save_event(jsonb), public.delete_event(uuid) from public, anon;
grant execute on function public.save_event(jsonb), public.delete_event(uuid) to authenticated;

commit;
