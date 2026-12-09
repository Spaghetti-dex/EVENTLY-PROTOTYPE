begin;

-- New bookings and pending reschedules are payable through 11:59 PM on the
-- reservation date in the business timezone (Asia/Manila).
create or replace function public.evently_set_reservation_event_day_deadline()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if lower(coalesce(new.status::text, 'pending')) = 'pending'
     and new.reservation_date is not null then
    new.payment_due_at :=
      (((new.reservation_date + 1)::timestamp at time zone 'Asia/Manila')
        - interval '1 microsecond');
    new.expired_at := null;
  end if;
  return new;
end;
$$;

drop trigger if exists evently_reservation_event_day_deadline_insert on public.reservations;
create trigger evently_reservation_event_day_deadline_insert
before insert on public.reservations
for each row execute function public.evently_set_reservation_event_day_deadline();

drop trigger if exists evently_reservation_event_day_deadline_update on public.reservations;
create trigger evently_reservation_event_day_deadline_update
before update of reservation_date on public.reservations
for each row
when (new.reservation_date is distinct from old.reservation_date)
execute function public.evently_set_reservation_event_day_deadline();

comment on column public.reservations.payment_due_at is
  'Automatically set to 11:59:59.999999 PM Asia/Manila on reservation_date for pending bookings.';

-- Backfill only current/future pending bookings. Historical reservations are
-- preserved without retroactively expiring their legacy payment terms.
update public.reservations
set payment_due_at =
  (((reservation_date + 1)::timestamp at time zone 'Asia/Manila') - interval '1 microsecond'),
    expired_at = null,
    updated_at = now()
where status::text = 'pending'
  and reservation_date >= (now() at time zone 'Asia/Manila')::date
  and payment_due_at is null;

-- Enforce the saved deadline at the database boundary, not only in the UI.
create or replace function public.evently_enforce_reservation_payment_deadline()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_reservation public.reservations%rowtype;
begin
  if new.reservation_id is null then
    new.submitted_at := coalesce(new.submitted_at, clock_timestamp());
    return new;
  end if;

  select * into v_reservation
  from public.reservations
  where id = new.reservation_id
  for update;

  if not found then
    raise exception 'The reservation linked to this payment does not exist';
  end if;

  if lower(v_reservation.status::text) not in ('pending', 'confirmed') then
    raise exception 'Payment submission is unavailable for this reservation';
  end if;

  if lower(v_reservation.status::text) = 'pending'
     and (
       v_reservation.expired_at is not null
       or (v_reservation.payment_due_at is not null
           and clock_timestamp() > v_reservation.payment_due_at)
     ) then
    raise exception 'The payment deadline has passed. Payment must be submitted by 11:59 PM on the event date (Asia/Manila).';
  end if;

  new.submitted_at := coalesce(new.submitted_at, clock_timestamp());
  return new;
end;
$$;

drop trigger if exists evently_payment_event_day_deadline on public.payments;
create trigger evently_payment_event_day_deadline
before insert on public.payments
for each row execute function public.evently_enforce_reservation_payment_deadline();

revoke all on function public.evently_enforce_reservation_payment_deadline() from public, anon, authenticated;

-- Expire unpaid reservations after their event-day deadline. A valid, timely
-- non-demo payment that covers the remaining deposit keeps the reservation
-- alive while an administrator reviews it.
create or replace function public.evently_expire_unpaid_reservations()
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_reservation public.reservations%rowtype;
  v_required_deposit numeric(12,2);
  v_verified_amount numeric(12,2);
  v_pending_amount numeric(12,2);
  v_count integer := 0;
  v_reason text := 'Payment was not submitted by the event-day deadline';
begin
  for v_reservation in
    select reservation.*
    from public.reservations reservation
    where reservation.status::text = 'pending'
      and reservation.payment_due_at is not null
      and reservation.payment_due_at <= clock_timestamp()
      and reservation.expired_at is null
    order by reservation.payment_due_at, reservation.id
    for update skip locked
  loop
    v_required_deposit := coalesce(
      nullif(v_reservation.deposit_amount, 0),
      round(coalesce(v_reservation.total_amount, 0) * 0.30, 2)
    );

    select coalesce(sum(payment.amount), 0)
    into v_verified_amount
    from public.payments payment
    where payment.reservation_id = v_reservation.id
      and payment.status = 'verified'
      and payment.demo_mode is not true
      and coalesce(payment.submitted_at, payment.created_at) <= v_reservation.payment_due_at
      and nullif(trim(payment.reference_number), '') is not null
      and nullif(trim(payment.proof_url), '') is not null
      and exists (
        select 1 from storage.objects object
        where object.bucket_id = 'payment-proofs'
          and object.name = payment.proof_url
      );

    select coalesce(sum(payment.amount), 0)
    into v_pending_amount
    from public.payments payment
    where payment.reservation_id = v_reservation.id
      and payment.status = 'pending'
      and payment.demo_mode is not true
      and coalesce(payment.submitted_at, payment.created_at) <= v_reservation.payment_due_at
      and nullif(trim(payment.reference_number), '') is not null
      and nullif(trim(payment.proof_url), '') is not null
      and exists (
        select 1 from storage.objects object
        where object.bucket_id = 'payment-proofs'
          and object.name = payment.proof_url
      );

    if v_verified_amount + v_pending_amount < v_required_deposit then
      update public.reservations
      set status = 'cancelled'::public.booking_status,
          expired_at = clock_timestamp(),
          cancellation_reason = v_reason,
          updated_at = now()
      where id = v_reservation.id
        and status::text = 'pending'
        and expired_at is null;

      if found then
        update public.orders
        set status = 'cancelled',
            cancellation_reason = v_reason,
            updated_at = now()
        where reservation_id = v_reservation.id
          and status::text = 'pending';

        insert into public.notifications(user_id, title, message, type)
        values (
          v_reservation.customer_id,
          'Booking expired',
          'Your booking ' || coalesce(v_reservation.reservation_code, v_reservation.id::text)
            || ' expired because the required payment was not submitted by 11:59 PM on the event date. The schedule has been released.',
          'booking'
        );

        v_count := v_count + 1;
      end if;
    end if;
  end loop;

  return v_count;
end;
$$;

revoke all on function public.evently_expire_unpaid_reservations() from public, anon, authenticated;

-- Replace the disabled approval stub with a guarded workflow. Payment proof
-- must be verified, non-demo, timely, and sufficient; schedule/resource checks
-- are repeated inside the database before the booking is confirmed.
create or replace function public.evently_admin_approve_booking(
  p_reservation_id uuid,
  p_schedule_verified boolean
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := auth.uid();
  v_reservation public.reservations%rowtype;
  v_required_deposit numeric(12,2);
  v_verified_amount numeric(12,2);
  v_schedule jsonb;
  v_orders_updated integer := 0;
begin
  if v_actor is null or not exists (
    select 1 from public.profiles
    where id = v_actor and role::text in ('admin', 'owner')
  ) then
    raise exception 'Administrator access required' using errcode = '42501';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('evently-resource-schedule-global', 0)
  );
  perform public.evently_expire_unpaid_reservations();

  select * into v_reservation
  from public.reservations
  where id = p_reservation_id
  for update;

  if not found then
    raise exception 'Reservation not found';
  end if;

  if v_reservation.status::text = 'confirmed' then
    return jsonb_build_object(
      'reservation_id', v_reservation.id,
      'status', 'confirmed',
      'already_confirmed', true
    );
  end if;

  if v_reservation.status::text <> 'pending' or v_reservation.expired_at is not null then
    raise exception 'Only an active pending reservation can be confirmed';
  end if;

  if p_schedule_verified is distinct from true then
    raise exception 'Review and verify the reservation schedule before confirming the booking';
  end if;

  v_required_deposit := coalesce(
    nullif(v_reservation.deposit_amount, 0),
    round(coalesce(v_reservation.total_amount, 0) * 0.30, 2)
  );

  select coalesce(sum(payment.amount), 0)
  into v_verified_amount
  from public.payments payment
  where payment.reservation_id = v_reservation.id
    and payment.status = 'verified'
    and payment.demo_mode is not true
    and (
      v_reservation.payment_due_at is null
      or coalesce(payment.submitted_at, payment.created_at) <= v_reservation.payment_due_at
    )
    and nullif(trim(payment.reference_number), '') is not null
    and nullif(trim(payment.proof_url), '') is not null
    and exists (
      select 1 from storage.objects object
      where object.bucket_id = 'payment-proofs'
        and object.name = payment.proof_url
    );

  if v_verified_amount < v_required_deposit then
    raise exception 'Booking confirmation requires timely verified payment proof covering the required deposit of %', v_required_deposit;
  end if;

  v_schedule := public.evently_admin_check_reservation_schedule(v_reservation.id);

  if coalesce((v_schedule ->> 'schedule_complete')::boolean, false) is not true
     or coalesce((v_schedule ->> 'resource_valid')::boolean, false) is not true
     or coalesce((v_schedule ->> 'no_conflict')::boolean, false) is not true then
    raise exception 'Booking cannot be confirmed until its schedule and venue are valid: %',
      coalesce(v_schedule ->> 'reason', 'Review the reservation schedule and venue');
  end if;

  update public.reservations
  set status = 'confirmed'::public.booking_status,
      approved_by = v_actor,
      approved_at = now(),
      updated_at = now()
  where id = v_reservation.id
    and status::text = 'pending';

  update public.orders
  set status = 'confirmed',
      updated_at = now()
  where reservation_id = v_reservation.id
    and status::text = 'pending';
  get diagnostics v_orders_updated = row_count;

  insert into public.notifications(user_id, title, message, type)
  values (
    v_reservation.customer_id,
    'Booking confirmed',
    'Your reservation ' || coalesce(v_reservation.reservation_code, v_reservation.id::text)
      || ' has been confirmed after payment and schedule verification.',
    'booking'
  );

  insert into public.admin_activity_logs(admin_id, action, description, entity_type, entity_id)
  values (
    v_actor,
    'reservation_approved',
    'Confirmed reservation ' || coalesce(v_reservation.reservation_code, v_reservation.id::text)
      || '; verified payment: ' || v_verified_amount::text
      || '; linked pending orders confirmed: ' || v_orders_updated::text,
    'reservation',
    v_reservation.id
  );

  return jsonb_build_object(
    'reservation_id', v_reservation.id,
    'reservation_code', v_reservation.reservation_code,
    'status', 'confirmed',
    'orders_updated', v_orders_updated,
    'already_confirmed', false
  );
end;
$$;

revoke all on function public.evently_admin_approve_booking(uuid, boolean) from public, anon;
grant execute on function public.evently_admin_approve_booking(uuid, boolean) to authenticated;

-- Run expiration once per minute so expired unpaid bookings release their slot.
create extension if not exists pg_cron;

do $$
declare
  v_job_id bigint;
begin
  select jobid into v_job_id
  from cron.job
  where jobname = 'evently-expire-unpaid-reservations';

  if v_job_id is not null then
    perform cron.unschedule(v_job_id);
  end if;

  perform cron.schedule(
    'evently-expire-unpaid-reservations',
    '* * * * *',
    'select public.evently_expire_unpaid_reservations();'
  );
end;
$$;

notify pgrst, 'reload schema';
commit;
