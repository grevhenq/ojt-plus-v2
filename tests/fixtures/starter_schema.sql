-- OJT+ Supabase starter schema
-- IMPORTANT: Apply in a new Supabase project and review before production.
-- This schema intentionally does NOT implement a four-digit PIN as Supabase Auth.
-- A secure production deployment should use a trusted Edge Function to verify PINs,
-- issue short-lived sessions, and expose only narrowly scoped RPC operations.
create extension if not exists pgcrypto;

create table if not exists public.ojt_users (
  id uuid primary key default gen_random_uuid(),
  display_name text not null,
  pin_hash text not null,
  required_hours numeric(8,2) not null default 300 check (required_hours > 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.ojt_logs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.ojt_users(id),
  work_date date not null,
  time_in time not null,
  break_start time,
  break_end time,
  time_out time not null,
  rendered_hours numeric(7,2) not null check (rendered_hours > 0 and rendered_hours <= 24),
  overtime_hours numeric(7,2) not null default 0 check (overtime_hours >= 0),
  accomplishment text not null,
  tasks text,
  skills text,
  challenges text,
  remarks text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(user_id, work_date)
);

create table if not exists public.weekly_reports (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.ojt_users(id),
  week_start date not null,
  week_end date not null,
  report_text text not null,
  created_at timestamptz not null default now(),
  unique(user_id, week_start)
);

create table if not exists public.expenses (
  id uuid primary key default gen_random_uuid(),
  title text not null,
  category text not null,
  amount numeric(12,2) not null check (amount > 0),
  expense_date date not null,
  payer_id uuid not null references public.ojt_users(id),
  description text,
  receipt_object_path text,
  created_by uuid not null references public.ojt_users(id),
  created_at timestamptz not null default now()
);

create table if not exists public.expense_splits (
  id uuid primary key default gen_random_uuid(),
  expense_id uuid not null references public.expenses(id),
  user_id uuid not null references public.ojt_users(id),
  share_amount numeric(12,2) not null check (share_amount >= 0),
  created_at timestamptz not null default now(),
  unique(expense_id,user_id)
);

create table if not exists public.payments (
  id uuid primary key default gen_random_uuid(),
  sender_id uuid not null references public.ojt_users(id),
  recipient_id uuid not null references public.ojt_users(id),
  amount numeric(12,2) not null check (amount > 0),
  payment_date date not null,
  payment_method text not null,
  reference_number text,
  remarks text,
  status text not null default 'PENDING'
    check (status in ('PENDING','CONFIRMED','DISPUTED','REVERSED')),
  submitted_at timestamptz not null default now(),
  confirmed_at timestamptz,
  confirmed_by uuid references public.ojt_users(id),
  reversal_of uuid references public.payments(id),
  check(sender_id <> recipient_id)
);

create table if not exists public.audit_logs (
  id bigint generated always as identity primary key,
  actor_id uuid references public.ojt_users(id),
  action text not null,
  entity_type text not null,
  entity_id uuid,
  event_data jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create table if not exists public.app_settings (
  key text primary key,
  value jsonb not null,
  updated_at timestamptz not null default now()
);

create index if not exists idx_logs_user_date on public.ojt_logs(user_id,work_date);
create index if not exists idx_expenses_date on public.expenses(expense_date desc);
create index if not exists idx_payments_sender on public.payments(sender_id,status);
create index if not exists idx_payments_recipient on public.payments(recipient_id,status);

-- Immutable confirmed payment guard. Corrections should be represented by a new
-- reversal/adjustment record, never by changing the original confirmed payment.
create or replace function public.prevent_confirmed_payment_mutation()
returns trigger language plpgsql as $$
begin
  if old.status = 'CONFIRMED' then
    raise exception 'Confirmed payments are immutable. Create a reversal or adjustment.';
  end if;
  return new;
end; $$;

drop trigger if exists trg_payment_immutable on public.payments;
create trigger trg_payment_immutable
before update or delete on public.payments
for each row execute function public.prevent_confirmed_payment_mutation();

-- Row-level security is enabled, but policies are intentionally not opened here.
-- Do NOT enable anonymous table access. Use a verified Edge Function and narrowly
-- scoped RPCs; never put the service-role key in index.html.
alter table public.ojt_users enable row level security;
alter table public.ojt_logs enable row level security;
alter table public.weekly_reports enable row level security;
alter table public.expenses enable row level security;
alter table public.expense_splits enable row level security;
alter table public.payments enable row level security;
alter table public.audit_logs enable row level security;
alter table public.app_settings enable row level security;

-- This function is intended to be called only by a trusted backend after verifying
-- the recipient's authenticated identity. Do not expose it as an unrestricted anon RPC.
create or replace function public.confirm_payment(p_payment_id uuid, p_recipient_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare p public.payments%rowtype;
begin
  select * into p from public.payments where id = p_payment_id for update;
  if not found then raise exception 'Payment not found'; end if;
  if p.recipient_id <> p_recipient_id then raise exception 'Not authorized'; end if;
  if p.status <> 'PENDING' then raise exception 'Payment is not pending'; end if;
  update public.payments
    set status='CONFIRMED', confirmed_at=now(), confirmed_by=p_recipient_id
    where id=p_payment_id;
  insert into public.audit_logs(actor_id,action,entity_type,entity_id,event_data)
  values(p_recipient_id,'PAYMENT_CONFIRMED','payment',p_payment_id,
    jsonb_build_object('amount',p.amount,'sender_id',p.sender_id,'recipient_id',p.recipient_id));
end; $$;

-- Before production:
-- 1. Add an Edge Function for PIN verification with rate limiting and a strong server-side
--    secret/hash strategy. Four-digit PINs have only 10,000 possibilities; enforce lockouts.
-- 2. Issue short-lived signed sessions; do not trust user_id supplied by the browser.
-- 3. Implement RLS policies based on verified session claims or route all data through
--    Edge Functions. Keep service-role credentials server-side only.
-- 4. Restrict receipt bucket access with authorization checks and signed URLs.
-- 5. Add audit triggers for log edits, expense inserts, split inserts, and payment events.
-- 6. Configure admin actions through server-side authorization, not frontend flags.
