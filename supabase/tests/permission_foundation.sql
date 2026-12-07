-- RBAC Phase 1 permission-foundation coverage.
--
-- Fixtures are transactional and roll back at the end. Direct fixture writes
-- happen as the database test role; authenticated assertions use the same JWT
-- claim pattern as the existing RLS tests.

begin;

create extension if not exists pgtap;

select plan(70);

insert into auth.users (id, aud, role, email)
values
  ('50000000-0000-4000-8000-000000000001', 'authenticated', 'authenticated', 'permission-owner@example.test'),
  ('50000000-0000-4000-8000-000000000002', 'authenticated', 'authenticated', 'permission-manager@example.test'),
  ('50000000-0000-4000-8000-000000000003', 'authenticated', 'authenticated', 'permission-staff@example.test'),
  ('50000000-0000-4000-8000-000000000004', 'authenticated', 'authenticated', 'permission-inactive@example.test'),
  ('50000000-0000-4000-8000-000000000005', 'authenticated', 'authenticated', 'permission-second-tenant@example.test'),
  ('50000000-0000-4000-8000-000000000006', 'authenticated', 'authenticated', 'permission-outsider@example.test'),
  ('50000000-0000-4000-8000-000000000007', 'authenticated', 'authenticated', 'permission-multi-tenant@example.test');

insert into public.restaurants (id, name, slug, currency, is_active)
values
  ('50000000-0000-4000-8000-000000000101', 'Permission Tenant A', 'permission-tenant-a', 'INR', true),
  ('50000000-0000-4000-8000-000000000102', 'Permission Tenant B', 'permission-tenant-b', 'USD', true),
  ('50000000-0000-4000-8000-000000000103', 'Permission Tenant Inactive', 'permission-tenant-inactive', 'EUR', false);

insert into public.restaurant_members (id, restaurant_id, user_id, role, is_active)
values
  ('50000000-0000-4000-8000-000000000201', '50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000001', 'OWNER', true),
  ('50000000-0000-4000-8000-000000000202', '50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000002', 'MANAGER', true),
  ('50000000-0000-4000-8000-000000000203', '50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000003', 'STAFF', true),
  ('50000000-0000-4000-8000-000000000204', '50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000004', 'STAFF', false),
  ('50000000-0000-4000-8000-000000000205', '50000000-0000-4000-8000-000000000102', '50000000-0000-4000-8000-000000000005', 'MANAGER', true),
  ('50000000-0000-4000-8000-000000000206', '50000000-0000-4000-8000-000000000103', '50000000-0000-4000-8000-000000000005', 'STAFF', true),
  ('50000000-0000-4000-8000-000000000207', '50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000007', 'STAFF', true),
  ('50000000-0000-4000-8000-000000000208', '50000000-0000-4000-8000-000000000102', '50000000-0000-4000-8000-000000000007', 'STAFF', true);

select ok(to_regclass('public.permission_catalog') is not null, 'permission catalogue table exists');
select ok(to_regclass('public.role_permissions') is not null, 'role default mapping table exists');
select ok(to_regclass('public.permission_dependencies') is not null, 'permission dependency table exists');
select ok(to_regclass('public.restaurant_member_permission_overrides') is not null, 'permission override table exists');
select ok(
  (select is_nullable = 'NO' from information_schema.columns where table_schema = 'public' and table_name = 'restaurant_members' and column_name = 'is_active')
  and (select column_default like '%true%' from information_schema.columns where table_schema = 'public' and table_name = 'restaurant_members' and column_name = 'is_active'),
  'restaurant_members.is_active is required and defaults active'
);
select ok(
  exists (
    select 1
    from pg_constraint as c
    join pg_class as rel on rel.oid = c.conrelid
    join pg_namespace as n on n.oid = rel.relnamespace
    where n.nspname = 'public'
      and rel.relname = 'restaurant_member_permission_overrides'
       and c.conname = 'restaurant_member_permission_overrides_effective_excl'
   )
   and exists (
     select 1
     from pg_attrdef as d
     join pg_attribute as a
       on a.attrelid = d.adrelid
      and a.attnum = d.adnum
     where d.adrelid = 'public.restaurant_member_permission_overrides'::regclass
       and a.attname = 'effective_window'
       and pg_get_expr(d.adbin, d.adrelid) ilike '%expires_at%'
       and pg_get_expr(d.adbin, d.adrelid) ilike '%revoked_at%'
       and pg_get_expr(d.adbin, d.adrelid) ilike '%least%'
   ),
   'effective permission override windows use both expiry and revocation boundaries'
);
select ok(to_regprocedure('public.get_effective_permissions(uuid)') is not null, 'effective permission resolver exists');
select ok(to_regprocedure('public.has_effective_permission(uuid,text)') is not null, 'single permission evaluator exists');
select ok(to_regprocedure('public.resolve_staff_context(uuid)') is not null, 'staff context resolver exists');
select ok(to_regprocedure('public.is_active_restaurant_member(uuid)') is not null, 'active membership helper exists');
select ok(
  not has_function_privilege('public', 'public.get_effective_permissions(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.get_effective_permissions(uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.get_effective_permissions(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.get_effective_permissions(uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.has_effective_permission(uuid,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.has_effective_permission(uuid,text)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.has_effective_permission(uuid,text)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.has_effective_permission(uuid,text)', 'EXECUTE')
  and not has_function_privilege('public', 'public.is_active_restaurant_member(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.is_active_restaurant_member(uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.is_active_restaurant_member(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.is_active_restaurant_member(uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.is_restaurant_member(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.is_restaurant_member(uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.is_restaurant_member(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.is_restaurant_member(uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.is_restaurant_manager(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.is_restaurant_manager(uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.is_restaurant_manager(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.is_restaurant_manager(uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.is_restaurant_owner(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.is_restaurant_owner(uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.is_restaurant_owner(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.is_restaurant_owner(uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.resolve_staff_context(uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.resolve_staff_context(uuid)', 'EXECUTE')
  and has_function_privilege('authenticated', 'public.resolve_staff_context(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.resolve_staff_context(uuid)', 'EXECUTE'),
  'permission RPCs are executable only by authenticated callers'
);
select ok(
  not has_function_privilege('public', 'public.validate_permission_override()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.validate_permission_override()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.validate_permission_override()', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.validate_permission_override()', 'EXECUTE'),
  'override validation trigger function is not directly callable by client or service roles'
);
select ok(
  not has_function_privilege('public', 'public.validate_operational_role_permission()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.validate_operational_role_permission()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.validate_operational_role_permission()', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.validate_operational_role_permission()', 'EXECUTE')
  and not has_function_privilege('public', 'public.validate_operational_permission_dependency()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.validate_operational_permission_dependency()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.validate_operational_permission_dependency()', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.validate_operational_permission_dependency()', 'EXECUTE'),
  'role and dependency validation trigger functions are not directly callable by client or service roles'
);
select is((select count(*)::integer from public.permission_catalog where is_operational), 12, 'catalogue has exactly twelve operational permissions');
select is((select count(*)::integer from public.permission_catalog where not is_operational), 6, 'catalogue has exactly six reserved permissions');
select is(
  (select array_agg(permission_key order by permission_key) from public.permission_catalog where is_operational),
  array['audit.view', 'menu.manage', 'menu.price.manage', 'menu.view', 'orders.cancel', 'orders.status.advance', 'orders.view', 'qr.manage', 'staff.deactivate', 'staff.invite', 'staff.view', 'tables.manage']::text[],
  'operational catalogue keys are finite and exact'
);
select is((select count(*)::integer from public.role_permissions where role = 'OWNER'), 12, 'OWNER has all operational defaults');
select is((select count(*)::integer from public.role_permissions where role = 'MANAGER'), 12, 'MANAGER has exactly the operational defaults');
select is(
  (select array_agg(permission_key order by permission_key) from public.role_permissions where role = 'STAFF'),
  array['orders.status.advance', 'orders.view']::text[],
  'STAFF has exactly the two specified defaults'
);
select is((select count(*)::integer from public.permission_dependencies), 7, 'all required permission dependencies are seeded');

set local role authenticated;
select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000001', true);
select throws_ok(
  $$select permission_key from public.permission_catalog limit 1$$,
  '42501',
  null,
  'authenticated callers cannot read the permission catalogue directly'
);
select throws_ok(
  $$select role, permission_key from public.role_permissions limit 1$$,
  '42501',
  null,
  'authenticated callers cannot read role defaults directly'
);
select throws_ok(
  $$select permission_key, required_permission_key from public.permission_dependencies limit 1$$,
  '42501',
  null,
  'authenticated callers cannot read permission dependencies directly'
);
select throws_ok(
  $$select id from public.restaurant_member_permission_overrides limit 1$$,
  '42501',
  null,
  'authenticated callers cannot read permission overrides directly'
);
select throws_ok(
  $$insert into public.permission_catalog (permission_key, is_operational, description)
    values ('client.injected', true, 'Client write attempt')$$,
  '42501',
  null,
  'authenticated callers cannot alter the permission catalogue'
);
select throws_ok(
  $$insert into public.role_permissions (role, permission_key)
    values ('STAFF', 'orders.cancel')$$,
  '42501',
  null,
  'authenticated callers cannot alter role defaults'
);
select throws_ok(
  $$insert into public.permission_dependencies (permission_key, required_permission_key)
    values ('orders.cancel', 'orders.view')$$,
  '42501',
  null,
  'authenticated callers cannot alter permission dependencies'
);
select throws_ok(
  $$insert into public.restaurant_member_permission_overrides
    (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
    values (
      '50000000-0000-4000-8000-000000000101',
      '50000000-0000-4000-8000-000000000203',
      'menu.view',
      'ALLOW',
      '50000000-0000-4000-8000-000000000202',
      'Client write attempt'
    )$$,
  '42501',
  null,
  'authenticated callers cannot alter permission overrides directly'
);

reset role;
set local role anon;
select throws_ok(
  $$select * from public.get_effective_permissions('50000000-0000-4000-8000-000000000101')$$,
  '42501',
  null,
  'anonymous callers cannot invoke the effective permission resolver'
);
select throws_ok(
  $$select public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'orders.view')$$,
  '42501',
  null,
  'anonymous callers cannot invoke the single permission evaluator'
);
select throws_ok(
  $$select * from public.resolve_staff_context('50000000-0000-4000-8000-000000000101')$$,
  '42501',
  null,
  'anonymous callers cannot invoke the staff context resolver'
);

reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub', '', true);
select ok(
  (select resolution_status = 'unauthenticated' and membership_id is null from public.resolve_staff_context(null))
  and (select count(*)::integer from public.get_effective_permissions('50000000-0000-4000-8000-000000000101')) = 0
  and not public.is_active_restaurant_member('50000000-0000-4000-8000-000000000101'),
  'an authenticated database role without a JWT identity fails closed'
);

reset role;
set local role authenticated;
select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000001', true);
select ok(
  (select array_agg(permission_key order by permission_key) from public.get_effective_permissions('50000000-0000-4000-8000-000000000101')) =
    array['audit.view', 'menu.manage', 'menu.price.manage', 'menu.view', 'orders.cancel', 'orders.status.advance', 'orders.view', 'qr.manage', 'staff.deactivate', 'staff.invite', 'staff.view', 'tables.manage']::text[]
  and public.is_restaurant_member('50000000-0000-4000-8000-000000000101')
  and public.is_restaurant_manager('50000000-0000-4000-8000-000000000101')
  and public.is_restaurant_owner('50000000-0000-4000-8000-000000000101'),
  'OWNER receives all initial operational permissions and passes all membership helpers'
);
select ok(
  (select resolution_status = 'ok' and membership_id = '50000000-0000-4000-8000-000000000201' and role = 'OWNER' from public.resolve_staff_context('50000000-0000-4000-8000-000000000101')),
  'OWNER context resolves to the authenticated membership'
);

select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000002', true);
select ok(
  (select array_agg(permission_key order by permission_key) from public.get_effective_permissions('50000000-0000-4000-8000-000000000101')) =
    array['audit.view', 'menu.manage', 'menu.price.manage', 'menu.view', 'orders.cancel', 'orders.status.advance', 'orders.view', 'qr.manage', 'staff.deactivate', 'staff.invite', 'staff.view', 'tables.manage']::text[]
  and public.is_restaurant_member('50000000-0000-4000-8000-000000000101')
  and public.is_restaurant_manager('50000000-0000-4000-8000-000000000101')
  and not public.is_restaurant_owner('50000000-0000-4000-8000-000000000101'),
  'MANAGER receives exactly the specified defaults and passes only member/manager checks'
);

select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000003', true);
select ok(
  (select array_agg(permission_key order by permission_key) from public.get_effective_permissions('50000000-0000-4000-8000-000000000101')) =
    array['orders.status.advance', 'orders.view']::text[]
  and public.is_restaurant_member('50000000-0000-4000-8000-000000000101')
  and not public.is_restaurant_manager('50000000-0000-4000-8000-000000000101')
  and not public.is_restaurant_owner('50000000-0000-4000-8000-000000000101'),
  'STAFF receives exactly the specified defaults and passes only member checks'
);
select ok(public.is_active_restaurant_member('50000000-0000-4000-8000-000000000101'), 'active membership helper accepts an active member');

select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000004', true);
select is((select count(*)::integer from public.get_effective_permissions('50000000-0000-4000-8000-000000000101')), 0, 'inactive membership receives no permissions');
select ok(not public.is_active_restaurant_member('50000000-0000-4000-8000-000000000101'), 'inactive membership fails active membership validation');
select is((select resolution_status from public.resolve_staff_context('50000000-0000-4000-8000-000000000101')), 'inactive', 'inactive membership context fails safely');

select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000005', true);
select is((select count(*)::integer from public.get_effective_permissions('50000000-0000-4000-8000-000000000103')), 0, 'inactive restaurant receives no permissions');
select is((select resolution_status from public.resolve_staff_context('50000000-0000-4000-8000-000000000103')), 'inactive', 'inactive restaurant context fails safely');

select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000002', true);
select is((select count(*)::integer from public.get_effective_permissions('50000000-0000-4000-8000-000000000102')), 0, 'a member cannot use another restaurant membership to gain permissions');
select ok(
  not public.has_effective_permission('50000000-0000-4000-8000-000000000102', 'orders.view'),
  'a member cannot use another restaurant identifier with the single permission evaluator'
);
select is((select resolution_status from public.resolve_staff_context('50000000-0000-4000-8000-000000000102')), 'unassigned', 'cross-tenant staff context fails closed');

select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000006', true);
select is((select resolution_status from public.resolve_staff_context('50000000-0000-4000-8000-000000000101')), 'unassigned', 'unauthorized user cannot resolve another users staff context');
select is((select membership_id from public.resolve_staff_context('50000000-0000-4000-8000-000000000101')), null::uuid, 'unauthorized context does not disclose a membership id');

select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000007', true);
select is((select resolution_status from public.resolve_staff_context(null)), 'ambiguous', 'multiple active memberships never select the first restaurant');
select is((select resolution_status from public.resolve_staff_context('50000000-0000-4000-8000-000000000101')), 'ok', 'explicit restaurant context resolves an otherwise ambiguous user');

reset role;
select throws_ok(
  $$insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
    values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000204', 'menu.view', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Inactive target attempt')$$,
  'P0001',
  'Permission overrides can target only active MANAGER or STAFF memberships',
  'inactive memberships cannot receive override records'
);
select throws_ok(
  $$insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
    values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000201', 'orders.cancel', 'DENY', '50000000-0000-4000-8000-000000000202', 'Owner override must not apply')$$,
  'P0001',
  'Permission overrides can target only active MANAGER or STAFF memberships',
  'owner overrides cannot alter owner defaults'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000001', true);
select ok(
  public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'orders.cancel'),
  'OWNER permission remains effective after an owner override attempt'
);

reset role;
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'menu.view', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Temporary menu visibility');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'orders.view', 'DENY', '50000000-0000-4000-8000-000000000202', 'Remove order visibility');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, created_at, expires_at, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'tables.manage', 'ALLOW', '50000000-0000-4000-8000-000000000202', now() - interval '2 days', now() - interval '1 day', 'Expired table access');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, created_at, revoked_at, revoked_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'qr.manage', 'ALLOW', '50000000-0000-4000-8000-000000000202', now() - interval '2 days', now() - interval '1 day', '50000000-0000-4000-8000-000000000202', 'Revoked QR access');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'menu.price.manage', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Price access without dependencies');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'staff.invite', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Invite access without staff view');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, created_at, revoked_at, revoked_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'audit.view', 'ALLOW', '50000000-0000-4000-8000-000000000202', now() - interval '2 days', now() - interval '1 day', '50000000-0000-4000-8000-000000000202', 'Historical revoked access');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, created_at, expires_at, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'staff.view', 'ALLOW', '50000000-0000-4000-8000-000000000202', now() - interval '2 days', now() - interval '1 day', 'Historical expired access');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'tables.manage', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Replacement after expiry');
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'qr.manage', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Replacement after revocation');

select throws_ok(
  $$insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
    values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'permissions.manage', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Reserved permission attempt')$$,
  'P0001',
  'Permission is not grantable in Phase 1',
  'reserved permissions cannot be granted'
);
select throws_ok(
  $$insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
    values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'staff.invite', 'DENY', '50000000-0000-4000-8000-000000000202', 'Duplicate effective override')$$,
  '23P01',
  null,
  'simultaneously effective duplicate overrides are rejected'
);
select throws_ok(
  $$insert into public.restaurant_member_permission_overrides
    (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, revoked_at, revoked_by_membership_id, reason)
    values (
      '50000000-0000-4000-8000-000000000101',
      '50000000-0000-4000-8000-000000000203',
      'audit.view',
      'ALLOW',
      '50000000-0000-4000-8000-000000000202',
      now() + interval '1 hour',
      '50000000-0000-4000-8000-000000000202',
      'Future revocation attempt'
    )$$,
  'P0001',
  'revoked_at cannot be in the future',
  'future revocations are rejected so effective ranges and resolver semantics agree'
);
select throws_ok(
  $$insert into public.restaurant_member_permission_overrides
    (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
    values (
      '50000000-0000-4000-8000-000000000101',
      '50000000-0000-4000-8000-000000000203',
      'menu.view',
      'ALLOW',
      '50000000-0000-4000-8000-000000000202',
      '   '
    )$$,
  '23514',
  null,
  'whitespace-only override reasons are rejected'
);
select throws_ok(
  $$insert into public.restaurant_member_permission_overrides
    (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
    values (
      '50000000-0000-4000-8000-000000000101',
      '50000000-0000-4000-8000-000000000205',
      'menu.view',
      'ALLOW',
      '50000000-0000-4000-8000-000000000202',
      'Cross-tenant target attempt'
    )$$,
  'P0001',
  'Permission overrides can target only active MANAGER or STAFF memberships',
  'cross-restaurant membership associations are rejected'
);

update public.restaurant_member_permission_overrides
set revoked_at = current_timestamp,
    revoked_by_membership_id = '50000000-0000-4000-8000-000000000202'
where restaurant_id = '50000000-0000-4000-8000-000000000101'
  and membership_id = '50000000-0000-4000-8000-000000000203'
  and permission_key = 'tables.manage'
  and revoked_at is null
  and (expires_at is null or expires_at > current_timestamp);

insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'tables.manage', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Immediate replacement after revocation update');
select ok(
  (select count(*) from public.restaurant_member_permission_overrides where membership_id = '50000000-0000-4000-8000-000000000203' and permission_key = 'tables.manage' and revoked_at is not null) = 1
  and (select count(*) from public.restaurant_member_permission_overrides where membership_id = '50000000-0000-4000-8000-000000000203' and permission_key = 'tables.manage' and revoked_at is null and expires_at is null) = 1,
  'revoking an active override permits an immediate replacement'
);

insert into public.restaurant_member_permission_overrides
  (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, created_at, revoked_at, revoked_by_membership_id, reason)
values (
  '50000000-0000-4000-8000-000000000101',
  '50000000-0000-4000-8000-000000000203',
  'orders.cancel',
  'ALLOW',
  '50000000-0000-4000-8000-000000000202',
  current_timestamp,
  current_timestamp,
  '50000000-0000-4000-8000-000000000202',
  'Zero-length revocation boundary'
);
insert into public.restaurant_member_permission_overrides
  (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values (
  '50000000-0000-4000-8000-000000000101',
  '50000000-0000-4000-8000-000000000203',
  'orders.cancel',
  'ALLOW',
  '50000000-0000-4000-8000-000000000202',
  'Replacement after zero-length revocation'
);
select ok(
  (select count(*) from public.restaurant_member_permission_overrides where membership_id = '50000000-0000-4000-8000-000000000203' and permission_key = 'orders.cancel' and revoked_at = created_at) = 1
  and (select count(*) from public.restaurant_member_permission_overrides where membership_id = '50000000-0000-4000-8000-000000000203' and permission_key = 'orders.cancel' and revoked_at is null and expires_at is null) = 1,
  'a revocation at its creation timestamp creates an empty window and permits replacement'
);

set local role authenticated;
select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000003', true);
select ok(public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'menu.view'), 'a valid ALLOW override grants an eligible missing permission');
select ok(not public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'orders.view'), 'a valid DENY override removes a role default');
select ok(not public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'orders.status.advance'), 'orders.status.advance dependency requires orders.view');
select ok(public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'tables.manage'), 'a replacement can be created after an earlier override expires');
select ok(public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'qr.manage'), 'a replacement can be created immediately after revocation');
select ok(not public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'audit.view'), 'revoked overrides are ignored');
select ok(not public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'staff.view'), 'expired overrides are ignored');
select ok(not public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'menu.price.manage'), 'menu.price.manage requires both menu dependencies');
select ok(not public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'permissions.manage'), 'reserved permissions are never effective');

reset role;
insert into public.restaurant_member_permission_overrides (restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason)
values ('50000000-0000-4000-8000-000000000101', '50000000-0000-4000-8000-000000000203', 'menu.manage', 'ALLOW', '50000000-0000-4000-8000-000000000202', 'Complete menu access dependencies');

set local role authenticated;
select set_config('request.jwt.claim.sub', '50000000-0000-4000-8000-000000000003', true);
select ok(public.has_effective_permission('50000000-0000-4000-8000-000000000101', 'menu.price.manage'), 'permission dependencies become effective when all prerequisites are granted');
select ok(
  to_regprocedure('public.get_public_menu(text,text)') is not null
  and to_regprocedure('public.create_order(text,text,jsonb,text,text)') is not null,
  'existing QR/public-menu and five-argument order RPCs remain installed'
);

select * from finish();

rollback;
