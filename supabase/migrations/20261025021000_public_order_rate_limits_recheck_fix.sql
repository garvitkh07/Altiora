-- Forward-only compatibility correction for databases where
-- 20261025020000 was applied before its concurrent-replay recheck was fixed.
-- Fresh databases receive the corrected function from 20261025020000 and this
-- migration is intentionally a no-op there.

do $$
declare
  v_definition text;
  v_old_block text := $old$
    -- Re-check after waiting for the restaurant lock. A concurrent identical
    -- request may have committed while this call was waiting; it is a replay,
    -- not a second new-order budget consumer.
    select o.id, o.order_number, o.status, o.total_amount, o.created_at,
           o.request_fingerprint, o.restaurant_id, o.table_id
      into v_existing_order_id, v_existing_order_number, v_existing_status,
           v_existing_total, v_existing_created_at, v_existing_fingerprint,
           v_restaurant_id, v_table_id
    from public.orders as o
    where o.idempotency_key = v_idempotency_key;
$old$;
  v_new_block text := $new$
    -- Re-check after waiting for the restaurant lock. A concurrent identical
    -- request may have committed while this call was waiting; it is a replay,
    -- not a second new-order budget consumer.
    select o.id, o.order_number, o.status, o.total_amount, o.created_at,
           o.request_fingerprint
      into v_existing_order_id, v_existing_order_number, v_existing_status,
           v_existing_total, v_existing_created_at, v_existing_fingerprint
    from public.orders as o
    where o.idempotency_key = v_idempotency_key;
$new$;
begin
  select pg_get_functiondef(
    'public.create_order(text,text,jsonb,text,text)'::regprocedure
  )
    into v_definition;

  if position(v_old_block in v_definition) > 0 then
    execute replace(v_definition, v_old_block, v_new_block);
  end if;
end;
$$;
