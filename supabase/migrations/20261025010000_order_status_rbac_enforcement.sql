-- Enforce order-status authorization through one atomic database operation.
-- Direct authenticated table updates are removed after this RPC is installed.

alter table public.orders
  add column if not exists cancelled_at timestamptz,
  add column if not exists cancelled_by uuid references auth.users(id) on delete set null,
  add column if not exists cancellation_reason text;

alter table public.orders
  drop constraint if exists orders_cancellation_metadata_check;

alter table public.orders
  add constraint orders_cancellation_metadata_check
  check (
    (
      cancelled_at is null
      and cancelled_by is null
      and cancellation_reason is null
    )
    or (
      status = 'CANCELLED'
      and cancelled_at is not null
      and cancelled_by is not null
      and cancellation_reason is not null
      and char_length(btrim(cancellation_reason)) between 1 and 500
    )
  );

create or replace function public.prevent_order_immutable_updates()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  if new.id is distinct from old.id
    or new.order_number is distinct from old.order_number
    or new.restaurant_id is distinct from old.restaurant_id
    or new.table_id is distinct from old.table_id
    or new.created_by is distinct from old.created_by
    or new.created_at is distinct from old.created_at
    or new.subtotal_amount is distinct from old.subtotal_amount
    or new.tax_amount is distinct from old.tax_amount
    or new.total_amount is distinct from old.total_amount
    or new.special_instructions is distinct from old.special_instructions
    or new.idempotency_key is distinct from old.idempotency_key
    or new.request_fingerprint is distinct from old.request_fingerprint then
    raise exception 'Only an order status may be changed'
      using errcode = 'P0001';
  end if;

  if new.status is distinct from old.status then
    if new.status = 'CANCELLED' then
      if old.status not in ('NEW', 'PREPARING', 'READY')
        or new.cancelled_at is null
        or new.cancelled_by is null
        or new.cancelled_by is distinct from auth.uid()
        or new.cancellation_reason is null
        or char_length(btrim(new.cancellation_reason)) not between 1 and 500 then
        raise exception 'Authorized cancellation metadata is required'
          using errcode = 'P0001';
      end if;
    elsif new.cancelled_at is distinct from old.cancelled_at
      or new.cancelled_by is distinct from old.cancelled_by
      or new.cancellation_reason is distinct from old.cancellation_reason then
      raise exception 'Cancellation metadata may only change when cancelling an order'
        using errcode = 'P0001';
    end if;
  elsif new.cancelled_at is distinct from old.cancelled_at
    or new.cancelled_by is distinct from old.cancelled_by
    or new.cancellation_reason is distinct from old.cancellation_reason then
    raise exception 'Cancellation metadata may only change when cancelling an order'
      using errcode = 'P0001';
  end if;

  return new;
end;
$$;

revoke all on function public.prevent_order_immutable_updates() from public;

create or replace function public.prevent_invalid_order_status_transitions()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if new.status = old.status then
    return new;
  end if;

  if (old.status = 'NEW' and new.status = 'PREPARING')
    or (old.status = 'PREPARING' and new.status = 'READY')
    or (old.status = 'READY' and new.status in ('SERVED', 'CANCELLED'))
    or (old.status in ('NEW', 'PREPARING') and new.status = 'CANCELLED') then
    return new;
  end if;

  raise exception 'Invalid order status transition' using errcode = 'P0001';
end;
$$;

revoke all on function public.prevent_invalid_order_status_transitions() from public;

create or replace function public.transition_order_status(
  p_order_id uuid,
  p_expected_status public.order_status,
  p_next_status public.order_status,
  p_cancellation_reason text default null
)
returns table (
  order_id uuid,
  order_number bigint,
  status public.order_status,
  total_amount numeric(12, 2),
  cancelled_at timestamptz,
  cancelled_by uuid,
  cancellation_reason text
)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_order public.orders%rowtype;
  v_reason text := nullif(btrim(p_cancellation_reason), '');
begin
  if v_user_id is null then
    raise exception 'Staff authentication is required' using errcode = '42501';
  end if;

  select o.*
    into v_order
  from public.orders as o
  where o.id = p_order_id
  for update;

  if not found then
    raise exception 'Order not found or not accessible' using errcode = 'P0002';
  end if;

  -- The restaurant is derived from the locked order row. The caller cannot
  -- select a tenant by passing a restaurant identifier to this RPC.
  if not exists (
    select 1
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.restaurant_id = v_order.restaurant_id
      and rm.user_id = v_user_id
      and rm.is_active
      and r.is_active
  ) then
    raise exception 'Order not found or not accessible' using errcode = 'P0002';
  end if;

  if p_expected_status is null or p_next_status is null then
    raise exception 'A current and next order status are required'
      using errcode = 'P0004';
  end if;

  if v_order.status is distinct from p_expected_status then
    raise exception 'The order status changed before this request was applied'
      using errcode = 'P0003';
  end if;

  if not (
    (v_order.status = 'NEW' and p_next_status = 'PREPARING')
    or (v_order.status = 'PREPARING' and p_next_status = 'READY')
    or (v_order.status = 'READY' and p_next_status = 'SERVED')
    or (v_order.status in ('NEW', 'PREPARING', 'READY') and p_next_status = 'CANCELLED')
  ) then
    raise exception 'That order status transition is not allowed'
      using errcode = 'P0004';
  end if;

  if p_next_status = 'CANCELLED' then
    if v_reason is null or char_length(v_reason) > 500 then
      raise exception 'A cancellation reason is required'
        using errcode = 'P0005';
    end if;

    if not public.has_effective_permission(v_order.restaurant_id, 'orders.cancel') then
      raise exception 'You do not have permission to cancel orders'
        using errcode = 'P0006';
    end if;

    update public.orders
    set status = 'CANCELLED',
        cancelled_at = clock_timestamp(),
        cancelled_by = v_user_id,
        cancellation_reason = v_reason
    where id = v_order.id;
  else
    if v_reason is not null then
      raise exception 'Cancellation reason is only valid when cancelling an order'
        using errcode = 'P0004';
    end if;

    if not public.has_effective_permission(v_order.restaurant_id, 'orders.status.advance') then
      raise exception 'You do not have permission to advance order status'
        using errcode = 'P0006';
    end if;

    update public.orders
    set status = p_next_status
    where id = v_order.id;
  end if;

  return query
  select
    o.id,
    o.order_number,
    o.status,
    o.total_amount,
    o.cancelled_at,
    o.cancelled_by,
    o.cancellation_reason
  from public.orders as o
  where o.id = v_order.id;
end;
$$;

revoke all on function public.transition_order_status(
  uuid,
  public.order_status,
  public.order_status,
  text
) from public, anon, authenticated, service_role;

grant execute on function public.transition_order_status(
  uuid,
  public.order_status,
  public.order_status,
  text
) to authenticated;

-- The authenticated client must use transition_order_status. Remove both
-- table-level and column-level UPDATE paths so a REST/table update cannot
-- bypass the permission checks above.
drop policy if exists orders_member_status_update on public.orders;
revoke update on public.orders from public, anon, authenticated;
revoke update (
  id,
  order_number,
  restaurant_id,
  table_id,
  created_by,
  status,
  subtotal_amount,
  tax_amount,
  total_amount,
  special_instructions,
  created_at,
  updated_at,
  idempotency_key,
  request_fingerprint,
  cancelled_at,
  cancelled_by,
  cancellation_reason
) on public.orders from public, anon, authenticated;
