-- ============================================================
-- ClinVision, migration 123: the nightly close also finishes patients left over from a past day.
--
-- Until now the nightly close (just after midnight India time) only turned "booked" and "skipped" patients of
-- earlier days into no-shows. A patient left "waiting" or "in consultation" (the doctor forgot to press Done, or a
-- screen was closed) stayed that way for ever on a past date and showed up as "waiting now" in the patient lists.
-- Now, for any earlier day: still waiting becomes no-show (they never saw the doctor) and still in consultation
-- becomes done.
--
-- Safe to run more than once. Run this once in the Supabase SQL Editor, after 122.
-- ============================================================

create or replace function public.auto_close_previous_day()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_today date;
begin
  v_today := (now() at time zone 'Asia/Kolkata')::date;

  update public.patients
  set status = 'no_show'
  where status = 'booked'
    and booked_date < v_today;

  update public.patients
  set status = 'no_show'
  where status = 'skipped'
    and token_date < v_today;

  -- Left over from an earlier day.
  update public.patients
  set status = 'no_show'
  where status = 'waiting'
    and token_date < v_today;

  update public.patients
  set status = 'done',
      done_at = coalesce(done_at, now())
  where status = 'in_consult'
    and token_date < v_today;

  update public.clinics
  set last_closed_date = v_today - 1, closed_at = now()
  where last_closed_date is distinct from v_today - 1;
end;
$$;

revoke execute on function public.auto_close_previous_day() from public, anon, authenticated;

-- Tidy up what is already stuck: patients still waiting or in consultation on a day before today.
update public.patients
set status = 'no_show'
where status = 'waiting'
  and token_date < (now() at time zone 'Asia/Kolkata')::date;

update public.patients
set status = 'done',
    done_at = coalesce(done_at, now())
where status = 'in_consult'
  and token_date < (now() at time zone 'Asia/Kolkata')::date;
