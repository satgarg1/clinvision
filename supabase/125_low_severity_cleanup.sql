-- ============================================================
-- ClinVision, migration 125: a set of small fixes from the December 2026 review (low severity).
--
--  1. The booking notification table had no reader and no clean-up, and any staff login could write anything into it.
--     Staff can no longer write to it, and rows older than 30 days are removed.
--  2. A patient's phone number must be 10 digits when it is saved or changed.
--  3. A doctor's break length (0 to 600 minutes) and status note (200 characters) have limits, and reception or a doctor
--     can no longer change a doctor's gender; nobody but the platform owner can change a clinic's creation date or its
--     admin email through the API.
--  4. The last active admin of a clinic cannot be deactivated, even by two admins at the same moment.
--  5. Functions that only a signed-in user can use no longer accept calls from people who are not signed in (the few that
--     the public queue page, the waiting-room board and the login page need are left alone).
--  6. Indexes for the lists that every page reads; the day on a new patient row follows India time; the platform admin
--     volume counts use India time.
--
-- Safe to run more than once. Run this once in the Supabase SQL Editor, after 124.
-- ============================================================

-- ---- 1. notifications ----
drop policy if exists "clinic notifications insert" on public.notifications;
delete from public.notifications where created_at < now() - interval '30 days';

-- ---- 2. patient phone numbers ----
create or replace function public.check_patient_phone()
returns trigger
language plpgsql
as $$
begin
  if new.phone is not null and new.phone <> '' and new.phone !~ '^[0-9]{10}$' then
    if tg_op = 'INSERT' or new.phone is distinct from old.phone then
      raise exception 'A phone number must be 10 digits.';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists patients_check_phone on public.patients;
create trigger patients_check_phone
  before insert or update of phone on public.patients
  for each row execute function public.check_patient_phone();

-- ---- 3. doctors and clinics ----
create or replace function public.restrict_doctor_roster_edits()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  -- The SQL Editor and the server functions are not logged-in users.
  if current_user not in ('authenticated', 'anon') then
    return new;
  end if;
  if public.my_role() = 'admin' then
    return new;
  end if;
  if new.name is distinct from old.name
     or new.specialty is distinct from old.specialty
     or new.is_active is distinct from old.is_active
     or new.clinic_id is distinct from old.clinic_id
     or new.fee_normal is distinct from old.fee_normal
     or new.fee_emergency is distinct from old.fee_emergency
     or new.hpr_id is distinct from old.hpr_id
     or new.qualification is distinct from old.qualification
     or new.registration_number is distinct from old.registration_number
     or new.gender is distinct from old.gender then
    raise exception 'Only a clinic admin can edit the doctor roster.';
  end if;
  return new;
end;
$$;

update public.doctors set delay_mins = least(greatest(delay_mins, 0), 600)
  where delay_mins < 0 or delay_mins > 600;
update public.doctors set status_note = left(status_note, 200)
  where char_length(status_note) > 200;
alter table public.doctors drop constraint if exists doctors_delay_mins_range;
alter table public.doctors add constraint doctors_delay_mins_range check (delay_mins between 0 and 600);
alter table public.doctors drop constraint if exists doctors_status_note_len;
alter table public.doctors add constraint doctors_status_note_len check (char_length(status_note) <= 200);

create or replace function public.guard_clinic_billing_columns()
returns trigger
language plpgsql
as $$
begin
  if current_user in ('authenticated', 'anon') and not public.is_platform_admin() then
    if new.subscription_status is distinct from old.subscription_status
       or new.trial_ends_at is distinct from old.trial_ends_at
       or new.subscription_fee_inr is distinct from old.subscription_fee_inr
       or new.subscription_paid_from is distinct from old.subscription_paid_from
       or new.subscription_paid_to is distinct from old.subscription_paid_to
       or new.admin_note is distinct from old.admin_note
       or new.next_invoice_number is distinct from old.next_invoice_number
       or new.next_pharmacy_invoice_number is distinct from old.next_pharmacy_invoice_number then
      raise exception 'Subscription and billing counters can only be changed by the platform admin.';
    end if;
    if new.admin_email is distinct from old.admin_email or new.created_at is distinct from old.created_at then
      raise exception 'The clinic''s sign-up email and creation date cannot be changed here.';
    end if;
  end if;
  return new;
end;
$$;

-- ---- 4. the last active admin ----
create or replace function public.set_staff_active_cascade(target_profile_id uuid, new_active boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  linked_doctor uuid;
  v_clinic_id uuid;
begin
  if coalesce(public.my_role(), '') <> 'admin' then
    raise exception 'Only a clinic admin can change a staff member''s status.';
  end if;
  if target_profile_id = auth.uid() and new_active = false then
    raise exception 'You can''t deactivate your own account.';
  end if;
  v_clinic_id := public.my_clinic_id();

  if new_active = false and exists (
    select 1 from public.profiles where id = target_profile_id and clinic_id = v_clinic_id and role = 'admin'
  ) then
    -- Lock the clinic's active admins first, so two admins deactivating each other at once are handled one by one.
    perform 1 from public.profiles where clinic_id = v_clinic_id and role = 'admin' and is_active = true for update;
    if not exists (
      select 1 from public.profiles
      where clinic_id = v_clinic_id and role = 'admin' and is_active = true and id <> target_profile_id
    ) then
      raise exception 'A clinic must keep at least one active admin.';
    end if;
  end if;

  select doctor_id into linked_doctor
  from public.profiles
  where id = target_profile_id and clinic_id = v_clinic_id;

  update public.profiles
  set is_active = new_active
  where id = target_profile_id and clinic_id = v_clinic_id;

  -- If this login belongs to a doctor, their roster entry moves with them too.
  if linked_doctor is not null then
    update public.doctors
    set is_active = new_active
    where id = linked_doctor and clinic_id = v_clinic_id;
  end if;
end;
$$;

-- ---- 5. signed-in-only functions stop answering anonymous callers ----
do $$
declare
  fn record;
  v_had_auth boolean;
  v_count integer := 0;
begin
  for fn in
    select p.oid, p.proname, pg_get_function_identity_arguments(p.oid) as args
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.prosecdef
      and p.prorettype <> 'trigger'::regtype
      -- the few that people who are not signed in really use
      and p.proname not in (
        'email_for_staff_phone', 'resolve_queue_code', 'get_queue_status',
        'submit_visit_feedback', 'redeem_daily_board_code', 'get_display_board_by_session'
      )
      -- helpers that table rules call
      and p.proname !~ '^(my_|is_|has_)'
      and p.proname not in ('board_day', 'generate_queue_code', 'clinic_subscription_active')
  loop
    v_had_auth := has_function_privilege('authenticated', fn.oid, 'execute');
    execute format('revoke execute on function public.%I(%s) from public, anon', fn.proname, fn.args);
    if v_had_auth then
      execute format('grant execute on function public.%I(%s) to authenticated', fn.proname, fn.args);
    end if;
    v_count := v_count + 1;
  end loop;
  raise notice 'Closed % functions to people who are not signed in.', v_count;
end;
$$;

-- ---- 6. indexes, India-time defaults ----
create index if not exists patients_clinic_token_date_idx on public.patients (clinic_id, token_date);
create index if not exists invoices_clinic_type_date_idx on public.invoices (clinic_id, invoice_type, invoice_date);

do $$
begin
  create index if not exists doctor_status_log_doctor_day_idx
    on public.doctor_status_log (doctor_id, ((started_at at time zone 'Asia/Kolkata')::date));
exception when others then
  raise notice 'Skipped the status log index (%); everything else is fine.', sqlerrm;
end;
$$;

alter table public.patients alter column token_date set default ((now() at time zone 'Asia/Kolkata')::date);

create or replace function public.admin_get_clinic_patient_volume(
  target_clinic_id uuid, p_start date default null, p_end date default null
)
returns table (booked_count int, seen_count int)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_platform_admin() then
    raise exception 'Not authorized.';
  end if;
  return query
    select
      count(*)::int,
      count(*) filter (where status = 'done')::int
    from public.patients
    where clinic_id = target_clinic_id
      and removed_at is null
      and (p_start is null or coalesce(booked_date, (created_at at time zone 'Asia/Kolkata')::date) >= p_start)
      and (p_end is null or coalesce(booked_date, (created_at at time zone 'Asia/Kolkata')::date) <= p_end);
end;
$$;
