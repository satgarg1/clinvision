-- ============================================================
-- ClinVision, migration 122: second batch of fixes from the December 2026 full review (money, accounts,
-- old constraints, trials).
--
--  1. Pharmacy sale: the line total is worked out from the exact price per unit (not the rounded one), "NaN" is
--     refused as an amount, removed patients and inactive medicines cannot be billed.
--  2. Stock-in: a blank batch number no longer merges into an old batch (it gets its own number), prices cannot
--     be negative or NaN, an already expired batch or an expiry before the manufacture date is refused.
--  3. Medicines: stock cannot be typed in when a medicine is added, and units per pack / unit name cannot be
--     changed while the medicine has stock.
--  4. Consultation bills: the bill date cannot be in the future or more than a year back (India date), NaN is
--     refused, and a removed bill or patient cannot be used.
--  5. Doctor fees can never be negative.
--  6. New clinics get seeded medicine prices before GST (so GST on top no longer takes the bill above the MRP),
--     and a clinic name must be 2 to 150 characters.
--  7. Changing the login email now updates the email kept on the staff profile (phone login uses it).
--  8. Staff phone numbers must be 10 digits, and a taken number gives a plain message.
--  9. Migration 108 works in the SQL Editor (the roster trigger only restricts logged-in users), and old rows
--     that broke the "not valid" constraints from 106 and 120 are fixed so the constraints are fully in force.
-- 10. A trial needs an end date (no more trials that never end).
--
-- Safe to run more than once. Run this once in the Supabase SQL Editor, after 121.
-- ============================================================

-- ---- 9 (first, other steps change doctor rows): the doctor roster trigger only restricts logged-in users ----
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
     or new.registration_number is distinct from old.registration_number then
    raise exception 'Only a clinic admin can edit the doctor roster.';
  end if;
  return new;
end;
$$;

-- Migration 108, run again now that it can work: doctor names are saved without "Dr.".
update public.doctors
  set name = btrim(regexp_replace(name, '^\s*dr\.?\s+', '', 'i'))
  where name ~* '^\s*dr\.?\s+';

-- ---- 5. doctor fees ----
update public.doctors
  set fee_normal = greatest(fee_normal, 0), fee_emergency = greatest(fee_emergency, 0)
  where fee_normal < 0 or fee_emergency < 0;
alter table public.doctors drop constraint if exists doctors_fees_not_negative;
alter table public.doctors add constraint doctors_fees_not_negative
  check (fee_normal >= 0 and fee_emergency >= 0);

-- ---- 1. pharmacy sale ----
create or replace function public.create_pharmacy_invoice(
  p_patient_id uuid,
  p_patient_name text,
  p_patient_phone text,
  p_payment_mode text,
  p_amount_received numeric,
  p_items jsonb
)
returns public.invoices
language plpgsql
security definer
set search_path = public
as $$
declare
  v_clinic_id uuid;
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
  v_invoice_number integer;
  v_invoice public.invoices;
  v_item jsonb;
  v_medicine_id uuid;
  v_qty_needed integer;
  v_medicine public.medicines;
  v_unit_price numeric(10, 2);
  v_running_stock integer;
  v_batch record;
  v_take integer;
  v_line_total numeric(10, 2);
  v_subtotal numeric(10, 2) := 0;
  v_payment_mode text;
begin
  if coalesce(public.my_role(), '') not in ('admin', 'reception', 'pharmacist') then
    raise exception 'Only clinic admin, reception, or pharmacist can bill a pharmacy sale.';
  end if;
  if not public.has_feature('pharmacy') then
    raise exception 'Pharmacy is not enabled for this clinic.';
  end if;
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception 'Add at least one medicine before completing the sale.';
  end if;
  v_payment_mode := coalesce(p_payment_mode, 'cash');
  if v_payment_mode not in ('cash', 'upi', 'card') then
    raise exception 'Invalid payment mode.';
  end if;
  if p_amount_received is not null and (p_amount_received < 0 or p_amount_received = 'NaN'::numeric) then
    raise exception 'Amount received must be a number, 0 or more.';
  end if;
  v_clinic_id := public.my_clinic_id();

  if p_patient_id is not null and not exists (
    select 1 from public.patients where id = p_patient_id and clinic_id = v_clinic_id and removed_at is null
  ) then
    raise exception 'Patient not found in this clinic.';
  end if;

  update public.clinics
    set next_pharmacy_invoice_number = next_pharmacy_invoice_number + 1
    where id = v_clinic_id
    returning next_pharmacy_invoice_number - 1 into v_invoice_number;

  insert into public.invoices (
    clinic_id, invoice_number, invoice_type, doctor_id, fee_type, amount, invoice_date,
    patient_id, patient_name, patient_phone, payment_mode, amount_received, created_by
  ) values (
    v_clinic_id, v_invoice_number, 'pharmacy', null, null, 0, v_today,
    p_patient_id, coalesce(nullif(p_patient_name, ''), 'Walk-in'), coalesce(p_patient_phone, ''),
    v_payment_mode, p_amount_received, auth.uid()
  )
  returning * into v_invoice;

  for v_item in select elem from jsonb_array_elements(p_items) as elem order by elem->>'medicine_id' loop
    v_medicine_id := (v_item->>'medicine_id')::uuid;
    v_qty_needed := (v_item->>'quantity')::integer;
    if v_qty_needed is null or v_qty_needed <= 0 then
      raise exception 'Invalid quantity for one of the medicines in this sale.';
    end if;

    select * into v_medicine from public.medicines
      where id = v_medicine_id and clinic_id = v_clinic_id and is_active = true
      for update;
    if v_medicine.id is null then
      raise exception 'A medicine in this sale was not found in this clinic, or is no longer active.';
    end if;
    if v_medicine.stock_quantity < v_qty_needed then
      raise exception 'Not enough stock of % — only % % left.', v_medicine.name, v_medicine.stock_quantity, v_medicine.dispense_unit;
    end if;

    -- Shown on the bill; the line total below uses the exact price, so a rounded unit price never changes the bill.
    v_unit_price := round(v_medicine.selling_price / nullif(v_medicine.pack_size, 0), 2);
    v_running_stock := v_medicine.stock_quantity;

    for v_batch in
      select * from public.medicine_batches
        where medicine_id = v_medicine_id and clinic_id = v_clinic_id and quantity_remaining > 0
          and (expiry_date is null or expiry_date >= v_today)
        order by expiry_date asc nulls last, created_at asc
        for update
    loop
      exit when v_qty_needed <= 0;
      v_take := least(v_qty_needed, v_batch.quantity_remaining);

      update public.medicine_batches
        set quantity_remaining = quantity_remaining - v_take
        where id = v_batch.id;

      v_line_total := round(
        v_take * v_medicine.selling_price / nullif(v_medicine.pack_size, 0) * (1 + v_medicine.gst_rate / 100),
        2
      );

      insert into public.invoice_items (
        clinic_id, invoice_id, medicine_id, batch_id, medicine_name_snapshot, hsn_code_snapshot,
        quantity, unit_price, gst_rate, line_total
      ) values (
        v_clinic_id, v_invoice.id, v_medicine_id, v_batch.id, v_medicine.name, v_medicine.hsn_code,
        v_take, v_unit_price, v_medicine.gst_rate, v_line_total
      );

      v_subtotal := v_subtotal + v_line_total;
      v_running_stock := v_running_stock - v_take;

      insert into public.stock_ledger (
        clinic_id, medicine_id, batch_id, movement_type, quantity_delta, closing_stock_after,
        reference_invoice_id, created_by
      ) values (
        v_clinic_id, v_medicine_id, v_batch.id, 'sale', -v_take, v_running_stock, v_invoice.id, auth.uid()
      );

      v_qty_needed := v_qty_needed - v_take;
    end loop;

    if v_qty_needed > 0 then
      raise exception 'Not enough valid (non-expired) stock of % to complete this sale — check for expired batches in Medicines.', v_medicine.name;
    end if;

    perform set_config('qlinic.allow_direct_stock_write', 'true', true);
    update public.medicines set stock_quantity = v_running_stock where id = v_medicine_id;
    perform set_config('qlinic.allow_direct_stock_write', 'false', true);
  end loop;

  update public.invoices
    set amount = v_subtotal, amount_received = coalesce(p_amount_received, v_subtotal)
    where id = v_invoice.id
    returning * into v_invoice;

  return v_invoice;
end;
$$;

-- ---- 2. stock-in ----
create or replace function public.record_stock_purchase(
  p_medicine_id uuid,
  p_batch_number text,
  p_mfg_date date,
  p_expiry_date date,
  p_packs_received integer,
  p_purchase_price_per_pack numeric,
  p_mrp_per_pack numeric
)
returns public.medicine_batches
language plpgsql
security definer
set search_path = public
as $$
declare
  v_clinic_id uuid;
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
  v_pack_size integer;
  v_quantity integer;
  v_batch_number text;
  v_batch public.medicine_batches;
  v_new_total integer;
begin
  if coalesce(public.my_role(), '') not in ('admin', 'reception', 'pharmacist') then
    raise exception 'Only clinic admin, reception, or pharmacist can record stock.';
  end if;
  if not public.has_feature('pharmacy') then
    raise exception 'Pharmacy is not enabled for this clinic.';
  end if;
  if p_packs_received is null or p_packs_received <= 0 then
    raise exception 'Packs received must be greater than zero.';
  end if;
  if p_purchase_price_per_pack is not null and (p_purchase_price_per_pack < 0 or p_purchase_price_per_pack = 'NaN'::numeric) then
    raise exception 'The purchase price must be a number, 0 or more.';
  end if;
  if p_mrp_per_pack is not null and (p_mrp_per_pack < 0 or p_mrp_per_pack = 'NaN'::numeric) then
    raise exception 'The MRP must be a number, 0 or more.';
  end if;
  if p_expiry_date is not null and p_expiry_date < v_today then
    raise exception 'That batch has already expired, so it cannot be added to stock.';
  end if;
  if p_mfg_date is not null and p_expiry_date is not null and p_expiry_date < p_mfg_date then
    raise exception 'The expiry date cannot be before the manufacturing date.';
  end if;
  v_clinic_id := public.my_clinic_id();

  select pack_size into v_pack_size from public.medicines
    where id = p_medicine_id and clinic_id = v_clinic_id;
  if v_pack_size is null then
    raise exception 'Medicine not found in this clinic.';
  end if;

  v_quantity := p_packs_received * v_pack_size;
  -- A blank batch number gets a number of its own, so a new delivery is never added into an older batch
  -- (which would give the new stock the older batch's expiry).
  v_batch_number := coalesce(
    nullif(btrim(p_batch_number), ''),
    'STOCK-IN-' || to_char(now() at time zone 'Asia/Kolkata', 'YYMMDDHH24MISS')
  );

  insert into public.medicine_batches (
    clinic_id, medicine_id, batch_number, mfg_date, expiry_date, purchase_price, mrp,
    quantity_received, quantity_remaining
  ) values (
    v_clinic_id, p_medicine_id, v_batch_number, p_mfg_date, p_expiry_date,
    coalesce(p_purchase_price_per_pack, 0), coalesce(p_mrp_per_pack, 0), v_quantity, v_quantity
  )
  on conflict (medicine_id, batch_number) do update
    set quantity_received = medicine_batches.quantity_received + excluded.quantity_received,
        quantity_remaining = medicine_batches.quantity_remaining + excluded.quantity_remaining,
        purchase_price = case when excluded.purchase_price > 0 then excluded.purchase_price else medicine_batches.purchase_price end,
        mrp = case when excluded.mrp > 0 then excluded.mrp else medicine_batches.mrp end,
        expiry_date = case
          when medicine_batches.expiry_date is null then excluded.expiry_date
          when excluded.expiry_date is null then medicine_batches.expiry_date
          else least(medicine_batches.expiry_date, excluded.expiry_date)
        end,
        mfg_date = coalesce(medicine_batches.mfg_date, excluded.mfg_date)
  returning * into v_batch;

  perform set_config('qlinic.allow_direct_stock_write', 'true', true);
  update public.medicines
    set stock_quantity = stock_quantity + v_quantity
    where id = p_medicine_id
    returning stock_quantity into v_new_total;
  perform set_config('qlinic.allow_direct_stock_write', 'false', true);

  insert into public.stock_ledger (
    clinic_id, medicine_id, batch_id, movement_type, quantity_delta, closing_stock_after, created_by
  ) values (
    v_clinic_id, p_medicine_id, v_batch.id, 'purchase', v_quantity, v_new_total, auth.uid()
  );

  return v_batch;
end;
$$;

-- ---- 3. medicines: stock only through the stock functions, pack size locked while stock exists ----
-- (An invoker function on purpose: current_user then tells a logged-in user from a server function.)
create or replace function public.protect_medicine_stock_column()
returns trigger
language plpgsql
as $$
declare
  v_flag boolean := coalesce(current_setting('qlinic.allow_direct_stock_write', true), 'false') = 'true';
begin
  if tg_op = 'INSERT' then
    if new.stock_quantity <> 0 and not v_flag then
      raise exception 'A new medicine starts with no stock; add stock with Add stock (it keeps the stock record).';
    end if;
    return new;
  end if;
  if new.stock_quantity is distinct from old.stock_quantity and not v_flag then
    raise exception 'stock_quantity can only change via adjust_stock(), record_stock_purchase(), or a pharmacy sale — direct updates would bypass the stock ledger audit trail.';
  end if;
  if current_user in ('authenticated', 'anon') and old.stock_quantity > 0
     and (new.pack_size is distinct from old.pack_size
          or coalesce(new.dispense_unit, '') is distinct from coalesce(old.dispense_unit, '')) then
    raise exception 'Units per pack and the unit name cannot be changed while this medicine has stock.';
  end if;
  return new;
end;
$$;

drop trigger if exists medicines_protect_stock_column on public.medicines;
create trigger medicines_protect_stock_column
  before insert or update on public.medicines
  for each row execute function public.protect_medicine_stock_column();

-- ---- 4. consultation bills ----
create or replace function public.create_invoice(
  p_doctor_id uuid,
  p_fee_type text,
  p_patient_name text,
  p_patient_phone text,
  p_patient_address text,
  p_patient_age int,
  p_patient_gender text,
  p_payment_mode text,
  p_amount_received numeric,
  p_invoice_date date default current_date,
  p_patient_id uuid default null
)
returns public.invoices
language plpgsql
security definer
set search_path = public
as $$
declare
  v_clinic_id uuid;
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
  v_date date;
  v_amount numeric(10, 2);
  v_invoice_number integer;
  v_row public.invoices;
begin
  if coalesce(public.my_role(), '') not in ('admin', 'reception') then
    raise exception 'Only clinic admin or reception can create a bill.';
  end if;
  if p_fee_type not in ('consultation', 'emergency') then
    raise exception 'Invalid fee type.';
  end if;
  if p_payment_mode not in ('cash', 'upi', 'card') then
    raise exception 'Invalid payment mode.';
  end if;
  if p_amount_received is not null and (p_amount_received < 0 or p_amount_received = 'NaN'::numeric) then
    raise exception 'Amount received must be a number, 0 or more.';
  end if;

  v_date := coalesce(p_invoice_date, v_today);
  if v_date > v_today then
    raise exception 'A bill cannot be dated in the future.';
  end if;
  if v_date < v_today - 365 then
    raise exception 'A bill cannot be dated more than a year back.';
  end if;

  v_clinic_id := public.my_clinic_id();

  if p_patient_id is not null then
    if not exists (
      select 1 from public.patients where id = p_patient_id and clinic_id = v_clinic_id and removed_at is null
    ) then
      raise exception 'Patient not found in this clinic.';
    end if;
    if exists (select 1 from public.invoices where patient_id = p_patient_id and invoice_type = 'consultation') then
      raise exception 'An invoice for this visit has already been created.';
    end if;
  end if;

  select case when p_fee_type = 'consultation' then fee_normal else fee_emergency end
    into v_amount
    from public.doctors
    where id = p_doctor_id and clinic_id = v_clinic_id;

  if v_amount is null then
    raise exception 'Doctor not found in this clinic.';
  end if;
  if p_amount_received is not null and p_amount_received > v_amount then
    raise exception 'Amount received cannot be more than the bill amount.';
  end if;

  update public.clinics
    set next_invoice_number = next_invoice_number + 1
    where id = v_clinic_id
    returning next_invoice_number - 1 into v_invoice_number;

  insert into public.invoices (
    clinic_id, invoice_number, doctor_id, fee_type, amount,
    patient_name, patient_phone, patient_address, patient_age, patient_gender,
    payment_mode, amount_received, invoice_date, created_by, patient_id
  ) values (
    v_clinic_id, v_invoice_number, p_doctor_id, p_fee_type, v_amount,
    p_patient_name, p_patient_phone, p_patient_address, p_patient_age, p_patient_gender,
    p_payment_mode, coalesce(p_amount_received, v_amount), v_date, auth.uid(), p_patient_id
  )
  returning * into v_row;

  return v_row;
end;
$$;

create or replace function public.update_invoice_payment(
  p_invoice_id uuid,
  p_fee_type text,
  p_payment_mode text,
  p_amount_received numeric
)
returns public.invoices
language plpgsql
security definer
set search_path = public
as $$
declare
  v_clinic_id uuid;
  v_doctor_id uuid;
  v_old_fee_type text;
  v_old_amount numeric(10, 2);
  v_amount numeric(10, 2);
  v_row public.invoices;
begin
  if coalesce(public.my_role(), '') not in ('admin', 'reception') then
    raise exception 'Only clinic admin or reception can edit a bill.';
  end if;
  if p_fee_type not in ('consultation', 'emergency', 'waived') then
    raise exception 'Invalid fee type.';
  end if;
  if p_payment_mode not in ('cash', 'upi', 'card') then
    raise exception 'Invalid payment mode.';
  end if;
  if p_amount_received is not null and (p_amount_received < 0 or p_amount_received = 'NaN'::numeric) then
    raise exception 'Amount received must be a number, 0 or more.';
  end if;

  v_clinic_id := public.my_clinic_id();

  select doctor_id, fee_type, amount into v_doctor_id, v_old_fee_type, v_old_amount
    from public.invoices
    where id = p_invoice_id and clinic_id = v_clinic_id and removed_at is null;

  if v_doctor_id is null then
    raise exception 'Invoice not found in this clinic.';
  end if;

  if p_fee_type = 'waived' then
    v_amount := 0;
  elsif p_fee_type = v_old_fee_type then
    -- Same fee type as billed: keep the amount that was charged. Only
    -- switching the fee type reprices, at the doctor's current fee.
    v_amount := v_old_amount;
  else
    select case when p_fee_type = 'consultation' then fee_normal else fee_emergency end
      into v_amount
      from public.doctors
      where id = v_doctor_id;
  end if;

  if p_amount_received is not null and p_amount_received > v_amount then
    raise exception 'Amount received cannot be more than the bill amount.';
  end if;

  update public.invoices
    set fee_type = p_fee_type,
        amount = v_amount,
        payment_mode = p_payment_mode,
        amount_received = coalesce(p_amount_received, v_amount)
    where id = p_invoice_id and clinic_id = v_clinic_id
    returning * into v_row;

  return v_row;
end;
$$;

-- ---- 6. new clinics: seeded prices before GST, and a sensible clinic name ----
create or replace function public.register_clinic(clinic_name text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  new_clinic_id uuid;
  v_name text := btrim(coalesce(clinic_name, ''));
begin
  if auth.uid() is null then
    raise exception 'Must be authenticated to register a clinic';
  end if;
  if char_length(v_name) < 2 or char_length(v_name) > 150 then
    raise exception 'Enter a clinic name of 2 to 150 characters.';
  end if;

  if exists (select 1 from public.profiles where id = auth.uid()) then
    raise exception 'This account is already linked to a clinic';
  end if;

  insert into public.clinics (name, admin_email, trial_ends_at)
  values (v_name, (select email from auth.users where id = auth.uid()), now() + interval '30 days')
  returning id into new_clinic_id;

  insert into public.profiles (id, clinic_id, email, role)
  values (auth.uid(), new_clinic_id, (select email from auth.users where id = auth.uid()), 'admin');

  -- GST is added on top of the selling price, so the seeded price is the MRP with the GST taken out.
  insert into public.medicines (
    clinic_id, name, generic_name, form, strength, pack_label, pack_size, dispense_unit,
    schedule, reference_number, mrp, selling_price, gst_rate, hsn_code, stock_quantity
  )
  select new_clinic_id, name, generic_name, form, strength, pack_label, pack_size, dispense_unit,
    schedule, reference_number, mrp, round(mrp / (1 + gst_rate / 100.0), 2), gst_rate, hsn_code, 0
  from public.medicine_seed_templates
  order by sort_order;

  return new_clinic_id;
end;
$$;

-- ---- 7. the login email and the staff profile email stay the same ----
create or replace function public.sync_profile_email()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.email is distinct from old.email then
    update public.profiles set email = new.email where id = new.id;
    begin
      update public.clinics set admin_email = new.email
        where admin_email = old.email
          and id in (select clinic_id from public.profiles where id = new.id);
    exception when unique_violation then
      null; -- that address already belongs to another clinic; the login email change must not fail because of it
    end;
  end if;
  return new;
end;
$$;

do $$
begin
  drop trigger if exists sync_profile_email on auth.users;
  create trigger sync_profile_email
    after update of email on auth.users
    for each row execute function public.sync_profile_email();
exception when others then
  raise notice 'Could not create the email sync trigger on auth.users (%). Tell Claude, the rest of this script is fine.', sqlerrm;
end;
$$;

-- Staff who already changed their email before this: bring the profile in line.
update public.profiles p
  set email = u.email
  from auth.users u
  where u.id = p.id and p.email is distinct from u.email;

-- ---- 8. staff phone numbers ----
create or replace function public.update_my_phone(new_phone text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_phone text := nullif(regexp_replace(coalesce(new_phone, ''), '[^0-9]', '', 'g'), '');
begin
  if v_phone is not null and v_phone !~ '^[0-9]{10}$' then
    raise exception 'Enter a 10-digit mobile number.';
  end if;
  update public.profiles
  set phone = v_phone
  where id = auth.uid();
exception
  when unique_violation then
    raise exception 'That phone number cannot be used for this account. Please use a different one.';
end;
$$;

create or replace function public.update_staff_phone(staff_id uuid, new_phone text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_phone text := nullif(regexp_replace(coalesce(new_phone, ''), '[^0-9]', '', 'g'), '');
begin
  if coalesce(public.my_role(), '') <> 'admin' then
    raise exception 'Only a clinic admin can update a staff phone number.';
  end if;
  if v_phone is not null and v_phone !~ '^[0-9]{10}$' then
    raise exception 'Enter a 10-digit mobile number.';
  end if;

  update public.profiles
  set phone = v_phone
  where id = staff_id and clinic_id = public.my_clinic_id();
exception
  when unique_violation then
    raise exception 'That phone number cannot be used for this account. Please use a different one.';
end;
$$;

-- ---- 9. old rows that broke the "not valid" constraints ----
update public.clinics
  set review_link_url = null
  where review_link_url is not null and review_link_url !~* '^https?://[^[:space:]"''<>]+$';
alter table public.clinics drop constraint if exists clinics_review_link_url_scheme;
alter table public.clinics add constraint clinics_review_link_url_scheme
  check (review_link_url is null or review_link_url ~* '^https?://[^[:space:]"''<>]+$');

update public.contact_enquiries set
  name = left(name, 100),
  phone = left(phone, 20),
  clinic_name = left(clinic_name, 150),
  city = left(city, 100),
  message = left(message, 2000),
  source = left(source, 50)
  where char_length(name) > 100 or char_length(phone) > 20
     or char_length(coalesce(clinic_name, '')) > 150 or char_length(coalesce(city, '')) > 100
     or char_length(coalesce(message, '')) > 2000 or char_length(source) > 50;
alter table public.contact_enquiries validate constraint contact_enquiries_size_check;

update public.client_errors set
  page = left(page, 200),
  message = left(message, 2000),
  stack = left(stack, 4000),
  user_agent = left(user_agent, 500)
  where char_length(page) > 200 or char_length(message) > 2000
     or char_length(coalesce(stack, '')) > 4000 or char_length(coalesce(user_agent, '')) > 500;
alter table public.client_errors validate constraint client_errors_size_check;

-- ---- 10. a trial needs an end date ----
create or replace function public.admin_update_clinic_subscription(
  target_clinic_id uuid,
  new_status text,
  new_paid_from date default null,
  new_paid_to date default null,
  new_trial_ends_at timestamptz default null,
  new_fee_inr int default null,
  new_note text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_platform_admin() then
    raise exception 'Not authorized.';
  end if;
  if new_status not in ('trialing', 'active', 'suspended') then
    raise exception 'Invalid subscription status.';
  end if;
  if new_status = 'trialing' and new_trial_ends_at is null then
    raise exception 'A trial needs an end date.';
  end if;
  if new_status = 'active' and (new_paid_from is null or new_paid_to is null) then
    raise exception 'An active subscription needs both a paid-from and a paid-to date.';
  end if;
  if new_paid_from is not null and new_paid_to is not null and new_paid_to < new_paid_from then
    raise exception 'Paid-to date cannot be before paid-from date.';
  end if;

  update public.clinics
  set subscription_status = new_status,
      subscription_paid_from = case when new_status = 'active' then new_paid_from else subscription_paid_from end,
      subscription_paid_to = case when new_status = 'active' then new_paid_to else subscription_paid_to end,
      trial_ends_at = case when new_status = 'trialing' then new_trial_ends_at else trial_ends_at end
  where id = target_clinic_id;

  if not found then
    raise exception 'Clinic not found.';
  end if;

  -- the fee and the private note live in clinic_private, which clinic staff cannot read
  insert into public.clinic_private (clinic_id, subscription_fee_inr, admin_note)
    values (target_clinic_id, new_fee_inr, new_note)
  on conflict (clinic_id) do update
    set subscription_fee_inr = excluded.subscription_fee_inr, admin_note = excluded.admin_note;
end;
$$;

-- Clinics that are "trialing" with no end date still run without limit (some may be pilots on purpose).
-- This lists them so you can give each an end date in the admin panel if you want to.
do $$
declare
  v_count integer;
begin
  select count(*) into v_count from public.clinics where subscription_status = 'trialing' and trial_ends_at is null;
  if v_count > 0 then
    raise notice '% clinic(s) are trialing with no end date. Set an end date in the admin panel if that is not on purpose.', v_count;
  end if;
end;
$$;
