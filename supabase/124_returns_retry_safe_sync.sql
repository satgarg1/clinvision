-- ============================================================
-- ClinVision, migration 124: pharmacy returns, sales that are safe to retry, and invoice details that follow the
-- patient.
--
--  1. Pharmacy returns. A returned medicine goes back into stock (the same batch, with a "return" line in the stock
--     record) and the refund for it is recorded against the sale. The sale itself is never edited or deleted.
--  2. Retry-safe sales. A pharmacy sale or a consultation bill can carry a request id. If the same request arrives a
--     second time (the answer was lost on a weak connection and the cashier pressed the button again), the bill that
--     was already made is returned instead of making a second one and taking the stock twice.
--  3. When reception changes a patient's name, phone or doctor, the patient's consultation bill is updated too, so the
--     bill, the receipt and the doctor's revenue do not keep the old details.
--
-- Safe to run more than once. Run this once in the Supabase SQL Editor, after 123.
-- ============================================================

-- ---- 1. returns ----
alter table public.stock_ledger drop constraint if exists stock_ledger_movement_type_check;
alter table public.stock_ledger add constraint stock_ledger_movement_type_check
  check (movement_type in ('opening', 'purchase', 'sale', 'adjustment', 'return'));

create table if not exists public.pharmacy_returns (
  id uuid primary key default gen_random_uuid(),
  clinic_id uuid not null references public.clinics(id) on delete cascade,
  invoice_id uuid not null references public.invoices(id) on delete cascade,
  invoice_item_id uuid not null references public.invoice_items(id) on delete cascade,
  medicine_id uuid null references public.medicines(id) on delete set null,
  batch_id uuid null references public.medicine_batches(id) on delete set null,
  quantity integer not null check (quantity > 0),
  refund_amount numeric(10, 2) not null check (refund_amount >= 0),
  created_by uuid null,
  created_at timestamptz not null default now()
);
create index if not exists pharmacy_returns_invoice_idx on public.pharmacy_returns (invoice_id);
create index if not exists pharmacy_returns_item_idx on public.pharmacy_returns (invoice_item_id);

alter table public.pharmacy_returns enable row level security;
drop policy if exists "pharmacy staff select pharmacy_returns" on public.pharmacy_returns;
create policy "pharmacy staff select pharmacy_returns" on public.pharmacy_returns
  for select using (clinic_id = public.my_clinic_id() and public.my_role() in ('admin', 'reception', 'pharmacist'));
-- No client write policy: rows are written only by return_pharmacy_items().

-- Find a pharmacy sale by its number (PH-0012 is 12) and say how much of each line can still be returned.
create or replace function public.get_pharmacy_sale_for_return(p_invoice_number integer)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_clinic_id uuid;
  v_invoice public.invoices;
begin
  if coalesce(public.my_role(), '') not in ('admin', 'reception', 'pharmacist') then
    raise exception 'Only clinic admin, reception, or pharmacist can look up a pharmacy sale.';
  end if;
  if not public.has_feature('pharmacy') then
    raise exception 'Pharmacy is not enabled for this clinic.';
  end if;
  v_clinic_id := public.my_clinic_id();

  select * into v_invoice from public.invoices
    where clinic_id = v_clinic_id and invoice_type = 'pharmacy'
      and invoice_number = p_invoice_number and removed_at is null;
  if not found then
    return jsonb_build_object('error', 'not_found');
  end if;

  return jsonb_build_object(
    'invoice', jsonb_build_object(
      'id', v_invoice.id, 'number', v_invoice.invoice_number, 'date', v_invoice.invoice_date,
      'patientName', v_invoice.patient_name, 'amount', v_invoice.amount
    ),
    'items', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'id', i.id, 'name', i.medicine_name_snapshot, 'quantity', i.quantity,
        'lineTotal', i.line_total,
        'returned', coalesce(r.returned, 0),
        'returnable', i.quantity - coalesce(r.returned, 0)
      ) order by i.created_at, i.id), '[]'::jsonb)
      from public.invoice_items i
      left join (
        select invoice_item_id, sum(quantity)::integer as returned
        from public.pharmacy_returns group by invoice_item_id
      ) r on r.invoice_item_id = i.id
      where i.invoice_id = v_invoice.id and i.clinic_id = v_clinic_id
    )
  );
end;
$$;

create or replace function public.return_pharmacy_items(p_invoice_id uuid, p_items jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_clinic_id uuid;
  v_invoice public.invoices;
  v_entry jsonb;
  v_item public.invoice_items;
  v_qty integer;
  v_already integer;
  v_refund numeric(10, 2);
  v_total_refund numeric(10, 2) := 0;
  v_medicine public.medicines;
  v_new_stock integer;
begin
  if coalesce(public.my_role(), '') not in ('admin', 'reception', 'pharmacist') then
    raise exception 'Only clinic admin, reception, or pharmacist can record a return.';
  end if;
  if not public.has_feature('pharmacy') then
    raise exception 'Pharmacy is not enabled for this clinic.';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'Choose at least one medicine to return.';
  end if;
  v_clinic_id := public.my_clinic_id();

  select * into v_invoice from public.invoices
    where id = p_invoice_id and clinic_id = v_clinic_id and invoice_type = 'pharmacy' and removed_at is null
    for update;
  if not found then
    raise exception 'That pharmacy sale was not found.';
  end if;

  for v_entry in select elem from jsonb_array_elements(p_items) as elem order by elem->>'invoice_item_id' loop
    v_qty := (v_entry->>'quantity')::integer;
    if v_qty is null or v_qty <= 0 then
      raise exception 'Enter how many to return (1 or more).';
    end if;

    select * into v_item from public.invoice_items
      where id = (v_entry->>'invoice_item_id')::uuid and invoice_id = p_invoice_id and clinic_id = v_clinic_id
      for update;
    if not found then
      raise exception 'A medicine in this return is not part of that sale.';
    end if;

    select coalesce(sum(quantity), 0) into v_already from public.pharmacy_returns where invoice_item_id = v_item.id;
    if v_qty > v_item.quantity - v_already then
      raise exception 'You can return at most % of %.', v_item.quantity - v_already, v_item.medicine_name_snapshot;
    end if;

    v_refund := round(v_item.line_total * v_qty / v_item.quantity, 2);

    -- Put the stock back: the medicine first, then its batch (the same order a sale takes them).
    if v_item.medicine_id is not null then
      select * into v_medicine from public.medicines
        where id = v_item.medicine_id and clinic_id = v_clinic_id
        for update;
      if found then
        if v_item.batch_id is not null then
          update public.medicine_batches
            set quantity_remaining = quantity_remaining + v_qty
            where id = v_item.batch_id and clinic_id = v_clinic_id;
        end if;
        perform set_config('qlinic.allow_direct_stock_write', 'true', true);
        update public.medicines set stock_quantity = stock_quantity + v_qty
          where id = v_medicine.id
          returning stock_quantity into v_new_stock;
        perform set_config('qlinic.allow_direct_stock_write', 'false', true);

        insert into public.stock_ledger (
          clinic_id, medicine_id, batch_id, movement_type, quantity_delta, closing_stock_after,
          reference_invoice_id, created_by
        ) values (
          v_clinic_id, v_item.medicine_id, v_item.batch_id, 'return', v_qty, v_new_stock, p_invoice_id, auth.uid()
        );
      end if;
    end if;

    insert into public.pharmacy_returns (
      clinic_id, invoice_id, invoice_item_id, medicine_id, batch_id, quantity, refund_amount, created_by
    ) values (
      v_clinic_id, p_invoice_id, v_item.id, v_item.medicine_id, v_item.batch_id, v_qty, v_refund, auth.uid()
    );
    v_total_refund := v_total_refund + v_refund;
  end loop;

  return jsonb_build_object('refundAmount', v_total_refund);
end;
$$;

revoke execute on function public.get_pharmacy_sale_for_return(integer) from public, anon;
grant execute on function public.get_pharmacy_sale_for_return(integer) to authenticated;
revoke execute on function public.return_pharmacy_items(uuid, jsonb) from public, anon;
grant execute on function public.return_pharmacy_items(uuid, jsonb) to authenticated;

-- ---- 2. retry-safe sales ----
alter table public.invoices add column if not exists client_request_id uuid null;
create unique index if not exists invoices_client_request_unique
  on public.invoices (clinic_id, client_request_id)
  where client_request_id is not null;

drop function if exists public.create_pharmacy_invoice(uuid, text, text, text, numeric, jsonb);
create or replace function public.create_pharmacy_invoice(
  p_patient_id uuid,
  p_patient_name text,
  p_patient_phone text,
  p_payment_mode text,
  p_amount_received numeric,
  p_items jsonb,
  p_request_id uuid default null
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

  -- The same request again (a retry after a lost answer): hand back the sale that was already made.
  if p_request_id is not null then
    select * into v_invoice from public.invoices
      where clinic_id = v_clinic_id and client_request_id = p_request_id;
    if found then
      return v_invoice;
    end if;
  end if;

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
    patient_id, patient_name, patient_phone, payment_mode, amount_received, created_by, client_request_id
  ) values (
    v_clinic_id, v_invoice_number, 'pharmacy', null, null, 0, v_today,
    p_patient_id, coalesce(nullif(p_patient_name, ''), 'Walk-in'), coalesce(p_patient_phone, ''),
    v_payment_mode, p_amount_received, auth.uid(), p_request_id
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

revoke execute on function public.create_pharmacy_invoice(uuid, text, text, text, numeric, jsonb, uuid) from public, anon;
grant execute on function public.create_pharmacy_invoice(uuid, text, text, text, numeric, jsonb, uuid) to authenticated;

drop function if exists public.create_invoice(uuid, text, text, text, text, int, text, text, numeric, date, uuid);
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
  p_patient_id uuid default null,
  p_request_id uuid default null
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

  -- The same request again (a retry after a lost answer): hand back the bill that was already made.
  if p_request_id is not null then
    select * into v_row from public.invoices
      where clinic_id = v_clinic_id and client_request_id = p_request_id;
    if found then
      return v_row;
    end if;
  end if;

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
    payment_mode, amount_received, invoice_date, created_by, patient_id, client_request_id
  ) values (
    v_clinic_id, v_invoice_number, p_doctor_id, p_fee_type, v_amount,
    p_patient_name, p_patient_phone, p_patient_address, p_patient_age, p_patient_gender,
    p_payment_mode, coalesce(p_amount_received, v_amount), v_date, auth.uid(), p_patient_id, p_request_id
  )
  returning * into v_row;

  return v_row;
end;
$$;

revoke execute on function public.create_invoice(uuid, text, text, text, text, int, text, text, numeric, date, uuid, uuid) from public, anon;
grant execute on function public.create_invoice(uuid, text, text, text, text, int, text, text, numeric, date, uuid, uuid) to authenticated;

-- ---- 3. a patient's consultation bill follows the patient's name, phone and doctor ----
create or replace function public.sync_invoice_with_patient()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.name is distinct from old.name
     or new.phone is distinct from old.phone
     or new.doctor_id is distinct from old.doctor_id then
    update public.invoices
      set patient_name = new.name,
          patient_phone = new.phone,
          doctor_id = new.doctor_id
      where patient_id = new.id
        and invoice_type = 'consultation'
        and removed_at is null;
  end if;
  return new;
end;
$$;

drop trigger if exists patients_sync_invoice on public.patients;
create trigger patients_sync_invoice
  after update of name, phone, doctor_id on public.patients
  for each row execute function public.sync_invoice_with_patient();
