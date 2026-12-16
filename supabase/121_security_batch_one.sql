-- ============================================================
-- ClinVision, migration 121: first batch of fixes from the December 2026 full review.
--
--  1. The public contact form and the error log can no longer be flooded or locked by back-dated or future-dated
--     rows: the database now sets created_at (and status) itself for anyone who is not a platform admin.
--  2. Patient rows: a doctor can only change their own patients, only admin and reception can add patients, a new
--     patient can only start as booked or waiting, and status changes follow the real queue flow
--     (booked > waiting > in consultation > done, plus the no-show moves). The call-next race can no longer leave
--     two patients in consultation with one doctor.
--  3. Doctor holidays and staff leave can only be set for a doctor or staff member of your own clinic.
--  4. The pharmacist no longer sees booking notifications, care contexts or the waiting-room board code, and the
--     pharmacy patient search needs three characters and treats % and _ as plain characters.
--     The waiting-room board only sends names for patients who are waiting or with the doctor, a suspended clinic's
--     board stops working, and one clinic can only hold a limited number of live board sessions.
--  5. A patient whose visit was removed gets "not found" on their queue link, not "you're next".
--
-- Safe to run more than once. Run this once in the Supabase SQL Editor, after 120.
-- If the unique index in part 2 is skipped (the message says so), there are two patients "in consultation" for one
-- doctor on one day: finish one of them, then run this script again.
-- ============================================================

-- ---- 1. contact form and error log ----
create or replace function public.force_public_insert_defaults()
returns trigger
language plpgsql
as $$
begin
  if current_user in ('authenticated', 'anon') then
    new.created_at := now();
    if tg_table_name = 'contact_enquiries' then
      new.status := 'new';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists contact_enquiries_force_defaults on public.contact_enquiries;
create trigger contact_enquiries_force_defaults
  before insert on public.contact_enquiries
  for each row execute function public.force_public_insert_defaults();

drop trigger if exists client_errors_force_defaults on public.client_errors;
create trigger client_errors_force_defaults
  before insert on public.client_errors
  for each row execute function public.force_public_insert_defaults();

-- Rows that were already planted with a date in the future would keep counting against the limits.
update public.contact_enquiries set created_at = now() where created_at > now();
update public.client_errors set created_at = now() where created_at > now();

-- ---- 2. patients ----
drop policy if exists "clinic staff patients insert" on public.patients;
create policy "clinic staff patients insert" on public.patients
  for insert with check (
    clinic_id = public.my_clinic_id()
    and public.my_role() in ('admin', 'reception')
  );

drop policy if exists "clinic staff patients update" on public.patients;
create policy "clinic staff patients update" on public.patients
  for update
  using (
    clinic_id = public.my_clinic_id()
    and (
      public.my_role() in ('admin', 'reception')
      or (public.my_role() = 'doctor' and doctor_id = public.my_doctor_id())
    )
  )
  with check (
    clinic_id = public.my_clinic_id()
    and (
      public.my_role() in ('admin', 'reception')
      or (public.my_role() = 'doctor' and doctor_id = public.my_doctor_id())
    )
  );

create or replace function public.guard_patient_workflow_columns()
returns trigger
language plpgsql
as $$
begin
  if current_user not in ('authenticated', 'anon') or public.is_platform_admin() then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if new.removed_at is not null or new.removed_by is not null
       or new.skipped_at is not null
       or coalesce(new.skip_count, 0) <> 0
       or coalesce(new.away_seconds, 0) <> 0
       or new.status not in ('booked', 'waiting') then
      raise exception 'A new patient can only be added as booked or waiting.';
    end if;
    return new;
  end if;

  if new.removed_at is distinct from old.removed_at
     or new.removed_by is distinct from old.removed_by
     or new.skipped_at is distinct from old.skipped_at
     or new.skip_count is distinct from old.skip_count
     or new.away_seconds is distinct from old.away_seconds
     or new.queue_code is distinct from old.queue_code then
    raise exception 'That change can only be made through the clinic workflow, not directly.';
  end if;

  if new.status is distinct from old.status then
    if new.status = 'skipped' or (old.status = 'skipped' and new.status <> 'no_show') then
      raise exception 'A patient is marked not here by the doctor and put back in line by reception.';
    end if;
    if not (
      (old.status = 'booked' and new.status in ('waiting', 'no_show'))
      or (old.status = 'no_show' and new.status = 'waiting')
      or (old.status = 'waiting' and new.status in ('in_consult', 'no_show'))
      or (old.status = 'in_consult' and new.status = 'done')
      or (old.status = 'skipped' and new.status = 'no_show')
    ) then
      raise exception 'That change of status is not allowed.';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists patients_guard_workflow_columns on public.patients;
create trigger patients_guard_workflow_columns
  before insert or update on public.patients
  for each row
  execute function public.guard_patient_workflow_columns();

-- One patient in consultation per doctor per day, enforced by the database.
do $$
begin
  if exists (
    select 1 from public.patients
    where status = 'in_consult' and removed_at is null
    group by doctor_id, token_date
    having count(*) > 1
  ) then
    raise notice 'Skipped the one-in-consultation index: some doctor has two patients in consultation on one day. Finish one, then run this script again.';
  else
    create unique index if not exists patients_one_in_consult_per_doctor_day
      on public.patients (doctor_id, token_date)
      where status = 'in_consult' and removed_at is null;
  end if;
end;
$$;

-- ---- 3. holidays ----
-- Rows that point at another clinic's doctor or staff member (planted through the API) are removed first.
delete from public.doctor_holidays h
  using public.doctors d
  where d.id = h.doctor_id and d.clinic_id <> h.clinic_id;
delete from public.staff_holidays h
  using public.profiles p
  where p.id = h.profile_id and p.clinic_id is distinct from h.clinic_id;

drop policy if exists "doctor holidays insert" on public.doctor_holidays;
create policy "doctor holidays insert" on public.doctor_holidays
  for insert with check (
    clinic_id = public.my_clinic_id()
    and (doctor_id = public.my_doctor_id() or public.my_role() = 'admin')
    and exists (select 1 from public.doctors d where d.id = doctor_id and d.clinic_id = public.my_clinic_id())
  );

drop policy if exists "doctor holidays update" on public.doctor_holidays;
create policy "doctor holidays update" on public.doctor_holidays
  for update
  using (
    clinic_id = public.my_clinic_id()
    and (doctor_id = public.my_doctor_id() or public.my_role() = 'admin')
  )
  with check (
    clinic_id = public.my_clinic_id()
    and (doctor_id = public.my_doctor_id() or public.my_role() = 'admin')
    and exists (select 1 from public.doctors d where d.id = doctor_id and d.clinic_id = public.my_clinic_id())
  );

drop policy if exists "staff holidays insert" on public.staff_holidays;
create policy "staff holidays insert" on public.staff_holidays
  for insert with check (
    clinic_id = public.my_clinic_id()
    and (profile_id = auth.uid() or public.my_role() = 'admin')
    and exists (select 1 from public.profiles p where p.id = profile_id and p.clinic_id = public.my_clinic_id())
  );

drop policy if exists "staff holidays update" on public.staff_holidays;
create policy "staff holidays update" on public.staff_holidays
  for update
  using (
    clinic_id = public.my_clinic_id()
    and (profile_id = auth.uid() or public.my_role() = 'admin')
  )
  with check (
    clinic_id = public.my_clinic_id()
    and (profile_id = auth.uid() or public.my_role() = 'admin')
    and exists (select 1 from public.profiles p where p.id = profile_id and p.clinic_id = public.my_clinic_id())
  );

-- ---- 4. pharmacist access and the waiting-room board ----
drop policy if exists "clinic notifications select" on public.notifications;
create policy "clinic notifications select" on public.notifications
  for select using (clinic_id = public.my_clinic_id() and public.my_role() in ('admin', 'reception'));

drop policy if exists "clinic notifications insert" on public.notifications;
create policy "clinic notifications insert" on public.notifications
  for insert with check (clinic_id = public.my_clinic_id() and public.my_role() in ('admin', 'reception'));

drop policy if exists "clinic care_contexts select" on public.care_contexts;
create policy "clinic care_contexts select" on public.care_contexts
  for select using (clinic_id = public.my_clinic_id() and public.my_role() in ('admin', 'doctor'));

-- Pharmacy patient search: at least three characters, and % and _ are ordinary characters.
create or replace function public.search_patients_for_pharmacy(p_query text)
returns table (id uuid, name text, phone text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_clinic_id uuid;
  v_query text := trim(coalesce(p_query, ''));
  v_like text;
begin
  if coalesce(public.my_role(), '') not in ('admin', 'reception', 'pharmacist') then
    raise exception 'Only clinic admin, reception, or pharmacist can search patients.';
  end if;
  if char_length(v_query) < 3 then
    return;
  end if;
  v_clinic_id := public.my_clinic_id();
  v_like := '%' || replace(replace(replace(v_query, '\', '\\'), '%', '\%'), '_', '\_') || '%';

  return query
    select distinct on (coalesce(nullif(p.phone, ''), p.id::text)) p.id, p.name, p.phone
    from public.patients p
    where p.clinic_id = v_clinic_id
      and p.removed_at is null
      and (p.name ilike v_like or p.phone ilike v_like)
    order by coalesce(nullif(p.phone, ''), p.id::text), p.created_at desc
    limit 20;
end;
$$;

-- Is this clinic allowed to use ClinVision right now? Same rule as my_clinic_id() (active, or trialing and in date).
create or replace function public.clinic_subscription_active(p_clinic_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from public.clinics c
    where c.id = p_clinic_id
      and (
        c.subscription_status = 'active'
        or (c.subscription_status = 'trialing' and (c.trial_ends_at is null or c.trial_ends_at > now()))
      )
  );
$$;
revoke execute on function public.clinic_subscription_active(uuid) from public, anon, authenticated;

create or replace function public.get_daily_board_code()
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_clinic_id uuid;
  v_day date;
  v_code text;
begin
  if coalesce(public.my_role(), '') not in ('admin', 'reception', 'doctor') then
    raise exception 'Must be active clinic admin, reception or doctor.';
  end if;
  v_clinic_id := public.my_clinic_id();
  v_day := public.board_day();
  v_code := encode(
    hmac(
      (v_clinic_id::text || '|' || v_day::text)::bytea,
      'qlinic-display-board-pepper-8f3a1c9e2b7d4f60'::bytea,
      'sha256'
    ),
    'hex'
  );
  return jsonb_build_object('clinicId', v_clinic_id, 'code', v_code);
end;
$$;

create or replace function public.redeem_daily_board_code(p_clinic_id uuid, p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public, extensions
as $$
declare
  v_expected text;
  v_session_id uuid;
  v_expires timestamptz;
begin
  v_expected := encode(
    hmac(
      (p_clinic_id::text || '|' || public.board_day()::text)::bytea,
      'qlinic-display-board-pepper-8f3a1c9e2b7d4f60'::bytea,
      'sha256'
    ),
    'hex'
  );
  if p_code is null or p_code <> v_expected then
    return jsonb_build_object('error', 'invalid_code');
  end if;
  -- A suspended or expired clinic's board stops working.
  if not public.clinic_subscription_active(p_clinic_id) then
    return jsonb_build_object('error', 'invalid_code');
  end if;
  -- One clinic cannot hold an unlimited number of live board sessions.
  if (select count(*) from public.display_board_sessions
        where clinic_id = p_clinic_id and expires_at > now()) >= 600 then
    return jsonb_build_object('error', 'too_many_sessions');
  end if;

  v_expires := now() + interval '4 hours';
  insert into public.display_board_sessions (clinic_id, expires_at)
    values (p_clinic_id, v_expires)
    returning id into v_session_id;

  delete from public.display_board_sessions
    where clinic_id = p_clinic_id and expires_at < now() - interval '1 day';

  return jsonb_build_object('sessionId', v_session_id, 'expiresAt', v_expires);
end;
$$;

create or replace function public.get_display_board_by_session(p_session_id uuid, p_date date)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_clinic_id uuid;
  v_today date := public.board_day();
  v_date date;
begin
  select clinic_id into v_clinic_id
    from public.display_board_sessions
    where id = p_session_id and expires_at > now();

  if v_clinic_id is null or not public.clinic_subscription_active(v_clinic_id) then
    return jsonb_build_object('error', 'expired');
  end if;

  -- The board only ever shows today; a client-supplied date is honoured
  -- only within a day either side (clock/timezone slack), never for
  -- arbitrary past or future days.
  v_date := least(greatest(coalesce(p_date, v_today), v_today - 1), v_today + 1);

  return jsonb_build_object(
    'clinic', (
      select jsonb_build_object(
        'id', c.id, 'name', c.name, 'display_language', c.display_language,
        'closed_at', c.closed_at, 'logo_url', c.logo_url
      )
      from public.clinics c where c.id = v_clinic_id
    ),
    'doctors', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', d.id, 'name', d.name, 'specialty', d.specialty, 'status', d.status,
        'delay_mins', d.delay_mins, 'status_note', d.status_note,
        'status_updated_at', d.status_updated_at, 'is_active', d.is_active,
        'day_closed_at', d.day_closed_at
      ) order by d.created_at), '[]'::jsonb)
      from public.doctors d
      where d.clinic_id = v_clinic_id and d.is_active = true
    ),
    'patients', (
      select coalesce(jsonb_agg(jsonb_build_object(
        -- A one-way, per-session key: unique enough for the board to
        -- tell rows apart, but not the patient's real id, which is the
        -- bearer secret behind get_queue_status / submit_visit_feedback.
        'id', md5(p.id::text || p_session_id::text),
        'doctor_id', p.doctor_id,
        -- The board only draws patients who are waiting or with the doctor, so only those get a name.
        'name', case when p.status in ('waiting', 'in_consult') then p.name else '' end,
        'status', p.status,
        'type', p.type, 'token_number', p.token_number, 'token_date', p.token_date,
        'is_priority', p.is_priority, 'booked_date', p.booked_date, 'booked_time', p.booked_time,
        'arrived_at', p.arrived_at, 'called_at', p.called_at, 'created_at', p.created_at
      )), '[]'::jsonb)
      from public.patients p
      where p.clinic_id = v_clinic_id and p.token_date = v_date and p.removed_at is null
    )
  );
end;
$$;

-- ---- 5. queue link of a removed visit ----
-- The long get_queue_status from migration 118 is kept as it is, under a private name; the public name now first
-- checks that the visit has not been removed.
do $$
begin
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = '_get_queue_status_core'
  ) then
    alter function public.get_queue_status(uuid) rename to _get_queue_status_core;
  end if;
end;
$$;

revoke all on function public._get_queue_status_core(uuid) from public, anon, authenticated;

create or replace function public.get_queue_status(p_patient_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if exists (select 1 from public.patients where id = p_patient_id and removed_at is not null) then
    return jsonb_build_object('error', 'not_found');
  end if;
  return public._get_queue_status_core(p_patient_id);
end;
$$;

revoke execute on function public.get_queue_status(uuid) from public;
grant execute on function public.get_queue_status(uuid) to anon, authenticated;
