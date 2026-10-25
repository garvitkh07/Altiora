-- Database-enforced public QR-order limits.
--
-- Product requirements require abuse protection but do not define numeric
-- thresholds. These are provisional MVP values, centralized in one protected
-- configuration row so they can be adjusted by a later migration:
--   - 3 new orders per table per 10-minute UTC bucket.
--   - 12 new orders per restaurant per 10-minute UTC bucket.
--   - 3 simultaneously open orders per table.
--   - 20 matching idempotent replays per table per 10-minute UTC bucket.
--   - 10 invalid/inactive QR attempts per restaurant-slug scope per bucket.
--
-- Rate-limit records never store raw QR tokens. Invalid-token accounting is a
-- separate scope and can never disable valid-token ordering.

create table public.public_order_rate_limit_config (
  config_key text primary key check (config_key = 'default'),
  window_minutes integer not null check (window_minutes between 1 and 1440),
  table_new_order_budget integer not null check (table_new_order_budget between 1 and 10000),
  restaurant_new_order_budget integer not null check (restaurant_new_order_budget between 1 and 100000),
  open_order_cap integer not null check (open_order_cap between 1 and 1000),
  replay_budget integer not null check (replay_budget between 1 and 100000),
  invalid_qr_budget integer not null check (invalid_qr_budget between 1 and 100000),
  updated_at timestamptz not null default timezone('utc', now())
);

insert into public.public_order_rate_limit_config (
  config_key,
  window_minutes,
  table_new_order_budget,
  restaurant_new_order_budget,
  open_order_cap,
  replay_budget,
  invalid_qr_budget
) values ('default', 10, 3, 12, 3, 20, 10)
on conflict (config_key) do nothing;

alter table public.public_order_rate_limit_config enable row level security;
revoke all on public.public_order_rate_limit_config from public, anon, authenticated;

create table public.public_order_rate_limit_buckets (
  id bigint generated always as identity primary key,
  scope_kind text not null check (scope_kind in ('TABLE', 'RESTAURANT')),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  table_id uuid references public.restaurant_tables(id) on delete cascade,
  bucket_started_at timestamptz not null,
  new_order_count integer not null default 0 check (new_order_count >= 0),
  replay_count integer not null default 0 check (replay_count >= 0),
  created_at timestamptz not null default timezone('utc', now()),
  updated_at timestamptz not null default timezone('utc', now()),
  check (
    (scope_kind = 'TABLE' and table_id is not null)
    or (scope_kind = 'RESTAURANT' and table_id is null)
  )
);

create unique index public_order_rate_limit_buckets_table_key
  on public.public_order_rate_limit_buckets (restaurant_id, table_id, bucket_started_at)
  where scope_kind = 'TABLE';

create unique index public_order_rate_limit_buckets_restaurant_key
  on public.public_order_rate_limit_buckets (restaurant_id, bucket_started_at)
  where scope_kind = 'RESTAURANT';

create index public_order_rate_limit_buckets_retention_idx
  on public.public_order_rate_limit_buckets (bucket_started_at);

alter table public.public_order_rate_limit_buckets enable row level security;
revoke all on public.public_order_rate_limit_buckets from public, anon, authenticated;

create table public.public_order_invalid_qr_buckets (
  scope_hash text not null,
  bucket_started_at timestamptz not null,
  attempt_count integer not null default 0 check (attempt_count >= 0),
  created_at timestamptz not null default timezone('utc', now()),
  updated_at timestamptz not null default timezone('utc', now()),
  primary key (scope_hash, bucket_started_at),
  check (scope_hash ~ '^[0-9a-f]{64}$')
);

create index public_order_invalid_qr_buckets_retention_idx
  on public.public_order_invalid_qr_buckets (bucket_started_at);

alter table public.public_order_invalid_qr_buckets enable row level security;
revoke all on public.public_order_invalid_qr_buckets from public, anon, authenticated;

create or replace function public.set_public_order_rate_limit_updated_at()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.updated_at = timezone('utc', now());
  return new;
end;
$$;

revoke all on function public.set_public_order_rate_limit_updated_at() from public;

create trigger public_order_rate_limit_buckets_set_updated_at
before update on public.public_order_rate_limit_buckets
for each row execute function public.set_public_order_rate_limit_updated_at();

create trigger public_order_invalid_qr_buckets_set_updated_at
before update on public.public_order_invalid_qr_buckets
for each row execute function public.set_public_order_rate_limit_updated_at();

drop function if exists public.create_order(text, text, jsonb, text, text);

create function public.create_order(
  p_restaurant_slug text,
  p_table_token text,
  p_items jsonb,
  p_special_instructions text,
  p_idempotency_key text
)
returns table (
  order_id uuid,
  order_number bigint,
  status public.order_status,
  total_amount numeric(12, 2),
  created_at timestamptz,
  replayed boolean,
  rate_limited boolean,
  rejection_code text
)
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_item jsonb;
  v_menu_item_id uuid;
  v_item_name text;
  v_unit_price numeric(10, 2);
  v_quantity integer;
  v_item_instructions text;
  v_restaurant_slug text;
  v_table_token text;
  v_restaurant_id uuid;
  v_table_id uuid;
  v_order_id uuid;
  v_order_number bigint;
  v_created_at timestamptz;
  v_total numeric(12, 2) := 0;
  v_seen_item_ids uuid[] := '{}'::uuid[];
  v_order_instructions text;
  v_idempotency_key text;
  v_request_fingerprint text;
  v_legacy_request_fingerprint text;
  v_canonical_items jsonb := '[]'::jsonb;
  v_legacy_items jsonb := '[]'::jsonb;
  v_item_position integer := 0;
  v_existing_fingerprint text;
  v_existing_order_id uuid;
  v_existing_order_number bigint;
  v_existing_status public.order_status;
  v_existing_total numeric(12, 2);
  v_existing_created_at timestamptz;
  v_constraint_name text;
  v_is_replay boolean := false;
  v_now timestamptz := clock_timestamp();
  v_bucket_started_at timestamptz;
  v_invalid_scope_hash text;
  v_config public.public_order_rate_limit_config%rowtype;
  v_table_bucket public.public_order_rate_limit_buckets%rowtype;
  v_restaurant_bucket public.public_order_rate_limit_buckets%rowtype;
  v_open_order_count integer;
begin
  select *
    into v_config
  from public.public_order_rate_limit_config
  where config_key = 'default';

  if not found then
    raise exception 'Public order rate-limit configuration is unavailable'
      using errcode = 'PZ900';
  end if;

  v_bucket_started_at := date_bin(
    make_interval(mins => v_config.window_minutes),
    v_now,
    'epoch'::timestamptz
  );

  v_restaurant_slug := nullif(btrim(p_restaurant_slug), '');
  v_table_token := nullif(btrim(p_table_token), '');
  v_order_instructions := nullif(btrim(p_special_instructions), '');
  v_idempotency_key := p_idempotency_key;

  if v_restaurant_slug is null or v_table_token is null then
    raise exception 'A restaurant slug and table token are required' using errcode = 'P0001';
  end if;

  if v_idempotency_key is null
    or v_idempotency_key <> btrim(v_idempotency_key)
    or char_length(v_idempotency_key) not between 16 and 255
    or v_idempotency_key !~ '^[A-Za-z0-9._~-]+$' then
    raise exception 'A valid idempotency key is required' using errcode = 'P0001';
  end if;

  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) < 1 then
    raise exception 'At least one item is required' using errcode = 'P0001';
  end if;

  if jsonb_array_length(p_items) > 50 then
    raise exception 'An order cannot contain more than 50 items' using errcode = 'P0001';
  end if;

  if v_order_instructions is not null and char_length(v_order_instructions) > 500 then
    raise exception 'Special instructions cannot exceed 500 characters' using errcode = 'P0001';
  end if;

  -- Normalize and fingerprint before QR lookup so the established idempotency
  -- conflict contract remains unchanged. Raw tokens are never persisted here.
  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_item_position := v_item_position + 1;

    if jsonb_typeof(v_item) <> 'object'
      or not (v_item ? 'menu_item_id')
      or not (v_item ? 'quantity')
      or jsonb_typeof(v_item -> 'menu_item_id') <> 'string'
      or jsonb_typeof(v_item -> 'quantity') <> 'number'
      or (v_item ->> 'quantity') !~ '^[0-9]+$'
      or (v_item ? 'special_instructions' and jsonb_typeof(v_item -> 'special_instructions') not in ('string', 'null'))
      or (
        select count(*)
        from jsonb_object_keys(v_item) as keys(key)
        where key not in ('menu_item_id', 'quantity', 'special_instructions')
      ) > 0 then
      raise exception 'Each item needs a menu_item_id and quantity' using errcode = 'P0001';
    end if;

    begin
      v_menu_item_id := (v_item ->> 'menu_item_id')::uuid;
    exception when invalid_text_representation then
      raise exception 'A valid menu item is required' using errcode = 'P0001';
    end;

    begin
      v_quantity := (v_item ->> 'quantity')::integer;
    exception when invalid_text_representation or numeric_value_out_of_range then
      raise exception 'Quantity must be an integer between 1 and 99' using errcode = 'P0001';
    end;

    if v_quantity < 1 or v_quantity > 99 then
      raise exception 'Quantity must be an integer between 1 and 99' using errcode = 'P0001';
    end if;

    v_item_instructions := nullif(btrim(v_item ->> 'special_instructions'), '');
    if v_item_instructions is not null and char_length(v_item_instructions) > 500 then
      raise exception 'Special instructions cannot exceed 500 characters' using errcode = 'P0001';
    end if;

    if v_menu_item_id = any(v_seen_item_ids) then
      raise exception 'Each menu item may appear only once' using errcode = 'P0001';
    end if;

    v_seen_item_ids := array_append(v_seen_item_ids, v_menu_item_id);
    v_legacy_items := v_legacy_items || jsonb_build_array(jsonb_build_object(
      'position', v_item_position,
      'menu_item_id', v_menu_item_id::text,
      'quantity', v_quantity,
      'special_instructions', v_item_instructions
    ));
    v_canonical_items := v_canonical_items || jsonb_build_array(jsonb_build_object(
      'menu_item_id', v_menu_item_id::text,
      'quantity', v_quantity,
      'special_instructions', v_item_instructions
    ));
  end loop;

  select coalesce(
    jsonb_agg(canonical_item order by (canonical_item ->> 'menu_item_id')::uuid),
    '[]'::jsonb
  )
    into v_canonical_items
  from jsonb_array_elements(v_canonical_items) as canonical(canonical_item);

  v_request_fingerprint := encode(
    extensions.digest(
      convert_to(jsonb_build_object(
        'restaurant_slug', v_restaurant_slug,
        'table_token', v_table_token,
        'items', v_canonical_items,
        'special_instructions', v_order_instructions
      )::text, 'UTF8'),
      'sha256'
    ),
    'hex'
  );

  v_legacy_request_fingerprint := encode(
    extensions.digest(
      convert_to(jsonb_build_object(
        'restaurant_slug', v_restaurant_slug,
        'table_token', v_table_token,
        'items', v_legacy_items,
        'special_instructions', v_order_instructions
      )::text, 'UTF8'),
      'sha256'
    ),
    'hex'
  );

  select o.id, o.order_number, o.status, o.total_amount, o.created_at,
         o.request_fingerprint, o.restaurant_id, o.table_id
    into v_existing_order_id, v_existing_order_number, v_existing_status,
         v_existing_total, v_existing_created_at, v_existing_fingerprint,
         v_restaurant_id, v_table_id
  from public.orders as o
  where o.idempotency_key = v_idempotency_key;

  if found then
    if v_existing_fingerprint is distinct from v_request_fingerprint
      and v_existing_fingerprint is distinct from v_legacy_request_fingerprint then
      raise exception 'Idempotency key was already used for a different request'
        using errcode = 'PZ001';
    end if;

    v_is_replay := true;
  end if;

  if not v_is_replay then
    select r.id, rt.id
      into v_restaurant_id, v_table_id
    from public.restaurants as r
    join public.restaurant_tables as rt
      on rt.restaurant_id = r.id
    where r.slug = v_restaurant_slug
      and r.is_active
      and rt.qr_token = v_table_token
      and rt.is_active;

    if not found then
      v_invalid_scope_hash := encode(
        extensions.digest(convert_to(v_restaurant_slug, 'UTF8'), 'sha256'),
        'hex'
      );

      perform pg_advisory_xact_lock(
        hashtextextended('altiora:invalid-qr:' || v_invalid_scope_hash, 0)
      );

      insert into public.public_order_invalid_qr_buckets (
        scope_hash,
        bucket_started_at,
        attempt_count
      ) values (
        v_invalid_scope_hash,
        v_bucket_started_at,
        1
      )
      on conflict (scope_hash, bucket_started_at)
      do update set attempt_count = public.public_order_invalid_qr_buckets.attempt_count + 1;

      if (
        select attempt_count
        from public.public_order_invalid_qr_buckets
        where scope_hash = v_invalid_scope_hash
          and bucket_started_at = v_bucket_started_at
      ) >= v_config.invalid_qr_budget then
        return query
        select null::uuid,
          null::bigint,
          null::public.order_status,
          null::numeric,
          null::timestamptz,
          false,
          true,
          'INVALID_QR_RATE_LIMITED';
        return;
      end if;

      return query
      select null::uuid,
        null::bigint,
        null::public.order_status,
        null::numeric,
        null::timestamptz,
        false,
        false,
        'INVALID_QR';
      return;
    end if;
  end if;

  -- All valid requests for one restaurant serialize through the same
  -- transaction-scoped advisory lock. Row locks are acquired after it, so the
  -- open-order count and both budgets cannot race past their limits.
  perform pg_advisory_xact_lock(
    hashtextextended('altiora:public-order-restaurant:' || v_restaurant_id::text, 0)
  );

  if v_is_replay then
    select r.id, rt.id
      into v_restaurant_id, v_table_id
    from public.restaurants as r
    join public.restaurant_tables as rt
      on rt.restaurant_id = r.id
    where r.id = v_restaurant_id
      and rt.id = v_table_id
    for update of r, rt;

    if not found then
      raise exception 'Public order rate-limit scope is unavailable'
        using errcode = 'PZ900';
    end if;
  else
    select r.id, rt.id
      into v_restaurant_id, v_table_id
    from public.restaurants as r
    join public.restaurant_tables as rt
      on rt.restaurant_id = r.id
    where r.id = v_restaurant_id
      and rt.id = v_table_id
      and r.slug = v_restaurant_slug
      and r.is_active
      and rt.qr_token = v_table_token
      and rt.is_active
    for update of r, rt;

    if not found then
      v_invalid_scope_hash := encode(
        extensions.digest(convert_to(v_restaurant_slug, 'UTF8'), 'sha256'),
        'hex'
      );

      perform pg_advisory_xact_lock(
        hashtextextended('altiora:invalid-qr:' || v_invalid_scope_hash, 0)
      );

      insert into public.public_order_invalid_qr_buckets (
        scope_hash,
        bucket_started_at,
        attempt_count
      ) values (
        v_invalid_scope_hash,
        v_bucket_started_at,
        1
      )
      on conflict (scope_hash, bucket_started_at)
      do update set attempt_count = public.public_order_invalid_qr_buckets.attempt_count + 1;

      if (
        select attempt_count
        from public.public_order_invalid_qr_buckets
        where scope_hash = v_invalid_scope_hash
          and bucket_started_at = v_bucket_started_at
      ) >= v_config.invalid_qr_budget then
        return query
        select null::uuid,
          null::bigint,
          null::public.order_status,
          null::numeric,
          null::timestamptz,
          false,
          true,
          'INVALID_QR_RATE_LIMITED';
        return;
      end if;

      return query
      select null::uuid,
        null::bigint,
        null::public.order_status,
        null::numeric,
        null::timestamptz,
        false,
        false,
        'INVALID_QR';
      return;
    end if;
  end if;

  if not v_is_replay then
    -- Re-check after waiting for the restaurant lock. A concurrent identical
    -- request may have committed while this call was waiting; it is a replay,
    -- not a second new-order budget consumer.
    select o.id, o.order_number, o.status, o.total_amount, o.created_at,
           o.request_fingerprint
      into v_existing_order_id, v_existing_order_number, v_existing_status,
           v_existing_total, v_existing_created_at, v_existing_fingerprint
    from public.orders as o
    where o.idempotency_key = v_idempotency_key;

    if found then
      if v_existing_fingerprint is distinct from v_request_fingerprint
        and v_existing_fingerprint is distinct from v_legacy_request_fingerprint then
        raise exception 'Idempotency key was already used for a different request'
          using errcode = 'PZ001';
      end if;

      v_is_replay := true;
    end if;
  end if;

  insert into public.public_order_rate_limit_buckets (
    scope_kind,
    restaurant_id,
    table_id,
    bucket_started_at
  ) values (
    'TABLE',
    v_restaurant_id,
    v_table_id,
    v_bucket_started_at
  )
  on conflict do nothing;

  insert into public.public_order_rate_limit_buckets (
    scope_kind,
    restaurant_id,
    table_id,
    bucket_started_at
  ) values (
    'RESTAURANT',
    v_restaurant_id,
    null,
    v_bucket_started_at
  )
  on conflict do nothing;

  select *
    into v_table_bucket
  from public.public_order_rate_limit_buckets
  where scope_kind = 'TABLE'
    and restaurant_id = v_restaurant_id
    and table_id = v_table_id
    and bucket_started_at = v_bucket_started_at
  for update;

  select *
    into v_restaurant_bucket
  from public.public_order_rate_limit_buckets
  where scope_kind = 'RESTAURANT'
    and restaurant_id = v_restaurant_id
    and bucket_started_at = v_bucket_started_at
  for update;

  if not found or v_table_bucket.id is null or v_restaurant_bucket.id is null then
    raise exception 'Public order rate-limit bucket is unavailable'
      using errcode = 'PZ900';
  end if;

  if v_is_replay then
    if v_table_bucket.replay_count >= v_config.replay_budget then
      return query
      select null::uuid,
        null::bigint,
        null::public.order_status,
        null::numeric,
        null::timestamptz,
        true,
        true,
        'REPLAY_RATE_LIMITED';
      return;
    end if;

    update public.public_order_rate_limit_buckets
    set replay_count = replay_count + 1
    where id = v_table_bucket.id;

    return query
    select v_existing_order_id,
      v_existing_order_number,
      v_existing_status,
      v_existing_total,
      v_existing_created_at,
      true,
      false,
      null::text;
    return;
  end if;

  -- Existing orders in the current bucket are included when the first counter
  -- row is created after this migration. This keeps the budget correct across a
  -- forward-only rollout without trusting a client-side count.
  update public.public_order_rate_limit_buckets
  set new_order_count = greatest(
    new_order_count,
    (
      select count(*)::integer
      from public.orders as o
      where o.restaurant_id = v_restaurant_id
        and o.table_id = v_table_id
        and o.created_at >= v_bucket_started_at
        and o.created_at < v_bucket_started_at + make_interval(mins => v_config.window_minutes)
    )
  )
  where id = v_table_bucket.id;

  update public.public_order_rate_limit_buckets
  set new_order_count = greatest(
    new_order_count,
    (
      select count(*)::integer
      from public.orders as o
      where o.restaurant_id = v_restaurant_id
        and o.created_at >= v_bucket_started_at
        and o.created_at < v_bucket_started_at + make_interval(mins => v_config.window_minutes)
    )
  )
  where id = v_restaurant_bucket.id;

  select new_order_count
    into v_table_bucket.new_order_count
  from public.public_order_rate_limit_buckets
  where id = v_table_bucket.id;

  select new_order_count
    into v_restaurant_bucket.new_order_count
  from public.public_order_rate_limit_buckets
  where id = v_restaurant_bucket.id;

  if v_table_bucket.new_order_count >= v_config.table_new_order_budget then
    return query
    select null::uuid,
      null::bigint,
      null::public.order_status,
      null::numeric,
      null::timestamptz,
      false,
      true,
      'TABLE_RATE_LIMITED';
    return;
  end if;

  if v_restaurant_bucket.new_order_count >= v_config.restaurant_new_order_budget then
    return query
    select null::uuid,
      null::bigint,
      null::public.order_status,
      null::numeric,
      null::timestamptz,
      false,
      true,
      'RESTAURANT_RATE_LIMITED';
    return;
  end if;

  select count(*)::integer
    into v_open_order_count
  from public.orders as o
  where o.restaurant_id = v_restaurant_id
    and o.table_id = v_table_id
    and o.status in ('NEW', 'PREPARING', 'READY');

  if v_open_order_count >= v_config.open_order_cap then
    return query
    select null::uuid,
      null::bigint,
      null::public.order_status,
      null::numeric,
      null::timestamptz,
      false,
      true,
      'OPEN_ORDER_CAP';
    return;
  end if;

  -- Validate every item against current database price and availability only
  -- after all expected rejection checks. Unexpected SQL failures still abort
  -- the transaction and roll back any counter changes.
  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_menu_item_id := (v_item ->> 'menu_item_id')::uuid;
    v_quantity := (v_item ->> 'quantity')::integer;

    select mi.name, mi.price
      into v_item_name, v_unit_price
    from public.menu_items as mi
    join public.categories as c
      on c.id = mi.category_id
     and c.restaurant_id = mi.restaurant_id
    where mi.id = v_menu_item_id
      and mi.restaurant_id = v_restaurant_id
      and mi.is_available
      and c.is_active
    for update of mi;

    if not found then
      raise exception 'A menu item is not available' using errcode = 'P0001';
    end if;

    v_total := v_total + round(v_unit_price * v_quantity, 2);
  end loop;

  begin
    insert into public.orders as new_order (
      restaurant_id,
      table_id,
      created_by,
      status,
      subtotal_amount,
      tax_amount,
      total_amount,
      special_instructions,
      idempotency_key,
      request_fingerprint
    ) values (
      v_restaurant_id,
      v_table_id,
      auth.uid(),
      'NEW',
      v_total,
      0,
      v_total,
      v_order_instructions,
      v_idempotency_key,
      v_request_fingerprint
    )
    returning new_order.id, new_order.order_number, new_order.created_at
      into v_order_id, v_order_number, v_created_at;
  exception when unique_violation then
    get stacked diagnostics v_constraint_name = constraint_name;

    if v_constraint_name is distinct from 'orders_idempotency_key_key' then
      raise;
    end if;

    select o.id, o.order_number, o.status, o.total_amount, o.created_at,
           o.request_fingerprint, o.restaurant_id, o.table_id
      into v_existing_order_id, v_existing_order_number, v_existing_status,
           v_existing_total, v_existing_created_at, v_existing_fingerprint,
           v_restaurant_id, v_table_id
    from public.orders as o
    where o.idempotency_key = v_idempotency_key;

    if not found then
      raise;
    end if;

    if v_existing_fingerprint is distinct from v_request_fingerprint
      and v_existing_fingerprint is distinct from v_legacy_request_fingerprint then
      raise exception 'Idempotency key was already used for a different request'
        using errcode = 'PZ001';
    end if;

    if v_table_bucket.replay_count >= v_config.replay_budget then
      return query
      select null::uuid,
        null::bigint,
        null::public.order_status,
        null::numeric,
        null::timestamptz,
        true,
        true,
        'REPLAY_RATE_LIMITED';
      return;
    end if;

    update public.public_order_rate_limit_buckets
    set replay_count = replay_count + 1
    where id = v_table_bucket.id;

    return query
    select v_existing_order_id,
      v_existing_order_number,
      v_existing_status,
      v_existing_total,
      v_existing_created_at,
      true,
      false,
      null::text;
    return;
  end;

  for v_item in select value from jsonb_array_elements(p_items)
  loop
    v_menu_item_id := (v_item ->> 'menu_item_id')::uuid;
    v_quantity := (v_item ->> 'quantity')::integer;
    v_item_instructions := nullif(btrim(v_item ->> 'special_instructions'), '');

    select mi.name, mi.price
      into v_item_name, v_unit_price
    from public.menu_items as mi
    where mi.id = v_menu_item_id
      and mi.restaurant_id = v_restaurant_id;

    insert into public.order_items (
      order_id,
      restaurant_id,
      menu_item_id,
      item_name_snapshot,
      unit_price_snapshot,
      quantity,
      line_total,
      special_instructions
    ) values (
      v_order_id,
      v_restaurant_id,
      v_menu_item_id,
      v_item_name,
      v_unit_price,
      v_quantity,
      round(v_unit_price * v_quantity, 2),
      v_item_instructions
    );
  end loop;

  update public.public_order_rate_limit_buckets
  set new_order_count = new_order_count + 1
  where id in (v_table_bucket.id, v_restaurant_bucket.id);

  return query
  select v_order_id,
    v_order_number,
    'NEW'::public.order_status,
    v_total,
    v_created_at,
    false,
    false,
    null::text;
end;
$$;

revoke all on function public.create_order(text, text, jsonb, text, text) from public;
grant execute on function public.create_order(text, text, jsonb, text, text) to anon, authenticated;
