-- pgTAP coverage for the database-enforced order-status transition path.
-- Fixtures are transactional and rolled back at the end of the file.

begin;

create extension if not exists pgtap;

select plan(33);

insert into auth.users (id, aud, role, email)
values
  ('40000000-0000-4000-8000-000000000001', 'authenticated', 'authenticated', 'status-owner@example.test'),
  ('40000000-0000-4000-8000-000000000002', 'authenticated', 'authenticated', 'status-manager@example.test'),
  ('40000000-0000-4000-8000-000000000003', 'authenticated', 'authenticated', 'status-staff@example.test'),
  ('40000000-0000-4000-8000-000000000004', 'authenticated', 'authenticated', 'status-override-staff@example.test'),
  ('40000000-0000-4000-8000-000000000005', 'authenticated', 'authenticated', 'status-other-tenant@example.test');

insert into public.restaurants (id, name, slug, currency)
values
  ('40000000-0000-4000-8000-000000000101', 'Status Tenant A', 'status-tenant-a', 'INR'),
  ('40000000-0000-4000-8000-000000000102', 'Status Tenant B', 'status-tenant-b', 'USD');

insert into public.restaurant_members (id, restaurant_id, user_id, role, is_active)
values
  ('40000000-0000-4000-8000-000000000201', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000001', 'OWNER', true),
  ('40000000-0000-4000-8000-000000000202', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000002', 'MANAGER', true),
  ('40000000-0000-4000-8000-000000000203', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000003', 'STAFF', true),
  ('40000000-0000-4000-8000-000000000204', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000004', 'STAFF', true),
  ('40000000-0000-4000-8000-000000000205', '40000000-0000-4000-8000-000000000102', '40000000-0000-4000-8000-000000000005', 'STAFF', true);

insert into public.restaurant_tables (id, restaurant_id, label, qr_token)
values
  ('40000000-0000-4000-8000-000000000301', '40000000-0000-4000-8000-000000000101', 'Status A', 'status-a-table'),
  ('40000000-0000-4000-8000-000000000302', '40000000-0000-4000-8000-000000000102', 'Status B', 'status-b-table');

insert into public.orders (id, restaurant_id, table_id, status, subtotal_amount, tax_amount, total_amount)
values
  ('40000000-0000-4000-8000-000000000501', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000301', 'NEW', 10, 0, 10),
  ('40000000-0000-4000-8000-000000000502', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000301', 'NEW', 20, 0, 20),
  ('40000000-0000-4000-8000-000000000503', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000301', 'NEW', 30, 0, 30),
  ('40000000-0000-4000-8000-000000000504', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000301', 'NEW', 40, 0, 40),
  ('40000000-0000-4000-8000-000000000505', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000301', 'NEW', 50, 0, 50),
  ('40000000-0000-4000-8000-000000000506', '40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000301', 'NEW', 60, 0, 60),
  ('40000000-0000-4000-8000-000000000508', '40000000-0000-4000-8000-000000000102', '40000000-0000-4000-8000-000000000302', 'NEW', 80, 0, 80);

select ok(to_regprocedure('public.transition_order_status(uuid,public.order_status,public.order_status,text)') is not null, 'the protected order transition RPC exists');
select ok(
  not has_function_privilege('public', 'public.transition_order_status(uuid,public.order_status,public.order_status,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.transition_order_status(uuid,public.order_status,public.order_status,text)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.transition_order_status(uuid,public.order_status,public.order_status,text)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.transition_order_status(uuid,public.order_status,public.order_status,text)', 'EXECUTE'),
  'the transition RPC is executable only by authenticated callers'
);
select ok(
  exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name = 'cancelled_at')
  and exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name = 'cancelled_by')
  and exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'orders' and column_name = 'cancellation_reason'),
  'orders stores cancellation timestamp, actor, and reason'
);
select ok(
  exists (
    select 1
    from pg_constraint
    where conrelid = 'public.orders'::regclass
      and conname = 'orders_cancellation_metadata_check'
  ),
  'cancellation metadata has a database consistency constraint'
);
select ok(not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'orders' and policyname = 'orders_member_status_update'), 'the direct order status update policy is removed');
select ok(not has_table_privilege('authenticated', 'public.orders', 'UPDATE') and not has_column_privilege('authenticated', 'public.orders', 'status', 'UPDATE'), 'authenticated callers have no direct order UPDATE privilege');

set local role anon;
select throws_ok(
  $$select * from public.transition_order_status(
    '40000000-0000-4000-8000-000000000501',
    'NEW'::public.order_status,
    'PREPARING'::public.order_status,
    null
  )$$,
  '42501',
  null,
  'anonymous callers cannot execute the protected transition RPC'
);

reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub', '40000000-0000-4000-8000-000000000003', true);

select ok(
  (select status::text from public.transition_order_status('40000000-0000-4000-8000-000000000501', 'NEW', 'PREPARING', null)) = 'PREPARING',
  'STAFF can advance NEW to PREPARING with its default permission'
);
select ok(
  (select status::text from public.transition_order_status('40000000-0000-4000-8000-000000000501', 'PREPARING', 'READY', null)) = 'READY',
  'STAFF can advance PREPARING to READY with its default permission'
);
select ok(
  (select status::text from public.transition_order_status('40000000-0000-4000-8000-000000000501', 'READY', 'SERVED', null)) = 'SERVED',
  'STAFF can advance READY to SERVED with its default permission'
);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000501', 'SERVED', 'PREPARING', null)$$,
  'P0004',
  'That order status transition is not allowed',
  'SERVED is terminal for normal transitions'
);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000504', 'NEW', 'CANCELLED', 'Staff cancellation')$$,
  'P0006',
  'You do not have permission to cancel orders',
  'STAFF cannot cancel by default'
);

select set_config('request.jwt.claim.sub', '40000000-0000-4000-8000-000000000002', true);
select ok(
  (select status::text from public.transition_order_status('40000000-0000-4000-8000-000000000502', 'NEW', 'CANCELLED', 'Customer requested cancellation')) = 'CANCELLED',
  'MANAGER can cancel by default'
);
reset role;
select ok(
  (select cancelled_by = '40000000-0000-4000-8000-000000000002'::uuid
    and cancelled_at is not null
    and cancellation_reason = 'Customer requested cancellation'
   from public.orders
   where id = '40000000-0000-4000-8000-000000000502'),
  'manager cancellation records actor, timestamp, and reason'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', '40000000-0000-4000-8000-000000000001', true);
select ok(
  (select status::text from public.transition_order_status('40000000-0000-4000-8000-000000000503', 'NEW', 'CANCELLED', 'Owner cancellation')) = 'CANCELLED',
  'OWNER can cancel by default'
);

select set_config('request.jwt.claim.sub', '40000000-0000-4000-8000-000000000004', true);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000504', 'NEW', 'CANCELLED', 'Override cancellation')$$,
  'P0006',
  'You do not have permission to cancel orders',
  'the override STAFF member is denied before its ALLOW override exists'
);

reset role;
insert into public.restaurant_member_permission_overrides
  (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values
  ('40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000204', 'orders.cancel', 'ALLOW', '40000000-0000-4000-8000-000000000201', 'Temporary cancellation authority');
select ok(
  exists (
    select 1
    from public.restaurant_member_permission_overrides
    where membership_id = '40000000-0000-4000-8000-000000000204'
      and permission_key = 'orders.cancel'
      and effect = 'ALLOW'
  ),
  'a valid orders.cancel ALLOW override is stored'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', '40000000-0000-4000-8000-000000000004', true);
select ok(
  (select status::text from public.transition_order_status('40000000-0000-4000-8000-000000000504', 'NEW', 'CANCELLED', 'Override cancellation')) = 'CANCELLED',
  'STAFF can cancel when a valid orders.cancel override grants permission'
);

reset role;
insert into public.restaurant_member_permission_overrides
  (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values
  ('40000000-0000-4000-8000-000000000101', '40000000-0000-4000-8000-000000000202', 'orders.cancel', 'DENY', '40000000-0000-4000-8000-000000000201', 'Remove manager cancellation authority');
select ok(
  exists (
    select 1
    from public.restaurant_member_permission_overrides
    where membership_id = '40000000-0000-4000-8000-000000000202'
      and permission_key = 'orders.cancel'
      and effect = 'DENY'
  ),
  'a manager DENY override is stored'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', '40000000-0000-4000-8000-000000000002', true);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000505', 'NEW', 'CANCELLED', 'Denied cancellation')$$,
  'P0006',
  'You do not have permission to cancel orders',
  'a DENY override removes manager cancellation authority'
);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000506', 'NEW', 'CANCELLED', null)$$,
  'P0005',
  'A cancellation reason is required',
  'cancellation without a reason is rejected'
);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000506', 'NEW', 'CANCELLED', '   ')$$,
  'P0005',
  'A cancellation reason is required',
  'whitespace-only cancellation reasons are rejected'
);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000506', 'NEW', 'READY', null)$$,
  'P0004',
  'That order status transition is not allowed',
  'skipped NEW to READY transitions are rejected'
);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000506', 'PREPARING', 'READY', null)$$,
  'P0003',
  'The order status changed before this request was applied',
  'stale expected statuses are rejected'
);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000506', 'NEW', 'PREPARING', 'Not a cancellation')$$,
  'P0004',
  'Cancellation reason is only valid when cancelling an order',
  'normal advancement cannot modify cancellation metadata'
);

select set_config('request.jwt.claim.sub', '40000000-0000-4000-8000-000000000001', true);
select throws_ok(
  $$select * from public.transition_order_status('40000000-0000-4000-8000-000000000508', 'NEW', 'PREPARING', null)$$,
  'P0002',
  'Order not found or not accessible',
  'a caller cannot mutate another restaurant order through the RPC'
);
reset role;
select ok(
  (select status = 'NEW' from public.orders where id = '40000000-0000-4000-8000-000000000508'),
  'the cross-tenant order remains unchanged'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', '40000000-0000-4000-8000-000000000003', true);
select throws_ok(
  $$update public.orders set status = 'PREPARING' where id = '40000000-0000-4000-8000-000000000506'$$,
  '42501',
  null,
  'authenticated callers cannot bypass authorization with a direct status update'
);
select throws_ok(
  $$update public.orders set status = 'PREPARING' where id = '40000000-0000-4000-8000-000000000508'$$,
  '42501',
  null,
  'authenticated callers cannot directly update another tenant order'
);

reset role;
select throws_ok(
  $$update public.orders
    set cancellation_reason = 'Changed after cancellation'
    where id = '40000000-0000-4000-8000-000000000502'$$,
  'P0001',
  'Cancellation metadata may only change when cancelling an order',
  'cancellation metadata cannot be changed after cancellation'
);
select throws_ok(
  $$update public.orders
    set status = 'PREPARING', total_amount = 999
    where id = '40000000-0000-4000-8000-000000000506'$$,
  'P0001',
  'Only an order status may be changed',
  'normal status advancement cannot modify unrelated order fields'
);
select throws_ok(
  $$update public.orders
    set status = 'READY'
    where id = '40000000-0000-4000-8000-000000000506'$$,
  'P0001',
  'Invalid order status transition',
  'the status trigger backstops skipped transitions'
);

select ok(
  to_regprocedure('public.get_public_menu(text,text)') is not null
  and to_regprocedure('public.create_order(text,text,jsonb,text,text)') is not null,
  'existing QR/public-menu and idempotent order-creation RPCs remain installed'
);

select * from finish();

rollback;
