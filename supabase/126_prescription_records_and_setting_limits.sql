-- ============================================================
-- ClinVision, migration 126: prescriptions can only be written through the prescription function, patients and
-- doctors cannot be deleted through the API, and clinic settings have sensible limits.
--
--  1. Until now a doctor or admin could, through the API, add a prescription directly or add medicine lines to an
--     already printed one (and set any date or author). Prescriptions and their lines can now only be created by the
--     prescription function (which sets the author and the date itself). The app never did it any other way.
--  2. Deleting a patient or a doctor row used to delete their prescriptions with it. The prescription now blocks that
--     delete, and the API no longer allows deleting patients or doctors at all (visits are removed with "Remove
--     visit", doctors are deactivated).
--  3. Clinic settings: slot length 5 to 240 minutes, capacity 1 to 100 patients, grace window 0 to 240 minutes,
--     follow-up buffer 0 to 365 days, closing time after opening time. Values outside that are brought inside first.
--
-- Safe to run more than once. Run this once in the Supabase SQL Editor, after 125.
-- ============================================================

-- ---- 1. prescriptions are written only by the prescription function ----
do $$
declare
  pol record;
begin
  for pol in
    select schemaname, tablename, policyname
    from pg_policies
    where schemaname = 'public'
      and tablename in ('prescriptions', 'prescription_items')
      and cmd in ('INSERT', 'UPDATE', 'DELETE', 'ALL')
  loop
    execute format('drop policy %I on %I.%I', pol.policyname, pol.schemaname, pol.tablename);
  end loop;
end;
$$;

-- ---- 2. a prescription is never deleted along with a patient or a doctor ----
do $$
declare
  fk record;
begin
  for fk in
    select c.conname, a.attname
    from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
    where c.conrelid = 'public.prescriptions'::regclass
      and c.contype = 'f'
      and a.attname in ('patient_id', 'doctor_id')
  loop
    execute format('alter table public.prescriptions drop constraint %I', fk.conname);
    if fk.attname = 'patient_id' then
      -- A prescription must keep either its patient or its walk-in name, so deleting the patient is refused.
      execute format('alter table public.prescriptions add constraint %I foreign key (patient_id) references public.patients(id) on delete set null', fk.conname);
    else
      execute format('alter table public.prescriptions add constraint %I foreign key (doctor_id) references public.doctors(id) on delete restrict', fk.conname);
    end if;
  end loop;
end;
$$;

do $$
declare
  pol record;
begin
  for pol in
    select schemaname, tablename, policyname
    from pg_policies
    where schemaname = 'public'
      and tablename in ('patients', 'doctors')
      and cmd = 'DELETE'
  loop
    execute format('drop policy %I on %I.%I', pol.policyname, pol.schemaname, pol.tablename);
  end loop;
end;
$$;

-- ---- 3. clinic settings ----
update public.clinics set slot_interval_mins = least(greatest(slot_interval_mins, 5), 240)
  where slot_interval_mins < 5 or slot_interval_mins > 240;
update public.clinics set slot_capacity = least(greatest(slot_capacity, 1), 100)
  where slot_capacity < 1 or slot_capacity > 100;
update public.clinics set grace_window_mins = least(greatest(grace_window_mins, 0), 240)
  where grace_window_mins < 0 or grace_window_mins > 240;
update public.clinics set follow_up_buffer_days = least(greatest(follow_up_buffer_days, 0), 365)
  where follow_up_buffer_days < 0 or follow_up_buffer_days > 365;

alter table public.clinics drop constraint if exists clinics_slot_interval_range;
alter table public.clinics add constraint clinics_slot_interval_range check (slot_interval_mins between 5 and 240);
alter table public.clinics drop constraint if exists clinics_slot_capacity_range;
alter table public.clinics add constraint clinics_slot_capacity_range check (slot_capacity between 1 and 100);
alter table public.clinics drop constraint if exists clinics_grace_window_range;
alter table public.clinics add constraint clinics_grace_window_range check (grace_window_mins between 0 and 240);
alter table public.clinics drop constraint if exists clinics_follow_up_buffer_range;
alter table public.clinics add constraint clinics_follow_up_buffer_range check (follow_up_buffer_days between 0 and 365);

do $$
begin
  if exists (select 1 from public.clinics where closing_time <= opening_time) then
    raise notice 'Some clinics have a closing time that is not after the opening time, so that rule was not added. Fix those in Clinic Settings, then run this script again.';
  else
    alter table public.clinics drop constraint if exists clinics_hours_order;
    alter table public.clinics add constraint clinics_hours_order check (closing_time > opening_time);
  end if;
end;
$$;
