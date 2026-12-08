-- ============================================================================
-- OJT+ — upgrade a project that ran the OJT+ *starter* schema.sql
-- ============================================================================
-- Run this ONCE (SQL Editor → paste → Run), THEN run
-- supabase/migrations/20261208000000_ojt_plus_v2.sql.
--
-- Why a backup schema instead of ALTER TABLE: the starter and v2 share table
-- names (ojt_logs, payments, expenses …) but have incompatible shapes — the
-- starter stores money as numeric pesos, hours as numeric, PINs in an unspecified
-- hash format, and has no sessions. Nothing is dropped: every starter table,
-- with its rows, indexes and triggers, moves into the `starter_backup` schema,
-- which no API role can read.
--
-- The starter index.html never wrote to Supabase (it kept data in the browser's
-- localStorage), so in practice these tables are empty. If you inserted rows by
-- hand, they remain in starter_backup for reference; members must be re-created
-- by an administrator in OJT+ 2.0 with new PINs (starter PIN hashes cannot be
-- verified by the v2 scheme).
--
-- Safe to re-run: objects already moved are skipped.
-- ============================================================================

begin;

create schema if not exists starter_backup;
revoke all on schema starter_backup from public;
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on schema starter_backup from %I', r);
    end if;
  end loop;
end $$;

do $$
declare
  t text;
  starter_tables text[] := array[
    -- children first is not required for SET SCHEMA; FKs follow the tables.
    'ojt_users', 'ojt_logs', 'weekly_reports', 'expenses', 'expense_splits',
    'payments', 'audit_logs', 'app_settings'];
  v2_marker boolean;
begin
  -- Refuse to run on a database that already has OJT+ 2.0 (public.users + user_sessions).
  select to_regclass('public.user_sessions') is not null into v2_marker;
  if v2_marker then
    raise exception 'OJT+ 2.0 is already installed (public.user_sessions exists). This script is only for starter databases.';
  end if;

  foreach t in array starter_tables loop
    if to_regclass('public.' || t) is not null then
      if to_regclass('starter_backup.' || t) is not null then
        raise exception 'starter_backup.% already exists; inspect it before re-running.', t;
      end if;
      execute format('alter table public.%I set schema starter_backup', t);
      raise notice 'moved public.% → starter_backup.%', t, t;
    end if;
  end loop;

  -- Starter functions: move them with the tables (the payment trigger keeps working on the backup copy).
  if to_regprocedure('public.prevent_confirmed_payment_mutation()') is not null then
    alter function public.prevent_confirmed_payment_mutation() set schema starter_backup;
  end if;
  -- The starter confirm_payment(uuid, uuid) trusted a caller-supplied recipient id. Remove it from the API.
  if to_regprocedure('public.confirm_payment(uuid, uuid)') is not null then
    alter function public.confirm_payment(uuid, uuid) set schema starter_backup;
    revoke all on function starter_backup.confirm_payment(uuid, uuid) from public;
  end if;
end $$;

-- Lock every moved object away from the API roles.
do $$
declare r text;
begin
  foreach r in array array['anon', 'authenticated'] loop
    if exists (select 1 from pg_roles where rolname = r) then
      execute format('revoke all on all tables in schema starter_backup from %I', r);
      execute format('revoke all on all functions in schema starter_backup from %I', r);
    end if;
  end loop;
end $$;

commit;

-- Next: run supabase/migrations/20261208000000_ojt_plus_v2.sql
