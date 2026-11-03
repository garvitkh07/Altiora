-- Static privilege and policy assertions for the authenticated REST boundary.
-- The companion rbac_authenticated_rest.mjs test exercises the same contract
-- through local PostgREST with real fixture-user JWTs.

begin;

create extension if not exists pgtap;

select plan(29);

select ok(
  exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'orders'
      and policyname = 'orders_member_select'
      and qual like '%has_effective_permission%orders.view%'
  ),
  'orders SELECT policy requires effective orders.view'
);

select ok(
  exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'order_items'
      and policyname = 'order_items_member_select'
      and qual like '%has_effective_permission%orders.view%'
  ),
  'order-items SELECT policy requires effective orders.view'
);

select ok(
  exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'categories'
      and policyname = 'categories_member_read'
      and qual like '%has_effective_permission%menu.view%'
  ),
  'category reads require effective menu.view'
);

select ok(
  exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'menu_items'
      and policyname = 'menu_items_member_read'
      and qual like '%has_effective_permission%menu.view%'
  ),
  'menu-item reads require effective menu.view'
);

select ok(
  exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'restaurant_members'
      and policyname = 'restaurant_members_self_or_staff_view'
      and qual like '%staff.view%'
      and qual like '%auth.uid()%'
  ),
  'membership reads are self-only or require staff.view'
);

select ok(
  exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'restaurant_members'
      and policyname = 'restaurant_members_staff_deactivate'
      and qual like '%can_deactivate_restaurant_member%'
      and lower(with_check) like '%not is_active%'
  ),
  'membership deactivation policy enforces the protected target check'
);

select ok(
  to_regprocedure('public.can_deactivate_restaurant_member(uuid)') is not null,
  'membership deactivation helper exists with the expected signature'
);

select ok(
  coalesce(
    (
      select p.prosecdef
      from pg_proc as p
      join pg_namespace as n on n.oid = p.pronamespace
      where n.nspname = 'public'
        and p.oid = to_regprocedure('public.can_deactivate_restaurant_member(uuid)')
    ),
    false
  ),
  'membership deactivation helper is SECURITY DEFINER'
);

select ok(
  exists (
    select 1
    from pg_proc as p
    where p.oid = to_regprocedure('public.can_deactivate_restaurant_member(uuid)')
      and array_length(p.proconfig, 1) = 1
      and regexp_replace(p.proconfig[1], '[[:space:]]+', '', 'g') = 'search_path=public,pg_temp'
  ),
  'membership deactivation helper has exactly the safe public/temporary search_path'
);

select ok(
  exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'restaurant_members'
      and policyname = 'restaurant_members_self_or_staff_view'
      and qual like '%staff.view%'
      and qual like '%auth.uid()%'
  ),
  'membership reads remain self-only or staff.view'
);

select ok(
  not exists (
    select 1
    from pg_policies
    where schemaname = 'public'
      and tablename = 'restaurant_members'
      and policyname = 'restaurant_members_staff_invite'
  )
  and not has_table_privilege('authenticated', 'public.restaurant_members', 'INSERT')
  and not has_column_privilege('authenticated', 'public.restaurant_members', 'user_id', 'INSERT'),
  'direct membership invitation INSERT is disabled pending a protected workflow'
);

select ok(
  exists (
    select 1
    from pg_trigger as tr
    join pg_class as c on c.oid = tr.tgrelid
    join pg_namespace as n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'menu_items'
      and tr.tgname = 'menu_items_price_permission_check'
      and not tr.tgisinternal
  ),
  'menu-item price permission trigger exists'
);

select ok(
  not has_table_privilege('authenticated', 'public.restaurants', 'INSERT'),
  'authenticated callers cannot directly insert restaurants'
);

select ok(
  not has_table_privilege('authenticated', 'public.restaurants', 'UPDATE'),
  'authenticated callers cannot directly update restaurants'
);

select ok(
  not has_table_privilege('authenticated', 'public.restaurants', 'DELETE'),
  'authenticated callers cannot directly delete restaurants'
);

select ok(
  not has_table_privilege('authenticated', 'public.restaurant_members', 'INSERT'),
  'membership INSERT is column-scoped rather than table-wide'
);

select ok(
  not has_table_privilege('authenticated', 'public.restaurant_members', 'UPDATE'),
  'membership UPDATE is column-scoped rather than table-wide'
);

select ok(
  not has_table_privilege('authenticated', 'public.restaurant_members', 'DELETE'),
  'authenticated callers cannot directly delete memberships'
);

select ok(
  has_column_privilege('authenticated', 'public.restaurant_members', 'is_active', 'UPDATE')
  and not has_column_privilege('authenticated', 'public.restaurant_members', 'role', 'UPDATE')
  and not has_column_privilege('authenticated', 'public.restaurant_members', 'user_id', 'UPDATE'),
  'membership updates expose only is_active'
);

select ok(
  not has_table_privilege('authenticated', 'public.categories', 'INSERT')
  and not has_table_privilege('authenticated', 'public.categories', 'UPDATE'),
  'category mutation is column-scoped rather than table-wide'
);

select ok(
  has_column_privilege('authenticated', 'public.categories', 'name', 'UPDATE')
  and has_column_privilege('authenticated', 'public.categories', 'sort_order', 'UPDATE')
  and not has_column_privilege('authenticated', 'public.categories', 'restaurant_id', 'UPDATE'),
  'category updates cannot move a row between tenants'
);

select ok(
  not has_table_privilege('authenticated', 'public.menu_items', 'INSERT')
  and not has_table_privilege('authenticated', 'public.menu_items', 'UPDATE'),
  'menu-item mutation is column-scoped rather than table-wide'
);

select ok(
  has_column_privilege('authenticated', 'public.menu_items', 'price', 'UPDATE')
  and has_column_privilege('authenticated', 'public.menu_items', 'original_price', 'UPDATE')
  and not has_column_privilege('authenticated', 'public.menu_items', 'restaurant_id', 'UPDATE'),
  'menu-item price columns are trigger-protected and tenant identity is immutable'
);

select ok(
  not has_table_privilege('authenticated', 'public.restaurant_tables', 'INSERT')
  and not has_table_privilege('authenticated', 'public.restaurant_tables', 'UPDATE')
  and not has_table_privilege('authenticated', 'public.restaurant_tables', 'DELETE'),
  'authenticated callers cannot directly mutate restaurant tables'
);

select ok(
  not has_function_privilege('public', 'public.enforce_menu_item_price_permission()', 'EXECUTE')
  and not has_function_privilege('anon', 'public.enforce_menu_item_price_permission()', 'EXECUTE')
  and not has_function_privilege('authenticated', 'public.enforce_menu_item_price_permission()', 'EXECUTE')
  and not has_function_privilege('service_role', 'public.enforce_menu_item_price_permission()', 'EXECUTE'),
  'menu price trigger function is not directly callable'
);

select ok(
  to_regprocedure('public.can_deactivate_restaurant_member(uuid)') is not null
  and not coalesce(
    (
      select has_function_privilege('public', p.oid, 'EXECUTE')
      from pg_proc as p
      where p.oid = to_regprocedure('public.can_deactivate_restaurant_member(uuid)')
    ),
    false
  )
  and not coalesce(
    (
      select has_function_privilege('anon', p.oid, 'EXECUTE')
      from pg_proc as p
      where p.oid = to_regprocedure('public.can_deactivate_restaurant_member(uuid)')
    ),
    false
  )
  and coalesce(
    (
      select has_function_privilege('authenticated', p.oid, 'EXECUTE')
      from pg_proc as p
      where p.oid = to_regprocedure('public.can_deactivate_restaurant_member(uuid)')
    ),
    false
  )
  and not coalesce(
    (
      select has_function_privilege('service_role', p.oid, 'EXECUTE')
      from pg_proc as p
      where p.oid = to_regprocedure('public.can_deactivate_restaurant_member(uuid)')
    ),
    false
  ),
  'membership deactivation helper execution is granted only to authenticated callers'
);

select ok(
  to_regprocedure('public.transition_order_status(uuid,public.order_status,public.order_status,text)') is not null
  and has_function_privilege('authenticated', 'public.transition_order_status(uuid,public.order_status,public.order_status,text)', 'EXECUTE')
  and not has_function_privilege('anon', 'public.transition_order_status(uuid,public.order_status,public.order_status,text)', 'EXECUTE'),
  'protected order-status RPC remains authenticated-only'
);

select ok(
  to_regprocedure('public.get_public_menu(text,text)') is not null
  and to_regprocedure('public.create_order(text,text,jsonb,text,text)') is not null,
  'public menu and five-argument order RPCs remain installed'
);

select ok(
  has_function_privilege('anon', 'public.get_public_menu(text,text)', 'EXECUTE')
  and has_function_privilege('anon', 'public.create_order(text,text,jsonb,text,text)', 'EXECUTE'),
  'public QR/menu and order RPC grants remain available'
);

select * from finish();

rollback;
