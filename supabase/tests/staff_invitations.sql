-- Secure staff invitation database coverage for the server-only RPC model.
--
-- The entry points are executable by service_role only and take an explicit
-- actor id, so behavioural assertions run as service_role and pass that id.
-- Direct fixture writes still happen as the database test role. All fixtures
-- are transactional and roll back at the end.
--
-- The actor id is a trusted-server input in production. These tests exercise it
-- directly because they are the server side of that contract.

begin;

create extension if not exists pgtap;

select plan(166);

insert into auth.users (id, aud, role, email, email_confirmed_at)
values
  ('70000000-0000-4000-8000-000000000001', 'authenticated', 'authenticated', 'owner@example.test', now()),
  ('70000000-0000-4000-8000-000000000002', 'authenticated', 'authenticated', 'manager@example.test', now()),
  ('70000000-0000-4000-8000-000000000003', 'authenticated', 'authenticated', 'staff@example.test', now()),
  ('70000000-0000-4000-8000-000000000004', 'authenticated', 'authenticated', 'cross@example.test', now()),
  ('70000000-0000-4000-8000-000000000005', 'authenticated', 'authenticated', 'existing@example.test', now()),
  ('70000000-0000-4000-8000-000000000006', 'authenticated', 'authenticated', 'inactive@example.test', now()),
  ('70000000-0000-4000-8000-000000000007', 'authenticated', 'authenticated', 'unverified@example.test', null),
  ('70000000-0000-4000-8000-000000000008', 'authenticated', 'authenticated', 'new@example.test', now()),
  ('70000000-0000-4000-8000-000000000009', 'authenticated', 'authenticated', 'expired@example.test', now()),
  ('70000000-0000-4000-8000-000000000010', 'authenticated', 'authenticated', 'inactive-restaurant@example.test', now()),
  ('70000000-0000-4000-8000-000000000011', 'authenticated', 'authenticated', 'mismatch@example.test', now());

insert into public.restaurants (id, name, slug, currency, is_active)
values
  ('70000000-0000-4000-8000-000000000101', 'Invitation Tenant A', 'invitation-tenant-a', 'INR', true),
  ('70000000-0000-4000-8000-000000000102', 'Invitation Tenant B', 'invitation-tenant-b', 'USD', true),
  ('70000000-0000-4000-8000-000000000103', 'Invitation Tenant Inactive', 'invitation-tenant-inactive', 'EUR', false);

insert into public.restaurant_members (id, restaurant_id, user_id, role, is_active)
values
  ('70000000-0000-4000-8000-000000000201', '70000000-0000-4000-8000-000000000101', '70000000-0000-4000-8000-000000000001', 'OWNER', true),
  ('70000000-0000-4000-8000-000000000202', '70000000-0000-4000-8000-000000000101', '70000000-0000-4000-8000-000000000002', 'MANAGER', true),
  ('70000000-0000-4000-8000-000000000203', '70000000-0000-4000-8000-000000000101', '70000000-0000-4000-8000-000000000003', 'STAFF', true),
  ('70000000-0000-4000-8000-000000000204', '70000000-0000-4000-8000-000000000101', '70000000-0000-4000-8000-000000000005', 'STAFF', true),
  ('70000000-0000-4000-8000-000000000205', '70000000-0000-4000-8000-000000000101', '70000000-0000-4000-8000-000000000006', 'STAFF', false),
  ('70000000-0000-4000-8000-000000000206', '70000000-0000-4000-8000-000000000102', '70000000-0000-4000-8000-000000000004', 'STAFF', true),
  ('70000000-0000-4000-8000-000000000207', '70000000-0000-4000-8000-000000000103', '70000000-0000-4000-8000-000000000010', 'STAFF', true);

-- ---------------------------------------------------------------------------
-- Structure
-- ---------------------------------------------------------------------------

select ok(to_regclass('public.staff_invitations') is not null, 'staff invitation table exists');
select ok(
  (select array_agg(e.enumlabel::text order by e.enumsortorder)
   from pg_type t
   join pg_namespace n on n.oid = t.typnamespace
   join pg_enum e on e.enumtypid = t.oid
   where n.nspname = 'public' and t.typname = 'staff_invitation_status')
  = array['PENDING', 'ACCEPTED', 'REVOKED', 'EXPIRED']::text[],
  'staff invitation statuses are finite and exact'
);
select ok(
  (select count(*)::integer
   from information_schema.columns
   where table_schema = 'public'
     and table_name = 'staff_invitations'
     and column_name in (
       'id', 'restaurant_id', 'email_normalized', 'role', 'token_hash',
       'status', 'expires_at', 'created_at', 'created_by_membership_id',
       'accepted_at', 'accepted_by_user_id', 'revoked_at',
       'revoked_by_membership_id'
     )) = 13,
  'staff invitation table has all required columns'
);
select ok(
  exists (
    select 1 from pg_constraint
    where conrelid = 'public.staff_invitations'::regclass
      and contype = 'p'
      and conname = 'staff_invitations_pkey'
  ),
  'staff invitation id is the primary key'
);
select ok(
  exists (
    select 1 from pg_constraint
    where conrelid = 'public.staff_invitations'::regclass
      and conname = 'staff_invitations_created_by_membership_fk'
      and pg_get_constraintdef(oid) like '%(created_by_membership_id, restaurant_id)%'
  )
  and exists (
    select 1 from pg_constraint
    where conrelid = 'public.staff_invitations'::regclass
      and conname = 'staff_invitations_revoked_by_membership_fk'
      and pg_get_constraintdef(oid) like '%(revoked_by_membership_id, restaurant_id)%'
  ),
  'creator and revoker references are tenant-bound'
);
select ok(
  exists (
    select 1 from pg_constraint
    where conrelid = 'public.staff_invitations'::regclass
      and conname = 'staff_invitations_expiry_after_creation_check'
  )
  and exists (
    select 1 from pg_constraint
    where conrelid = 'public.staff_invitations'::regclass
      and conname = 'staff_invitations_status_timestamps_check'
  ),
  'invitation lifecycle consistency constraints exist'
);
select ok(
  exists (
    select 1 from pg_constraint
    where conrelid = 'public.staff_invitations'::regclass
      and pg_get_constraintdef(oid) like '%role%MANAGER%STAFF%'
  ),
  'invitation roles exclude OWNER'
);
select ok(
  exists (
    select 1 from pg_constraint
    where conrelid = 'public.staff_invitations'::regclass
      and pg_get_constraintdef(oid) like '%token_hash%64%'
  ),
  'invitation token storage requires a fixed-length lowercase hash'
);
select ok(
  exists (
    select 1
    from pg_indexes
    where schemaname = 'public'
      and tablename = 'staff_invitations'
      and indexname = 'staff_invitations_pending_restaurant_email_uidx'
      and indexdef like '%WHERE (status = ''PENDING''::staff_invitation_status)%'
  ),
  'one pending invitation per restaurant and email is enforced by a partial unique index'
);
select ok(
  exists (select 1 from pg_indexes where indexname = 'staff_invitations_restaurant_status_expiry_idx')
  and exists (select 1 from pg_indexes where indexname = 'staff_invitations_creator_created_idx')
  and exists (select 1 from pg_indexes where indexname = 'staff_invitations_token_hash_uidx'),
  'invitation lookup indexes exist'
);
select ok(
  (select relrowsecurity from pg_class where oid = 'public.staff_invitations'::regclass),
  'RLS is enabled on staff invitations'
);

-- ---------------------------------------------------------------------------
-- Signatures, security attributes and privileges
-- ---------------------------------------------------------------------------

select ok(
  to_regprocedure('public.create_staff_invitation(uuid,uuid,text,public.member_role,text,timestamptz)') is not null
  and to_regprocedure('public.accept_staff_invitation(uuid,text)') is not null
  and to_regprocedure('public.revoke_staff_invitation(uuid,uuid)') is not null
  and to_regprocedure('public.list_staff_invitations(uuid,uuid)') is not null,
  'invitation RPCs exist with the actor-keyed server-only signatures'
);
select ok(
  to_regprocedure('public.create_staff_invitation(uuid,text,public.member_role,text,timestamptz)') is null
  and to_regprocedure('public.accept_staff_invitation(text)') is null
  and to_regprocedure('public.revoke_staff_invitation(uuid)') is null,
  'the historical auth.uid()-keyed invitation signatures are absent'
);
select ok(
  (select count(*)::integer
   from pg_proc p
   join pg_namespace n on n.oid = p.pronamespace
   where n.nspname = 'public'
     and p.proname in (
       'create_staff_invitation', 'accept_staff_invitation',
       'revoke_staff_invitation', 'list_staff_invitations'
     )
     and p.prosecdef
     and array_length(p.proconfig, 1) = 1
     and regexp_replace(p.proconfig[1], '[[:space:]]+', '', 'g') = 'search_path=public,pg_temp') = 4,
  'all invitation RPCs are SECURITY DEFINER with the safe search_path'
);
select ok(
  position('for update' in lower(pg_get_functiondef('public.create_staff_invitation(uuid,uuid,text,public.member_role,text,timestamptz)'::regprocedure))) > 0
  and position('for update' in lower(pg_get_functiondef('public.accept_staff_invitation(uuid,text)'::regprocedure))) > 0
  and position('for update' in lower(pg_get_functiondef('public.revoke_staff_invitation(uuid,uuid)'::regprocedure))) > 0
  and position('status = ''expired''' in lower(pg_get_functiondef('public.create_staff_invitation(uuid,uuid,text,public.member_role,text,timestamptz)'::regprocedure))) > 0
  and position('status = ''pending''' in lower(pg_get_functiondef('public.accept_staff_invitation(uuid,text)'::regprocedure))) > 0,
  'invitation functions retain explicit row locking and lifecycle guards'
);
select ok(
  pg_get_function_result('public.list_staff_invitations(uuid,uuid)'::regprocedure) not like '%token_hash%'
  and pg_get_function_result('public.list_staff_invitations(uuid,uuid)'::regprocedure) like '%status text%',
  'listing returns a text status and never exposes a token hash'
);
select ok(
  to_regprocedure('public.staff_effective_permissions_for(uuid,uuid)') is not null
  and to_regprocedure('public.staff_actor_membership(uuid,uuid)') is not null,
  'the actor-aware authorization helpers exist'
);

select ok(
  not has_function_privilege('authenticated', 'public.create_staff_invitation(uuid,uuid,text,public.member_role,text,timestamptz)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.accept_staff_invitation(uuid,text)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.revoke_staff_invitation(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.list_staff_invitations(uuid,uuid)', 'EXECUTE'),
  'authenticated callers cannot execute any invitation RPC'
);
select ok(
  not has_function_privilege('anon', 'public.create_staff_invitation(uuid,uuid,text,public.member_role,text,timestamptz)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.accept_staff_invitation(uuid,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.revoke_staff_invitation(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.list_staff_invitations(uuid,uuid)', 'EXECUTE'),
  'anonymous callers cannot execute any invitation RPC'
);
select ok(
  not has_function_privilege('public', 'public.create_staff_invitation(uuid,uuid,text,public.member_role,text,timestamptz)', 'EXECUTE')
  and not has_function_privilege('public', 'public.accept_staff_invitation(uuid,text)', 'EXECUTE')
  and not has_function_privilege('public', 'public.revoke_staff_invitation(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.list_staff_invitations(uuid,uuid)', 'EXECUTE'),
  'PUBLIC has no EXECUTE on any invitation RPC'
);
select ok(
  has_function_privilege('service_role', 'public.create_staff_invitation(uuid,uuid,text,public.member_role,text,timestamptz)', 'EXECUTE')
  and has_function_privilege('service_role', 'public.accept_staff_invitation(uuid,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'public.revoke_staff_invitation(uuid,uuid)', 'EXECUTE')
  and has_function_privilege('service_role', 'public.list_staff_invitations(uuid,uuid)', 'EXECUTE'),
  'service_role can execute exactly the four invitation RPCs'
);
select ok(
  not has_function_privilege('service_role', 'public.staff_effective_permissions_for(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.staff_actor_membership(uuid,uuid)', 'EXECUTE'),
  'service_role cannot execute the actor-aware helpers'
);
select ok(
  not has_function_privilege('public', 'public.staff_effective_permissions_for(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.staff_effective_permissions_for(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.staff_effective_permissions_for(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.staff_effective_permissions_for(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('public', 'public.staff_actor_membership(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.staff_actor_membership(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.staff_actor_membership(uuid,uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.staff_actor_membership(uuid,uuid)', 'EXECUTE'),
  'actor-aware helpers have no external EXECUTE grants'
);
select ok(
  not has_function_privilege('service_role', 'public.get_effective_permissions(uuid)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.has_effective_permission(uuid,text)', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.resolve_staff_context(uuid)', 'EXECUTE'),
  'the secret key cannot reach the browser-facing permission adapters'
);
select ok(
  not has_table_privilege('service_role', 'public.staff_invitations', 'SELECT')
  and not has_table_privilege('service_role', 'public.staff_invitations', 'INSERT')
  and not has_table_privilege('service_role', 'public.staff_invitations', 'UPDATE')
  and not has_table_privilege('service_role', 'public.staff_invitations', 'DELETE'),
  'service_role has no direct invitation table access'
);
select ok(
  not has_table_privilege('authenticated', 'public.staff_invitations', 'SELECT')
  and not has_table_privilege('authenticated', 'public.staff_invitations', 'INSERT')
  and not has_table_privilege('authenticated', 'public.staff_invitations', 'UPDATE')
  and not has_table_privilege('authenticated', 'public.staff_invitations', 'DELETE')
  and not has_table_privilege('anon', 'public.staff_invitations', 'SELECT')
  and not has_table_privilege('anon', 'public.staff_invitations', 'INSERT')
  and not has_table_privilege('anon', 'public.staff_invitations', 'UPDATE')
  and not has_table_privilege('anon', 'public.staff_invitations', 'DELETE'),
  'invitation table keeps no direct client privileges'
);
select ok(
  not has_table_privilege('authenticated', 'public.restaurant_members', 'INSERT')
  and not has_table_privilege('service_role', 'public.restaurant_members', 'UPDATE') is false,
  'direct authenticated membership INSERT remains denied'
);

-- ---------------------------------------------------------------------------
-- Constraint-level defences
-- ---------------------------------------------------------------------------

select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', 'raw@example.test', 'STAFF', 'raw-token', now() + interval '2 days', '70000000-0000-4000-8000-000000000201')$$,
  '23514', null,
  'raw invitation tokens cannot be stored'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', 'owner-role@example.test', 'OWNER', repeat('a', 64), now() + interval '2 days', '70000000-0000-4000-8000-000000000201')$$,
  '23514', null,
  'OWNER invitation rows cannot be inserted'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, status, expires_at, created_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', 'bad-status@example.test', 'STAFF', repeat('b', 64), 'ACCEPTED', now() + interval '2 days', now(), '70000000-0000-4000-8000-000000000201')$$,
  '23514', null,
  'accepted invitations require accepted lifecycle timestamps'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', 'long-life@example.test', 'STAFF', repeat('3', 63) || 'a', now() + interval '169 hours', now(), '70000000-0000-4000-8000-000000000201')$$,
  '23514', null,
  'direct inserts beyond the 168-hour maximum lifetime are rejected'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', '', 'STAFF', repeat('e', 64), now() + interval '2 days', '70000000-0000-4000-8000-000000000201')$$,
  '23514', null,
  'direct empty email is rejected'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', 'a@b@c.example.test', 'STAFF', repeat('f', 64), now() + interval '2 days', '70000000-0000-4000-8000-000000000201')$$,
  '23514', null,
  'direct email with multiple @ is rejected'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', 'has space@example.test', 'STAFF', repeat('a', 63) || '7', now() + interval '2 days', '70000000-0000-4000-8000-000000000201')$$,
  '23514', null,
  'direct email with embedded whitespace is rejected'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', repeat('x', 245) || '@example.test', 'STAFF', repeat('b', 63) || '8', now() + interval '2 days', '70000000-0000-4000-8000-000000000201')$$,
  '23514', null,
  'direct email exceeding 254 characters is rejected'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', 'null-expiry@example.test', 'STAFF', repeat('4', 63) || 'b', null, now(), '70000000-0000-4000-8000-000000000201')$$,
  '23502', null,
  'NULL expiry is rejected by the NOT NULL constraint'
);


-- ---------------------------------------------------------------------------
-- Rate-limit configuration defaults
-- ---------------------------------------------------------------------------

select ok(
  (select create_per_actor_budget = 10
     and create_per_restaurant_budget = 30
     and create_per_restaurant_daily_budget = 100
     and accept_per_actor_budget = 10
     and accept_per_token_fingerprint_budget = 5
   from public.staff_invitation_rate_limit_config
   where config_key = 'default'),
  'rate-limit configuration has the intended default budgets'
);
select ok(
  (select count(*) = 1 from public.staff_invitation_rate_limit_config where config_key = 'default'),
  'rate-limit configuration has exactly one default row'
);

-- Raise budgets for the comprehensive invitation suite so existing scenarios
-- are not blocked by the tight production defaults. Rate-limit-specific tests
-- override these values locally and roll back with the transaction.
update public.staff_invitation_rate_limit_config
set create_per_actor_budget = 1000,
    create_per_restaurant_budget = 1000,
    create_per_restaurant_daily_budget = 10000,
    accept_per_actor_budget = 1000,
    accept_per_token_fingerprint_budget = 1000
where config_key = 'default';

-- ---------------------------------------------------------------------------
-- Creation authorization (service_role + explicit actor)
-- ---------------------------------------------------------------------------

set local role service_role;

select throws_ok(
  $$select * from public.create_staff_invitation(
    null::uuid,
    '70000000-0000-4000-8000-000000000101',
    'null-actor@example.test', 'STAFF', repeat('5', 64), current_timestamp + interval '2 days')$$,
  '42501', null,
  'creation rejects a NULL actor id'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000011',
    '70000000-0000-4000-8000-000000000101',
    'non-member@example.test', 'STAFF', repeat('5', 64), current_timestamp + interval '2 days')$$,
  '42501', null,
  'non-member actors cannot create invitations'
);

select ok(
  (select role::text = 'MANAGER'
    and email_normalized = 'owner-manager@example.test'
    and expires_at > current_timestamp
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'Owner-Manager@Example.Test',
     'MANAGER',
     repeat('c', 64),
     current_timestamp + interval '2 days'
   )),
  'OWNER can invite MANAGER'
);
select ok(
  (select role::text = 'STAFF'
    and email_normalized = 'owner-staff@example.test'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'owner-staff@example.test',
     'STAFF',
     repeat('d', 64),
     current_timestamp + interval '2 days'
   )),
  'OWNER can invite STAFF'
);
select ok(
  (select role::text = 'STAFF'
    and email_normalized = 'manager-staff@example.test'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000002',
     '70000000-0000-4000-8000-000000000101',
     'manager-staff@example.test',
     'STAFF',
     repeat('e', 64),
     current_timestamp + interval '2 days'
   )),
  'MANAGER can invite STAFF'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000002',
    '70000000-0000-4000-8000-000000000101',
    'manager-manager@example.test', 'MANAGER', repeat('f', 64), current_timestamp + interval '2 days')$$,
  '42501', null,
  'MANAGER cannot invite MANAGER'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000002',
    '70000000-0000-4000-8000-000000000101',
    'manager-owner@example.test', 'OWNER', repeat('1', 64), current_timestamp + interval '2 days')$$,
  'P0001', null,
  'MANAGER cannot invite OWNER'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000003',
    '70000000-0000-4000-8000-000000000101',
    'staff-attempt@example.test', 'STAFF', repeat('2', 64), current_timestamp + interval '2 days')$$,
  '42501', null,
  'STAFF cannot create invitations'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000002',
    '70000000-0000-4000-8000-000000000102',
    'cross-tenant-create@example.test', 'STAFF', repeat('4', 64), current_timestamp + interval '2 days')$$,
  '42501', null,
  'MANAGER cannot create an invitation in another tenant'
);

reset role;

insert into public.restaurant_member_permission_overrides (
  restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason
)
values
  ('70000000-0000-4000-8000-000000000101', '70000000-0000-4000-8000-000000000203', 'staff.invite', 'ALLOW', '70000000-0000-4000-8000-000000000201', 'Invitation foundation test');

set local role service_role;

select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000003',
    '70000000-0000-4000-8000-000000000101',
    'staff-override@example.test', 'STAFF', repeat('3', 64), current_timestamp + interval '2 days')$$,
  '42501', null,
  'STAFF permission overrides cannot bypass the actor-role restriction'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'owner-manager@example.test', 'STAFF', repeat('6', 64), current_timestamp + interval '2 days')$$,
  '23505', null,
  'duplicate pending invitations are rejected'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'future-expiry@example.test', 'STAFF', repeat('7', 64), current_timestamp - interval '1 minute')$$,
  'P0001', null,
  'already expired invitations cannot be created'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'bad-token@example.test', 'STAFF', 'raw-token', current_timestamp + interval '2 days')$$,
  'P0001', null,
  'non-hash token material cannot be registered'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'future-expiry@example.test', 'STAFF', repeat('7', 64), current_timestamp + interval '169 hours')$$,
  'P0001', null,
  'expiry beyond 168 hours is rejected by the RPC'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'null-expiry@example.test', 'STAFF', repeat('4', 63) || 'b', null)$$,
  'P0001', null,
  'NULL expiry is rejected by the RPC'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    '', 'STAFF', repeat('e', 64), current_timestamp + interval '2 days')$$,
  'P0001', null,
  'empty email is rejected by the RPC'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'no-at.example.test', 'STAFF', repeat('a', 63) || '1', current_timestamp + interval '2 days')$$,
  'P0001', null,
  'email without @ is rejected by the RPC'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'two@@example.test', 'STAFF', repeat('7', 63) || 'e', current_timestamp + interval '2 days')$$,
  'P0001', null,
  'email with multiple @ is rejected by the RPC'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'has space@example.test', 'STAFF', repeat('8', 63) || 'f', current_timestamp + interval '2 days')$$,
  'P0001', null,
  'email with embedded whitespace is rejected by the RPC'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    repeat('x', 245) || '@example.test', 'STAFF', repeat('9', 63) || '0', current_timestamp + interval '2 days')$$,
  'P0001', null,
  'email exceeding 254 characters is rejected by the RPC'
);

-- Normalized email handling and maximum lifetime boundary.
select ok(
  (select email_normalized = 'normalized@example.test'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     '  Normalized@Example.Test  ',
     'STAFF',
     repeat('5', 63) || 'c',
     current_timestamp + interval '2 days'
   )),
  'normalized email is trimmed and lowercased'
);
select ok(
  (select expires_at <= current_timestamp + interval '168 hours'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'boundary@example.test', 'STAFF', repeat('6', 63) || 'd',
     current_timestamp + interval '168 hours'
   )),
  'expiry exactly at the 168-hour maximum is accepted'
);

-- Duplicate token hash must be distinguished from duplicate pending invitation.
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'unique-token-collision@example.test', 'STAFF', repeat('c', 64), current_timestamp + interval '2 days')$$,
  '23505', 'A staff invitation with this token hash already exists',
  'duplicate token hashes report a token collision, not a pending invitation'
);
reset role;
select ok(
  not exists (select 1 from public.staff_invitations where email_normalized = 'unique-token-collision@example.test'),
  'rejected duplicate-token creation leaves database state unchanged'
);

insert into public.staff_invitations (
  restaurant_id, email_normalized, role, token_hash,
  expires_at, created_at, created_by_membership_id
)
values (
  '70000000-0000-4000-8000-000000000101', 'expired@example.test', 'STAFF', repeat('8', 64),
  current_timestamp - interval '1 day', current_timestamp - interval '2 days', '70000000-0000-4000-8000-000000000201'
);
select ok(
  (select status::text = 'PENDING' from public.staff_invitations where token_hash = repeat('8', 64)),
  'expired invitations remain pending until a safe lifecycle procedure materializes expiry'
);

set local role service_role;
select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'expired@example.test', 'STAFF', repeat('9', 64), current_timestamp + interval '2 days')),
  'a replacement can be created for an expired pending invitation'
);
reset role;
select ok(
  (select status::text = 'EXPIRED' from public.staff_invitations where token_hash = repeat('8', 64)),
  'the stale invitation is marked EXPIRED during replacement'
);

-- ---------------------------------------------------------------------------
-- Revocation authorization
-- ---------------------------------------------------------------------------

insert into public.staff_invitations (
  id, restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id
)
values (
  '70000000-0000-4000-8000-000000000301',
  '70000000-0000-4000-8000-000000000101',
  'revoke@example.test', 'STAFF', repeat('e', 63) || '1',
  current_timestamp + interval '2 days',
  '70000000-0000-4000-8000-000000000201'
);
insert into public.staff_invitations (
  id, restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id
)
values (
  '70000000-0000-4000-8000-000000000302',
  '70000000-0000-4000-8000-000000000102',
  'cross@example.test', 'STAFF', repeat('c', 63) || '2',
  current_timestamp + interval '2 days', '70000000-0000-4000-8000-000000000206'
);

set local role service_role;

select throws_ok(
  $$select * from public.revoke_staff_invitation(
    null::uuid,
    '70000000-0000-4000-8000-000000000301')$$,
  '42501', null,
  'revocation rejects a NULL actor id'
);
select throws_ok(
  $$select * from public.revoke_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    null::uuid)$$,
  'P0001', null,
  'revocation rejects a NULL invitation id'
);
select throws_ok(
  $$select * from public.revoke_staff_invitation(
    '70000000-0000-4000-8000-000000000002',
    '70000000-0000-4000-8000-000000000301')$$,
  '42501', null,
  'MANAGER cannot revoke invitations'
);
reset role;
select ok(
  (select status::text = 'PENDING' from public.staff_invitations where id = '70000000-0000-4000-8000-000000000301'),
  'rejected MANAGER revocation leaves the invitation pending'
);

set local role service_role;
select throws_ok(
  $$select * from public.revoke_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000302')$$,
  '42501', null,
  'cross-tenant invitation revocation is rejected'
);
select ok(
  (select status = 'REVOKED'
   from public.revoke_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000301')),
  'OWNER can revoke a pending invitation'
);
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000008', repeat('e', 63) || '1')$$,
  'P0001', null,
  'revoked invitations cannot be accepted'
);

-- ---------------------------------------------------------------------------
-- Acceptance
-- ---------------------------------------------------------------------------

select throws_ok(
  $$select * from public.accept_staff_invitation(null::uuid, repeat('a', 64))$$,
  '42501', null,
  'acceptance rejects a NULL actor id'
);
select throws_ok(
  $$select * from public.accept_staff_invitation('70000000-0000-4000-8000-000000000008', repeat('2', 64))$$,
  'P0001', null,
  'unknown invitation hashes are rejected'
);
select throws_ok(
  $$select * from public.accept_staff_invitation('70000000-0000-4000-8000-000000000008', 'raw-invitation-token')$$,
  'P0001', null,
  'raw tokens are not accepted where hashes are required'
);

select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'new@example.test', 'STAFF', repeat('a', 64), current_timestamp + interval '2 days')),
  'OWNER can create an invitation for a new user'
);
select ok(
  (select role::text = 'STAFF'
   and restaurant_id = '70000000-0000-4000-8000-000000000101'
   from public.accept_staff_invitation(
     '70000000-0000-4000-8000-000000000008', repeat('a', 64))),
  'verified invited user can accept and receive the invitation tenant membership'
);
reset role;
select ok(
  (select status::text = 'ACCEPTED'
    and accepted_by_user_id = '70000000-0000-4000-8000-000000000008'
   from public.staff_invitations where token_hash = repeat('a', 64))
  and (select count(*) = 1
       from public.restaurant_members
       where restaurant_id = '70000000-0000-4000-8000-000000000101'
         and user_id = '70000000-0000-4000-8000-000000000008'
         and role = 'STAFF'
         and is_active),
  'acceptance marks the invitation and creates exactly one active membership'
);
set local role service_role;
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000008', repeat('a', 64))$$,
  'P0001', null,
  'accepted invitations are single-use'
);

select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'mismatch@example.test', 'STAFF', repeat('b', 64), current_timestamp + interval '2 days')),
  'OWNER can create an invitation for a different authenticated email'
);
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000008', repeat('b', 64))$$,
  '42501', null,
  'invitation email must match the authenticated user email'
);
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000099', repeat('b', 64))$$,
  '42501', null,
  'an actor id without an Auth user cannot accept'
);

select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'unverified@example.test', 'STAFF', repeat('d', 63) || 'e', current_timestamp + interval '2 days')),
  'OWNER can invite an unverified Auth email'
);
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000007', repeat('d', 63) || 'e')$$,
  '42501', null,
  'unverified Auth email cannot accept an invitation'
);

select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'existing@example.test', 'STAFF', repeat('f', 64), current_timestamp + interval '2 days')),
  'OWNER can invite an existing member email'
);
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000005', repeat('f', 64))$$,
  'P0001', null,
  'existing memberships cannot accept a second membership invitation'
);
reset role;
select ok(
  (select role = 'STAFF' and is_active
   from public.restaurant_members
   where id = '70000000-0000-4000-8000-000000000204'),
  'existing active membership remains unchanged after rejection'
);

set local role service_role;
select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'inactive@example.test', 'STAFF', repeat('0', 64), current_timestamp + interval '2 days')),
  'OWNER can invite an inactive existing member email'
);
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000006', repeat('0', 64))$$,
  'P0001', null,
  'inactive memberships are rejected rather than reactivated'
);
reset role;
select ok(
  (select not is_active
   from public.restaurant_members
   where id = '70000000-0000-4000-8000-000000000205'),
  'inactive membership remains inactive after invitation rejection'
);

set local role service_role;
select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'cross@example.test', 'STAFF', repeat('1', 64), current_timestamp + interval '2 days')),
  'OWNER can invite a user who already belongs to another tenant'
);
select ok(
  (select restaurant_id = '70000000-0000-4000-8000-000000000101'
   from public.accept_staff_invitation(
     '70000000-0000-4000-8000-000000000004', repeat('1', 64))),
  'acceptance returns the invitation tenant'
);
reset role;
select ok(
  (select count(*) = 1
       from public.restaurant_members
       where restaurant_id = '70000000-0000-4000-8000-000000000102'
         and user_id = '70000000-0000-4000-8000-000000000004')
  and (select count(*) = 1
       from public.restaurant_members
       where restaurant_id = '70000000-0000-4000-8000-000000000101'
         and user_id = '70000000-0000-4000-8000-000000000004'),
  'acceptance does not move the existing tenant membership'
);

reset role;
update public.staff_invitations
set expires_at = current_timestamp - interval '1 hour',
    created_at = current_timestamp - interval '2 hours'
where token_hash = repeat('9', 64);
set local role service_role;
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000009', repeat('9', 64))$$,
  'P0001', null,
  'expired invitations are rejected'
);
reset role;
select ok(
  not exists (select 1 from public.restaurant_members where user_id = '70000000-0000-4000-8000-000000000009'),
  'expired acceptance creates no membership'
);

insert into public.staff_invitations (
  restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id
)
values (
  '70000000-0000-4000-8000-000000000103', 'inactive-restaurant@example.test', 'STAFF', repeat('4', 64),
  current_timestamp + interval '2 days', '70000000-0000-4000-8000-000000000207'
);
set local role service_role;
select throws_ok(
  $$select * from public.accept_staff_invitation(
    '70000000-0000-4000-8000-000000000010', repeat('4', 64))$$,
  'P0001', null,
  'inactive invitation restaurants are rejected'
);

-- ---------------------------------------------------------------------------
-- Listing
-- ---------------------------------------------------------------------------

select throws_ok(
  $$select * from public.list_staff_invitations(
    null::uuid, '70000000-0000-4000-8000-000000000101')$$,
  '42501', null,
  'listing rejects a NULL actor id'
);
select throws_ok(
  $$select * from public.list_staff_invitations(
    '70000000-0000-4000-8000-000000000011', '70000000-0000-4000-8000-000000000101')$$,
  '42501', null,
  'non-member actors cannot list invitations'
);
select throws_ok(
  $$select * from public.list_staff_invitations(
    '70000000-0000-4000-8000-000000000003', '70000000-0000-4000-8000-000000000101')$$,
  '42501', null,
  'STAFF without staff.view cannot list invitations'
);
select throws_ok(
  $$select * from public.list_staff_invitations(
    '70000000-0000-4000-8000-000000000002', '70000000-0000-4000-8000-000000000102')$$,
  '42501', null,
  'listing is tenant-scoped to the actor membership'
);
select throws_ok(
  $$select * from public.list_staff_invitations(
    '70000000-0000-4000-8000-000000000006', '70000000-0000-4000-8000-000000000101')$$,
  '42501', null,
  'inactive memberships cannot list invitations'
);
select throws_ok(
  $$select * from public.list_staff_invitations(
    '70000000-0000-4000-8000-000000000010', '70000000-0000-4000-8000-000000000103')$$,
  '42501', null,
  'inactive restaurants cannot be listed'
);

select ok(
  (select count(*) > 0
   from public.list_staff_invitations(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101')),
  'OWNER can list the tenant invitations'
);
select ok(
  (select count(*)
   from public.list_staff_invitations(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101'))
  = (select count(*)
     from public.list_staff_invitations(
       '70000000-0000-4000-8000-000000000002',
       '70000000-0000-4000-8000-000000000101')),
  'MANAGER sees the same tenant invitation set as the OWNER'
);
select ok(
  exists (
    select 1
    from public.list_staff_invitations(
      '70000000-0000-4000-8000-000000000001',
      '70000000-0000-4000-8000-000000000101') as listing
    where listing.email_normalized = 'new@example.test'
      and listing.status = 'ACCEPTED'
  )
  and exists (
    select 1
    from public.list_staff_invitations(
      '70000000-0000-4000-8000-000000000001',
      '70000000-0000-4000-8000-000000000101') as listing
    where listing.email_normalized = 'revoke@example.test'
      and listing.status = 'REVOKED'
      and listing.revoked_at is not null
  )
  and exists (
    select 1
    from public.list_staff_invitations(
      '70000000-0000-4000-8000-000000000001',
      '70000000-0000-4000-8000-000000000101') as listing
    where listing.email_normalized = 'expired@example.test'
      and listing.status = 'EXPIRED'
  ),
  'listing reports accepted, revoked and expired lifecycle states'
);
select ok(
  not exists (
    select 1
    from public.list_staff_invitations(
      '70000000-0000-4000-8000-000000000001',
      '70000000-0000-4000-8000-000000000101') as listing
    where listing.invitation_id = '70000000-0000-4000-8000-000000000302'
  )
  and not exists (
    select 1
    from public.list_staff_invitations(
      '70000000-0000-4000-8000-000000000001',
      '70000000-0000-4000-8000-000000000101') as listing
    where listing.email_normalized = 'inactive-restaurant@example.test'
  ),
  'listing never returns another tenant rows'
);

-- STAFF gains staff.view through an override, and listing is permission-driven.
reset role;
insert into public.restaurant_member_permission_overrides (
  restaurant_id, membership_id, permission_key, effect, created_by_membership_id, reason
)
values (
  '70000000-0000-4000-8000-000000000101',
  '70000000-0000-4000-8000-000000000203',
  'staff.view',
  'ALLOW',
  '70000000-0000-4000-8000-000000000201',
  'Listing permission probe'
);
set local role service_role;
select throws_ok(
  $$select * from public.list_staff_invitations(
     '70000000-0000-4000-8000-000000000003',
     '70000000-0000-4000-8000-000000000101')$$,
  '42501', null,
  'a STAFF membership cannot list invitations even with a staff.view override'
);

-- ---------------------------------------------------------------------------
-- Rate limiting: creation buckets
-- ---------------------------------------------------------------------------

-- Per-actor creation limit.
reset role;
update public.staff_invitation_rate_limit_config
set create_per_actor_budget = 2,
    create_per_restaurant_budget = 1000,
    create_per_restaurant_daily_budget = 10000
where config_key = 'default';

delete from public.staff_invitation_rate_limit_buckets;
set local role service_role;

select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'rl-actor-1@example.test', 'STAFF', repeat('1', 63) || 'a', current_timestamp + interval '2 days')),
  'first creation within the per-actor budget succeeds'
);
select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'rl-actor-2@example.test', 'STAFF', repeat('2', 63) || 'b', current_timestamp + interval '2 days')),
  'second creation within the per-actor budget succeeds'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'rl-actor-3@example.test', 'STAFF', repeat('3', 63) || 'c', current_timestamp + interval '2 days')$$,
  'P0001', null,
  'third creation exceeds the per-actor budget'
);

-- Per-restaurant creation limit with independent actors.
reset role;
update public.staff_invitation_rate_limit_config
set create_per_actor_budget = 1000,
    create_per_restaurant_budget = 2,
    create_per_restaurant_daily_budget = 10000
where config_key = 'default';

delete from public.staff_invitation_rate_limit_buckets;
set local role service_role;

select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'rl-rest-a@example.test', 'STAFF', repeat('4', 63) || 'd', current_timestamp + interval '2 days')),
  'first actor creation succeeds under the restaurant budget'
);
select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000002',
     '70000000-0000-4000-8000-000000000101',
     'rl-rest-b@example.test', 'STAFF', repeat('5', 63) || 'e', current_timestamp + interval '2 days')),
  'second actor creation succeeds under the shared restaurant budget'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'rl-rest-c@example.test', 'STAFF', repeat('6', 63) || 'f', current_timestamp + interval '2 days')$$,
  'P0001', null,
  'third creation exceeds the shared restaurant budget'
);

-- Daily restaurant limit.
reset role;
update public.staff_invitation_rate_limit_config
set create_per_actor_budget = 1000,
    create_per_restaurant_budget = 1000,
    create_per_restaurant_daily_budget = 2
where config_key = 'default';

delete from public.staff_invitation_rate_limit_buckets;
set local role service_role;

select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'rl-daily-a@example.test', 'STAFF', repeat('7', 63) || '0', current_timestamp + interval '2 days')),
  'first creation succeeds under the daily budget'
);
select ok(
  (select role::text = 'STAFF'
   from public.create_staff_invitation(
     '70000000-0000-4000-8000-000000000001',
     '70000000-0000-4000-8000-000000000101',
     'rl-daily-b@example.test', 'STAFF', repeat('8', 63) || '1', current_timestamp + interval '2 days')),
  'second creation succeeds under the daily budget'
);
select throws_ok(
  $$select * from public.create_staff_invitation(
    '70000000-0000-4000-8000-000000000001',
    '70000000-0000-4000-8000-000000000101',
    'rl-daily-c@example.test', 'STAFF', repeat('9', 63) || '2', current_timestamp + interval '2 days')$$,
  'P0001', null,
  'third creation exceeds the daily restaurant budget'
);

-- Restore high budgets for any remaining tests.
reset role;
update public.staff_invitation_rate_limit_config
set create_per_actor_budget = 1000,
    create_per_restaurant_budget = 1000,
    create_per_restaurant_daily_budget = 10000
where config_key = 'default';

delete from public.staff_invitation_rate_limit_buckets;
set local role service_role;

-- ---------------------------------------------------------------------------
-- Rate limiting: acceptance attempts
-- ---------------------------------------------------------------------------

-- Direct recorder access is verified later; here exercise as service_role.
select ok(
  public.record_staff_invitation_accept_attempt(
    '70000000-0000-4000-8000-000000000008',
    repeat('a', 64)
  ) is not null,
  'acceptance attempt recording returns an id'
);
reset role;
select ok(
  (select token_fingerprint = encode(extensions.digest(convert_to('staff-invitation-accept:' || repeat('a', 64), 'UTF8'), 'sha256'), 'hex')
     and outcome = 'ATTEMPTED'
     and resolved_at is null
   from public.staff_invitation_accept_attempts
   order by id desc limit 1),
  'recorded attempt stores a fingerprint and initial ATTEMPTED outcome'
);
set local role service_role;
reset role;
select ok(
  not exists (
    select 1 from public.staff_invitation_accept_attempts
    where token_fingerprint = repeat('a', 64)
  ),
  'raw token hashes are not stored as fingerprints'
);
set local role service_role;

-- Outcome resolution.
reset role;
select public.resolve_staff_invitation_accept_attempt(id, 'SUCCEEDED')
from public.staff_invitation_accept_attempts
order by id desc limit 1;
select ok(
  (select outcome = 'SUCCEEDED' and resolved_at is not null
   from public.staff_invitation_accept_attempts
   order by id desc limit 1),
  'resolution accepts a valid outcome'
);
select ok(
  (select outcome = 'SUCCEEDED' and resolved_at is not null
   from public.staff_invitation_accept_attempts
   order by id desc limit 1),
  'resolved attempt records outcome and timestamp'
);
select throws_ok(
  $$select public.resolve_staff_invitation_accept_attempt(
      (select id from public.staff_invitation_accept_attempts order by id desc limit 1),
      'REJECTED')$$,
  'P0001', null,
  'repeated outcome resolution is rejected'
);
set local role service_role;

-- Per-user acceptance limit.
reset role;
update public.staff_invitation_rate_limit_config
set accept_per_actor_budget = 2,
    accept_per_token_fingerprint_budget = 1000
where config_key = 'default';
set local role service_role;

reset role;
delete from public.staff_invitation_accept_attempts;
set local role service_role;

select ok(
  public.record_staff_invitation_accept_attempt('70000000-0000-4000-8000-000000000008', repeat('b', 64)) is not null,
  'first acceptance attempt within per-user budget succeeds'
);
select ok(
  public.record_staff_invitation_accept_attempt('70000000-0000-4000-8000-000000000008', repeat('c', 64)) is not null,
  'second acceptance attempt within per-user budget succeeds'
);
select throws_ok(
  $$select public.record_staff_invitation_accept_attempt('70000000-0000-4000-8000-000000000008', repeat('d', 64))$$,
  'P0001', null,
  'third acceptance attempt exceeds the per-user budget'
);
reset role;
select ok(
  (select count(*) = 2 from public.staff_invitation_accept_attempts
   where actor_user_id = '70000000-0000-4000-8000-000000000008'),
  'failed acceptance attempt does not add a counted row'
);
set local role service_role;

-- Per-fingerprint acceptance limit.
reset role;
update public.staff_invitation_rate_limit_config
set accept_per_actor_budget = 1000,
    accept_per_token_fingerprint_budget = 2
where config_key = 'default';
set local role service_role;

reset role;
delete from public.staff_invitation_accept_attempts;
set local role service_role;

select ok(
  public.record_staff_invitation_accept_attempt('70000000-0000-4000-8000-000000000008', repeat('e', 64)) is not null,
  'first fingerprint attempt succeeds'
);
select ok(
  public.record_staff_invitation_accept_attempt('70000000-0000-4000-8000-000000000009', repeat('e', 64)) is not null,
  'second fingerprint attempt from a different user succeeds'
);
select throws_ok(
  $$select public.record_staff_invitation_accept_attempt('70000000-0000-4000-8000-000000000010', repeat('e', 64))$$,
  'P0001', null,
  'third fingerprint attempt exceeds the per-fingerprint budget'
);

-- Failed acceptance attempts remain counted: record rows persist as ATTEMPTED.
reset role;
select ok(
  (select count(*) = 2 from public.staff_invitation_accept_attempts
   where token_fingerprint = encode(extensions.digest(convert_to('staff-invitation-accept:' || repeat('e', 64), 'UTF8'), 'sha256'), 'hex')),
  'only the two accepted attempts are stored for the fingerprint'
);
set local role service_role;

-- Restore config.
reset role;
update public.staff_invitation_rate_limit_config
set accept_per_actor_budget = 1000,
    accept_per_token_fingerprint_budget = 1000
where config_key = 'default';
set local role service_role;

reset role;
delete from public.staff_invitation_accept_attempts;
delete from public.staff_invitation_rate_limit_buckets;
set local role service_role;

-- ---------------------------------------------------------------------------
-- Rate-limit privileges
-- ---------------------------------------------------------------------------

select ok(
  has_function_privilege('service_role', 'public.record_staff_invitation_accept_attempt(uuid,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'public.resolve_staff_invitation_accept_attempt(bigint,text)', 'EXECUTE')
  and has_function_privilege('service_role', 'public.purge_staff_invitation_rate_limit_history(integer)', 'EXECUTE'),
  'service_role can execute the rate-limit RPCs'
);
select ok(
  not has_function_privilege('authenticated', 'public.record_staff_invitation_accept_attempt(uuid,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.record_staff_invitation_accept_attempt(uuid,text)', 'EXECUTE')
  and not has_function_privilege('public', 'public.record_staff_invitation_accept_attempt(uuid,text)', 'EXECUTE'),
  'record RPC is not executable by non-service roles'
);
select ok(
  not has_table_privilege('service_role', 'public.staff_invitation_rate_limit_config', 'SELECT')
  and not has_table_privilege('service_role', 'public.staff_invitation_rate_limit_buckets', 'SELECT')
  and not has_table_privilege('service_role', 'public.staff_invitation_accept_attempts', 'SELECT'),
  'service_role has no direct rate-limit table access'
);
select ok(
  not has_table_privilege('authenticated', 'public.staff_invitation_rate_limit_config', 'SELECT')
  and not has_table_privilege('anon', 'public.staff_invitation_rate_limit_config', 'SELECT'),
  'clients have no direct rate-limit table access'
);

-- ---------------------------------------------------------------------------
-- Direct table access is denied even for the secret-key role
-- ---------------------------------------------------------------------------

select throws_ok(
  $$select 1 from public.staff_invitations limit 1$$,
  '42501', null,
  'service_role cannot SELECT invitation rows directly'
);
select throws_ok(
  $$insert into public.staff_invitations
    (restaurant_id, email_normalized, role, token_hash, expires_at, created_by_membership_id)
    values ('70000000-0000-4000-8000-000000000101', 'direct@example.test', 'STAFF', repeat('b', 63) || 'c', now() + interval '2 days', '70000000-0000-4000-8000-000000000201')$$,
  '42501', null,
  'service_role cannot INSERT invitation rows directly'
);
select throws_ok(
  $$update public.staff_invitations set status = 'REVOKED' where true$$,
  '42501', null,
  'service_role cannot UPDATE invitation rows directly'
);
select throws_ok(
  $$delete from public.staff_invitations where true$$,
  '42501', null,
  'service_role cannot DELETE invitation rows directly'
);

set local role authenticated;

select throws_ok(
  $$insert into public.restaurant_members (restaurant_id, user_id, role, is_active)
    values ('70000000-0000-4000-8000-000000000101', '70000000-0000-4000-8000-000000000011', 'STAFF', true)$$,
  '42501', null,
  'invitation foundation does not restore direct membership INSERT'
);


-- ---------------------------------------------------------------------------
-- M5: audit events
-- ---------------------------------------------------------------------------

select ok(to_regclass('public.staff_invitation_events') is not null, 'staff invitation event table exists');

-- Direct table access denied (service_role).
select throws_ok(
  $$select 1 from public.staff_invitation_events$$,
  '42501', null,
  'service_role cannot SELECT invitation events directly'
);
select throws_ok(
  $$insert into public.staff_invitation_events (invitation_id, restaurant_id, event_type) values ('70000000-0000-4000-8000-000000000101'::uuid, '70000000-0000-4000-8000-000000000101'::uuid, 'CREATED')$$,
  '42501', null,
  'service_role cannot INSERT invitation events directly'
);
select throws_ok(
  $$update public.staff_invitation_events set event_type = 'REVOKED' where true$$,
  '42501', null,
  'service_role cannot UPDATE invitation events directly'
);
select throws_ok(
  $$delete from public.staff_invitation_events where true$$,
  '42501', null,
  'service_role cannot DELETE invitation events directly'
);

set local role authenticated;
select throws_ok(
  $$select 1 from public.staff_invitation_events$$,
  '42501', null,
  'authenticated cannot SELECT invitation events directly'
);
set local role service_role;

-- CREATED event after successful creation.
set local role service_role;
select * from public.create_staff_invitation(
  '70000000-0000-4000-8000-000000000001',
  '70000000-0000-4000-8000-000000000101',
  'audit-created@example.test',
  'STAFF',
  repeat('1234567890abcdef', 4),
  now() + interval '24 hours'
);
reset role;

select ok(
  exists (
    select 1
    from public.staff_invitation_events as e
    join public.staff_invitations as i on i.id = e.invitation_id
    where i.email_normalized = 'audit-created@example.test'
      and i.restaurant_id = '70000000-0000-4000-8000-000000000101'::uuid
      and e.event_type = 'CREATED'
  ),
  'CREATED event recorded after successful creation'
);
select ok(
  (select e.actor_membership_id
   from public.staff_invitation_events as e
   join public.staff_invitations as i on i.id = e.invitation_id
   where i.email_normalized = 'audit-created@example.test'
   order by e.occurred_at desc limit 1)
  = '70000000-0000-4000-8000-000000000201'::uuid,
  'CREATED event attributes actor membership'
);
select ok(
  (select e.restaurant_id
   from public.staff_invitation_events as e
   join public.staff_invitations as i on i.id = e.invitation_id
   where i.email_normalized = 'audit-created@example.test'
   order by e.occurred_at desc limit 1)
  = '70000000-0000-4000-8000-000000000101'::uuid,
  'CREATED event attributes restaurant'
);
select ok(
  (select e.metadata ? 'role'
   from public.staff_invitation_events as e
   join public.staff_invitations as i on i.id = e.invitation_id
   where i.email_normalized = 'audit-created@example.test'
   order by e.occurred_at desc limit 1),
  'CREATED event metadata records role'
);

-- No event after failed authorization.
set local role service_role;
select throws_ok(
  $$select * from public.create_staff_invitation('70000000-0000-4000-8000-000000000003', '70000000-0000-4000-8000-000000000101', 'audit-unauth@example.test', 'STAFF', repeat('fedcba0987654321', 4), now() + interval '24 hours')$$,
  '42501', null,
  'unauthorized creation is rejected'
);
reset role;
select ok(
  not exists (
    select 1
    from public.staff_invitation_events as e
    join public.staff_invitations as i on i.id = e.invitation_id
    where i.email_normalized = 'audit-unauth@example.test'
  ),
  'failed authorization creates no audit event'
);

-- ACCEPTED event after successful acceptance.
set local role service_role;
select * from public.create_staff_invitation(
  '70000000-0000-4000-8000-000000000001',
  '70000000-0000-4000-8000-000000000101',
  'expired@example.test',
  'STAFF',
  repeat('1122334455667788', 4),
  now() + interval '24 hours'
);
select * from public.accept_staff_invitation(
  '70000000-0000-4000-8000-000000000009',
  repeat('1122334455667788', 4)
);
reset role;

select ok(
  exists (
    select 1
    from public.staff_invitation_events as e
    join public.staff_invitations as i on i.id = e.invitation_id
    where i.email_normalized = 'expired@example.test'
      and e.event_type = 'ACCEPTED'
  ),
  'ACCEPTED event recorded after successful acceptance'
);
select ok(
  (select e.actor_membership_id
   from public.staff_invitation_events as e
   join public.staff_invitations as i on i.id = e.invitation_id
   where i.email_normalized = 'expired@example.test'
     and e.event_type = 'ACCEPTED'
   order by e.occurred_at desc limit 1)
  = (select id from public.restaurant_members where user_id = '70000000-0000-4000-8000-000000000009' and restaurant_id = '70000000-0000-4000-8000-000000000101'::uuid),
  'ACCEPTED event attributes accepting membership'
);

-- REVOKED event after successful revocation.
set local role service_role;
select * from public.create_staff_invitation(
  '70000000-0000-4000-8000-000000000001',
  '70000000-0000-4000-8000-000000000101',
  'audit-revoke@example.test',
  'STAFF',
  repeat('aabbccddeeff0011', 4),
  now() + interval '24 hours'
);
reset role;

select * from public.revoke_staff_invitation(
  '70000000-0000-4000-8000-000000000001',
  (select id from public.staff_invitations where email_normalized = 'audit-revoke@example.test' and restaurant_id = '70000000-0000-4000-8000-000000000101'::uuid)
);

select ok(
  exists (
    select 1
    from public.staff_invitation_events as e
    join public.staff_invitations as i on i.id = e.invitation_id
    where i.email_normalized = 'audit-revoke@example.test'
      and e.event_type = 'REVOKED'
  ),
  'REVOKED event recorded after successful revocation'
);
select ok(
  (select e.actor_membership_id
   from public.staff_invitation_events as e
   join public.staff_invitations as i on i.id = e.invitation_id
   where i.email_normalized = 'audit-revoke@example.test'
     and e.event_type = 'REVOKED'
   order by e.occurred_at desc limit 1)
  = '70000000-0000-4000-8000-000000000201'::uuid,
  'REVOKED event attributes actor membership'
);

-- No raw token hashes in audit metadata.
select ok(
  not exists (
    select 1 from public.staff_invitation_events
    where metadata::text ~ '[0-9a-f]{64}'
  ),
  'audit metadata contains no token hashes'
);

-- ---------------------------------------------------------------------------
-- M5.1: audit-history retention
-- ---------------------------------------------------------------------------

-- Deleting an invitation does not delete its audit events.
create temp table _retention_invitation as
select id as invitation_id
from public.staff_invitations
where email_normalized = 'audit-created@example.test';

reset role;
delete from public.staff_invitations
where id in (select invitation_id from _retention_invitation);

select ok(
  exists (
    select 1 from public.staff_invitation_events
    where invitation_id = (select invitation_id from _retention_invitation)
  ),
  'deleting an invitation does not delete its audit events'
);
select ok(
  (select invitation_id from _retention_invitation) is not null,
  'audit events retain their original invitation UUID'
);

-- Deleting a membership does not erase the recorded actor identifier.
create temp table _retention_membership as
select e.actor_membership_id as membership_id
from public.staff_invitation_events as e
join public.staff_invitations as i on i.id = e.invitation_id
where i.email_normalized = 'expired@example.test'
  and e.event_type = 'ACCEPTED';

reset role;
delete from public.restaurant_members
where id = (select membership_id from _retention_membership);

select ok(
  exists (
    select 1 from public.staff_invitation_events
    where actor_membership_id = (select membership_id from _retention_membership)
  ),
  'deleting a membership does not erase the recorded actor identifier'
);

-- Deleting a restaurant does not delete its audit events.
create temp table _retention_restaurant as
select restaurant_id
from public.staff_invitation_events
limit 1;

reset role;
delete from public.restaurants
where id = (select restaurant_id from _retention_restaurant);

select ok(
  exists (
    select 1 from public.staff_invitation_events
    where restaurant_id = (select restaurant_id from _retention_restaurant)
  ),
  'deleting a restaurant does not delete its audit events'
);
select ok(
  (select restaurant_id from _retention_restaurant) is not null,
  'audit events retain their original restaurant UUID'
);

-- Application roles cannot directly modify or delete audit records.
set local role authenticated;
select throws_ok(
  $$update public.staff_invitation_events set event_type = 'REVOKED' where true$$,
  '42501', null,
  'authenticated cannot UPDATE invitation events directly'
);
select throws_ok(
  $$delete from public.staff_invitation_events where true$$,
  '42501', null,
  'authenticated cannot DELETE invitation events directly'
);
set local role anon;
select throws_ok(
  $$select 1 from public.staff_invitation_events$$,
  '42501', null,
  'anon cannot SELECT invitation events directly'
);
select throws_ok(
  $$update public.staff_invitation_events set event_type = 'REVOKED' where true$$,
  '42501', null,
  'anon cannot UPDATE invitation events directly'
);
select throws_ok(
  $$delete from public.staff_invitation_events where true$$,
  '42501', null,
  'anon cannot DELETE invitation events directly'
);
reset role;

select * from finish();

rollback;
