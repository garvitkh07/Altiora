-- pgTAP coverage for database-enforced public order rate limiting.
-- The tests call create_order directly as anon and roll back all fixtures.

begin;

create extension if not exists pgtap;

select plan(24);

insert into public.restaurants (id, name, slug, currency)
values
  ('60000000-0000-4000-8000-000000000101', 'Rate Tenant A', 'rate-tenant-a', 'INR'),
  ('60000000-0000-4000-8000-000000000102', 'Rate Tenant B', 'rate-tenant-b', 'USD');

insert into public.categories (id, restaurant_id, name)
values
  ('60000000-0000-4000-8000-000000000201', '60000000-0000-4000-8000-000000000101', 'Rate Category A'),
  ('60000000-0000-4000-8000-000000000202', '60000000-0000-4000-8000-000000000102', 'Rate Category B');

insert into public.menu_items (id, restaurant_id, category_id, name, price)
values
  ('60000000-0000-4000-8000-000000000301', '60000000-0000-4000-8000-000000000101', '60000000-0000-4000-8000-000000000201', 'Rate Item A', 10),
  ('60000000-0000-4000-8000-000000000302', '60000000-0000-4000-8000-000000000102', '60000000-0000-4000-8000-000000000202', 'Rate Item B', 20);

insert into public.restaurant_tables (id, restaurant_id, label, qr_token)
values
  ('60000000-0000-4000-8000-000000000401', '60000000-0000-4000-8000-000000000101', 'Rate A Table A', 'rate-a-token-a'),
  ('60000000-0000-4000-8000-000000000402', '60000000-0000-4000-8000-000000000101', 'Rate A Table B', 'rate-a-token-b'),
  ('60000000-0000-4000-8000-000000000403', '60000000-0000-4000-8000-000000000101', 'Rate A Table C', 'rate-a-token-c'),
  ('60000000-0000-4000-8000-000000000404', '60000000-0000-4000-8000-000000000102', 'Rate B Table D', 'rate-b-token-d'),
  ('60000000-0000-4000-8000-000000000405', '60000000-0000-4000-8000-000000000102', 'Rate B Table E', 'rate-b-token-e'),
  ('60000000-0000-4000-8000-000000000406', '60000000-0000-4000-8000-000000000102', 'Rate B Table F', 'rate-b-token-f');

update public.public_order_rate_limit_config
set window_minutes = 10,
    table_new_order_budget = 2,
    restaurant_new_order_budget = 3,
    open_order_cap = 2,
    replay_budget = 2,
    invalid_qr_budget = 2;

select ok(
  to_regclass('public.public_order_rate_limit_buckets') is not null
  and to_regclass('public.public_order_invalid_qr_buckets') is not null
  and to_regclass('public.public_order_rate_limit_config') is not null,
  'rate-limit configuration and counter tables exist'
);

select ok(
  not exists (
    select 1
    from information_schema.columns
    where table_schema = 'public'
      and table_name in ('public_order_rate_limit_buckets', 'public_order_invalid_qr_buckets')
      and column_name in ('qr_token', 'table_token')
  ),
  'rate-limit tables do not store raw QR tokens'
);

set local role anon;

select ok(
  (select replayed = false and rate_limited = false and rejection_code is null
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-a',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-a-key-0000001'
   )),
  'a request within the table and restaurant budgets succeeds'
);
select ok(
  (select replayed = false and rate_limited = false and rejection_code is null
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-a',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-a-key-0000002'
   )),
  'a second request within the table budget succeeds'
);
select is(
  (select rejection_code
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-a',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-a-key-0000003'
   )),
  'TABLE_RATE_LIMITED',
  'a new order beyond the table budget is rejected without an exception'
);

reset role;
select is(
  (select count(*) from public.orders where restaurant_id = '60000000-0000-4000-8000-000000000101'),
  2::bigint,
  'a rate-limited new order does not create an order'
);
select is(
  (select new_order_count
   from public.public_order_rate_limit_buckets
   where scope_kind = 'TABLE'
     and table_id = '60000000-0000-4000-8000-000000000401'),
  2,
  'the table new-order counter persists across a controlled rejection'
);

set local role anon;
select ok(
  (select replayed = true and rate_limited = false and rejection_code is null
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-a',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-a-key-0000001'
   )),
  'a matching replay does not consume a new-order budget slot'
);
select ok(
  (select replayed = true and rate_limited = false and rejection_code is null
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-a',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-a-key-0000001'
   )),
  'a second matching replay remains within the replay budget'
);
select is(
  (select rejection_code
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-a',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-a-key-0000001'
   )),
  'REPLAY_RATE_LIMITED',
  'matching replays have their own bounded budget'
);
reset role;
select is(
  (select replay_count
   from public.public_order_rate_limit_buckets
   where scope_kind = 'TABLE'
     and table_id = '60000000-0000-4000-8000-000000000401'),
  2,
  'the replay counter persists when the replay cap is reached'
);

select throws_ok(
  $$select * from public.create_order(
    'rate-tenant-a',
    'rate-a-token-a',
    jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 2)),
    null,
    'rate-a-key-0000001'
  )$$,
  'PZ001',
  'Idempotency key was already used for a different request',
  'same-key different-payload conflicts remain unchanged'
);

set local role anon;
select is(
  (select rejection_code
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-a',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-a-key-0000004'
   )),
  'TABLE_RATE_LIMITED',
  'a different idempotency key cannot bypass the table budget'
);

reset role;
update public.public_order_rate_limit_config
set table_new_order_budget = 1000,
    restaurant_new_order_budget = 1000,
    open_order_cap = 1,
    replay_budget = 1000;

set local role anon;
select ok(
  (select rejection_code is null and rate_limited = false
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-b',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-b-key-0000001'
   )),
  'an order on a second table can be created before its open-order cap is reached'
);
select is(
  (select rejection_code
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-b',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-b-key-0000002'
   )),
  'OPEN_ORDER_CAP',
  'the open-order cap is enforced atomically'
);

reset role;
update public.orders
set status = 'PREPARING'
where id = (
  select id from public.orders
  where idempotency_key = 'rate-b-key-0000001'
);
update public.orders
set status = 'READY'
where id = (
  select id from public.orders
  where idempotency_key = 'rate-b-key-0000001'
);
update public.orders
set status = 'SERVED'
where id = (
  select id from public.orders
  where idempotency_key = 'rate-b-key-0000001'
);

set local role anon;
select ok(
  (select rejection_code is null and rate_limited = false
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-b',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-b-key-0000003'
   )),
  'SERVED orders do not count toward the open-order cap'
);

reset role;
update public.public_order_rate_limit_config
set table_new_order_budget = 1000,
    restaurant_new_order_budget = 2,
    open_order_cap = 1000,
    replay_budget = 1000;

set local role anon;
select ok(
  (select rejection_code is null and rate_limited = false
   from public.create_order(
     'rate-tenant-b',
     'rate-b-token-d',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000302', 'quantity', 1)),
     null,
     'rate-c-key-0000001'
   )),
  'the first order in a restaurant budget succeeds'
);
select ok(
  (select rejection_code is null and rate_limited = false
   from public.create_order(
     'rate-tenant-b',
     'rate-b-token-e',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000302', 'quantity', 1)),
     null,
     'rate-c-key-0000002'
   )),
  'the second order across another table consumes the restaurant budget'
);
select is(
  (select rejection_code
   from public.create_order(
     'rate-tenant-b',
     'rate-b-token-f',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000302', 'quantity', 1)),
     null,
     'rate-c-key-0000003'
   )),
  'RESTAURANT_RATE_LIMITED',
  'the restaurant budget applies across tables'
);

reset role;
update public.public_order_rate_limit_config
set table_new_order_budget = 1000,
    restaurant_new_order_budget = 1000,
    open_order_cap = 1000,
    replay_budget = 1000,
    invalid_qr_budget = 2;

set local role anon;
select is(
  (select rejection_code
   from public.create_order(
     'rate-tenant-a',
     'rate-a-invalid-token',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-invalid-key-000001'
   )),
  'INVALID_QR',
  'the first invalid QR attempt returns a controlled invalid-token result'
);
select is(
  (select rejection_code
   from public.create_order(
     'rate-tenant-a',
     'rate-a-invalid-token',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-invalid-key-000002'
   )),
  'INVALID_QR_RATE_LIMITED',
  'repeated invalid QR attempts reach their separate cap'
);

reset role;
select is(
  (select attempt_count from public.public_order_invalid_qr_buckets limit 1),
  2,
  'invalid QR accounting persists across controlled rejections'
);

set local role anon;
select ok(
  (select rejection_code is null and rate_limited = false
   from public.create_order(
     'rate-tenant-a',
     'rate-a-token-c',
     jsonb_build_array(jsonb_build_object('menu_item_id', '60000000-0000-4000-8000-000000000301', 'quantity', 1)),
     null,
     'rate-valid-after-invalid-0001'
   )),
  'invalid-token caps do not disable valid-token ordering'
);

set local role anon;
select throws_ok(
  $$select * from public.public_order_rate_limit_buckets limit 1$$,
  '42501',
  'permission denied for table public_order_rate_limit_buckets',
  'anonymous callers cannot inspect rate-limit counters directly'
);

select * from finish();

rollback;
