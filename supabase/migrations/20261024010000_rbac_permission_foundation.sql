-- RBAC Phase 1: permission vocabulary, active memberships, overrides, and
-- server-side permission resolution.
--
-- This migration deliberately does not add management endpoints, audit events,
-- order lifecycle RPCs, or the later coordinated grant lockdown.

create extension if not exists btree_gist with schema extensions;

-- Existing memberships remain valid. New rows are explicitly active by default
-- so the current manual provisioning flow keeps its established behavior while
-- the resolver still fails closed for rows that are later deactivated.
alter table public.restaurant_members
  add column is_active boolean;

update public.restaurant_members
set is_active = true
where is_active is null;

alter table public.restaurant_members
  alter column is_active set default true,
  alter column is_active set not null;

create index restaurant_members_active_user_idx
  on public.restaurant_members (user_id, restaurant_id)
  where is_active;

create table public.permission_catalog (
  permission_key text primary key check (
    permission_key = btrim(permission_key)
    and permission_key ~ '^[a-z][a-z0-9]*(\.[a-z][a-z0-9_]*)+$'
  ),
  is_operational boolean not null,
  description text not null check (btrim(description) <> '')
);

create table public.role_permissions (
  role public.member_role not null,
  permission_key text not null
    references public.permission_catalog(permission_key)
    on delete restrict,
  primary key (role, permission_key)
);

create table public.permission_dependencies (
  permission_key text not null
    references public.permission_catalog(permission_key)
    on delete restrict,
  required_permission_key text not null
    references public.permission_catalog(permission_key)
    on delete restrict,
  primary key (permission_key, required_permission_key),
  check (permission_key <> required_permission_key)
);

do $$
begin
  create type public.permission_override_effect as enum ('ALLOW', 'DENY');
exception
  when duplicate_object then null;
end;
$$;

create table public.restaurant_member_permission_overrides (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null
    references public.restaurants(id)
    on delete cascade,
  membership_id uuid not null,
  permission_key text not null
    references public.permission_catalog(permission_key)
    on delete restrict,
  effect public.permission_override_effect not null,
  created_by_membership_id uuid not null,
  created_at timestamptz not null default timezone('utc', now()),
  expires_at timestamptz,
  revoked_at timestamptz,
  revoked_by_membership_id uuid,
  reason text not null check (
    char_length(btrim(reason)) between 1 and 1000
  ),
  effective_window tstzrange generated always as (
    tstzrange(
      created_at,
      case
        when expires_at is null then revoked_at
        when revoked_at is null then expires_at
        else least(expires_at, revoked_at)
      end,
      '[)'
    )
  ) stored,
  foreign key (membership_id, restaurant_id)
    references public.restaurant_members(id, restaurant_id)
    on delete cascade,
  foreign key (created_by_membership_id, restaurant_id)
    references public.restaurant_members(id, restaurant_id)
    on delete restrict,
  foreign key (revoked_by_membership_id, restaurant_id)
    references public.restaurant_members(id, restaurant_id)
    on delete restrict,
  check (expires_at is null or expires_at > created_at),
  check (revoked_at is null or revoked_at > created_at),
  check ((revoked_at is null) = (revoked_by_membership_id is null)
)
);

create index restaurant_member_permission_overrides_lookup_idx
  on public.restaurant_member_permission_overrides (
    membership_id,
    permission_key,
    created_at desc
  );

create index restaurant_member_permission_overrides_restaurant_idx
  on public.restaurant_member_permission_overrides (
    restaurant_id,
    created_at desc
  );

-- A range-based exclusion constraint prevents two effective windows from
-- overlapping without treating an expired or revoked historical row as active.
alter table public.restaurant_member_permission_overrides
  add constraint restaurant_member_permission_overrides_effective_excl
  exclude using gist (
    membership_id with =,
    permission_key with =,
    effective_window with &&
  );

insert into public.permission_catalog (permission_key, is_operational, description)
values
  ('orders.view', true, 'View tenant orders'),
  ('orders.status.advance', true, 'Advance an order through the normal status flow'),
  ('orders.cancel', true, 'Cancel an order'),
  ('menu.view', true, 'View the tenant menu'),
  ('menu.manage', true, 'Manage menu structure and availability'),
  ('menu.price.manage', true, 'Manage menu prices'),
  ('tables.manage', true, 'Manage restaurant tables'),
  ('qr.manage', true, 'Manage QR access'),
  ('staff.view', true, 'View staff memberships'),
  ('staff.invite', true, 'Invite staff'),
  ('staff.deactivate', true, 'Deactivate staff memberships'),
  ('audit.view', true, 'View audit records'),
  ('restaurant.settings.manage', false, 'Reserved: manage restaurant settings'),
  ('staff.role.manage', false, 'Reserved: manage staff roles'),
  ('permissions.manage', false, 'Reserved: manage permission overrides'),
  ('ownership.transfer', false, 'Reserved: transfer restaurant ownership'),
  ('orders.status.override', false, 'Reserved: override normal order transitions'),
  ('audit.admin', false, 'Reserved: administer audit records')
on conflict (permission_key) do nothing;

insert into public.role_permissions (role, permission_key)
values
  ('OWNER', 'orders.view'),
  ('OWNER', 'orders.status.advance'),
  ('OWNER', 'orders.cancel'),
  ('OWNER', 'menu.view'),
  ('OWNER', 'menu.manage'),
  ('OWNER', 'menu.price.manage'),
  ('OWNER', 'tables.manage'),
  ('OWNER', 'qr.manage'),
  ('OWNER', 'staff.view'),
  ('OWNER', 'staff.invite'),
  ('OWNER', 'staff.deactivate'),
  ('OWNER', 'audit.view'),
  ('MANAGER', 'orders.view'),
  ('MANAGER', 'orders.status.advance'),
  ('MANAGER', 'orders.cancel'),
  ('MANAGER', 'menu.view'),
  ('MANAGER', 'menu.manage'),
  ('MANAGER', 'menu.price.manage'),
  ('MANAGER', 'tables.manage'),
  ('MANAGER', 'qr.manage'),
  ('MANAGER', 'staff.view'),
  ('MANAGER', 'staff.invite'),
  ('MANAGER', 'staff.deactivate'),
  ('MANAGER', 'audit.view'),
  ('STAFF', 'orders.view'),
  ('STAFF', 'orders.status.advance')
on conflict (role, permission_key) do nothing;

insert into public.permission_dependencies (permission_key, required_permission_key)
values
  ('orders.status.advance', 'orders.view'),
  ('orders.cancel', 'orders.view'),
  ('menu.manage', 'menu.view'),
  ('menu.price.manage', 'menu.view'),
  ('menu.price.manage', 'menu.manage'),
  ('staff.invite', 'staff.view'),
  ('staff.deactivate', 'staff.view')
on conflict (permission_key, required_permission_key) do nothing;

create or replace function public.validate_operational_role_permission()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not exists (
    select 1
    from public.permission_catalog as pc
    where pc.permission_key = new.permission_key
      and pc.is_operational
  ) then
    raise exception 'Permission is not grantable in Phase 1'
      using errcode = 'P0001';
  end if;

  return new;
end;
$$;

create or replace function public.validate_operational_permission_dependency()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
begin
  if not exists (
    select 1
    from public.permission_catalog as pc
    where pc.permission_key = new.permission_key
      and pc.is_operational
  )
  or not exists (
    select 1
    from public.permission_catalog as pc
    where pc.permission_key = new.required_permission_key
      and pc.is_operational
  ) then
    raise exception 'Permission dependencies must use operational permissions'
      using errcode = 'P0001';
  end if;

  return new;
end;
$$;

create or replace function public.validate_permission_override()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_target_role public.member_role;
  v_target_active boolean;
  v_restaurant_active boolean;
  v_creator_role public.member_role;
  v_creator_active boolean;
  v_revoker_role public.member_role;
  v_revoker_active boolean;
  v_validate_target boolean := false;
begin
  if not exists (
    select 1
    from public.permission_catalog as pc
    where pc.permission_key = new.permission_key
      and pc.is_operational
  ) then
    raise exception 'Permission is not grantable in Phase 1'
      using errcode = 'P0001';
  end if;

  if tg_op = 'INSERT' then
    v_validate_target := true;
  elsif new.restaurant_id is distinct from old.restaurant_id
    or new.membership_id is distinct from old.membership_id
    or new.permission_key is distinct from old.permission_key
    or new.effect is distinct from old.effect
    or new.created_by_membership_id is distinct from old.created_by_membership_id then
    v_validate_target := true;
  end if;

  if v_validate_target then
    select rm.role, rm.is_active, r.is_active
      into v_target_role, v_target_active, v_restaurant_active
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.id = new.membership_id
      and rm.restaurant_id = new.restaurant_id;

    if not found
      or not v_target_active
      or not v_restaurant_active
      or v_target_role not in ('MANAGER', 'STAFF') then
      raise exception 'Permission overrides can target only active MANAGER or STAFF memberships'
        using errcode = 'P0001';
    end if;

    select rm.role, rm.is_active, r.is_active
      into v_creator_role, v_creator_active, v_restaurant_active
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.id = new.created_by_membership_id
      and rm.restaurant_id = new.restaurant_id;

    if not found
      or not v_creator_active
      or not v_restaurant_active
      or v_creator_role not in ('OWNER', 'MANAGER') then
      raise exception 'Permission overrides require an active OWNER or MANAGER creator membership'
        using errcode = 'P0001';
    end if;
  end if;

  if new.revoked_by_membership_id is not null then
    select rm.role, rm.is_active, r.is_active
      into v_revoker_role, v_revoker_active, v_restaurant_active
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.id = new.revoked_by_membership_id
      and rm.restaurant_id = new.restaurant_id;

    if not found
      or not v_revoker_active
      or not v_restaurant_active
      or v_revoker_role not in ('OWNER', 'MANAGER') then
      raise exception 'Permission overrides require an active OWNER or MANAGER revoker membership'
        using errcode = 'P0001';
    end if;
  end if;

  return new;
end;
$$;

create trigger role_permissions_operational_check
before insert or update on public.role_permissions
for each row execute function public.validate_operational_role_permission();

create trigger permission_dependencies_operational_check
before insert or update on public.permission_dependencies
for each row execute function public.validate_operational_permission_dependency();

create trigger permission_overrides_validation
before insert or update on public.restaurant_member_permission_overrides
for each row execute function public.validate_permission_override();

create or replace function public.is_active_restaurant_member(p_restaurant_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.restaurant_id = p_restaurant_id
      and rm.user_id = auth.uid()
      and rm.is_active
      and r.is_active
  );
$$;

create or replace function public.is_restaurant_member(p_restaurant_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select public.is_active_restaurant_member(p_restaurant_id);
$$;

create or replace function public.is_restaurant_manager(p_restaurant_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.restaurant_id = p_restaurant_id
      and rm.user_id = auth.uid()
      and rm.is_active
      and r.is_active
      and rm.role in ('OWNER', 'MANAGER')
  );
$$;

create or replace function public.is_restaurant_owner(p_restaurant_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.restaurant_id = p_restaurant_id
      and rm.user_id = auth.uid()
      and rm.is_active
      and r.is_active
      and rm.role = 'OWNER'
  );
$$;

create or replace function public.get_effective_permissions(p_restaurant_id uuid)
returns table(permission_key text)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
with recursive membership as (
  select rm.id, rm.role
  from public.restaurant_members as rm
  join public.restaurants as r
    on r.id = rm.restaurant_id
  where rm.restaurant_id = p_restaurant_id
    and rm.user_id = auth.uid()
    and rm.is_active
    and r.is_active
), direct_permissions as (
  select
    pc.permission_key,
    case
      when m.role = 'OWNER' then exists (
        select 1
        from public.role_permissions as rp
        where rp.role = m.role
          and rp.permission_key = pc.permission_key
      )
      else coalesce(
        (
          select o.effect = 'ALLOW'::public.permission_override_effect
          from public.restaurant_member_permission_overrides as o
          where o.membership_id = m.id
            and o.permission_key = pc.permission_key
            and o.created_at <= now()
            and o.revoked_at is null
            and (o.expires_at is null or o.expires_at > now())
          order by o.created_at desc
          limit 1
        ),
        exists (
          select 1
          from public.role_permissions as rp
          where rp.role = m.role
            and rp.permission_key = pc.permission_key
        )
      )
    end as directly_allowed
  from membership as m
  cross join public.permission_catalog as pc
  where pc.is_operational
), dependency_closure(permission_key, required_permission_key) as (
  select pd.permission_key, pd.required_permission_key
  from public.permission_dependencies as pd

  union

  select dc.permission_key, pd.required_permission_key
  from dependency_closure as dc
  join public.permission_dependencies as pd
    on pd.permission_key = dc.required_permission_key
)
select dp.permission_key
from direct_permissions as dp
where dp.directly_allowed
  and not exists (
    select 1
    from dependency_closure as dc
    where dc.permission_key = dp.permission_key
      and not exists (
        select 1
        from direct_permissions as required_permission
        where required_permission.permission_key = dc.required_permission_key
          and required_permission.directly_allowed
      )
  )
order by dp.permission_key;
$$;

create or replace function public.has_effective_permission(
  p_restaurant_id uuid,
  p_permission_key text
)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.get_effective_permissions(p_restaurant_id) as ep
    where ep.permission_key = p_permission_key
  );
$$;

create or replace function public.resolve_staff_context(p_restaurant_id uuid default null)
returns table (
  resolution_status text,
  user_id uuid,
  membership_id uuid,
  restaurant_id uuid,
  restaurant_name text,
  currency text,
  role public.member_role,
  effective_permissions text[]
)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_membership_count integer;
  v_membership record;
  v_permissions text[];
begin
  if v_user_id is null then
    return query
    select
      'unauthenticated'::text,
      null::uuid,
      null::uuid,
      null::uuid,
      null::text,
      null::text,
      null::public.member_role,
      '{}'::text[];
    return;
  end if;

  if p_restaurant_id is null then
    select count(*)::integer
      into v_membership_count
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.user_id = v_user_id
      and rm.is_active
      and r.is_active;

    if v_membership_count = 0 then
      return query
      select
        case when exists (
          select 1
          from public.restaurant_members as rm
          where rm.user_id = v_user_id
        ) then 'inactive' else 'unassigned' end,
        null::uuid,
        null::uuid,
        null::uuid,
        null::text,
        null::text,
        null::public.member_role,
        '{}'::text[];
      return;
    end if;

    if v_membership_count > 1 then
      return query
      select
        'ambiguous'::text,
        v_user_id,
        null::uuid,
        null::uuid,
        null::text,
        null::text,
        null::public.member_role,
        '{}'::text[];
      return;
    end if;

    select rm.id, rm.restaurant_id, r.name, r.currency, rm.role
      into v_membership
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.user_id = v_user_id
      and rm.is_active
      and r.is_active;
  else
    select rm.id, rm.restaurant_id, r.name, r.currency, rm.role
      into v_membership
    from public.restaurant_members as rm
    join public.restaurants as r
      on r.id = rm.restaurant_id
    where rm.user_id = v_user_id
      and rm.restaurant_id = p_restaurant_id
      and rm.is_active
      and r.is_active;

    if not found then
      return query
      select
        case when exists (
          select 1
          from public.restaurant_members as rm
          left join public.restaurants as r
            on r.id = rm.restaurant_id
          where rm.user_id = v_user_id
            and rm.restaurant_id = p_restaurant_id
            and (not rm.is_active or coalesce(not r.is_active, false))
        ) then 'inactive' else 'unassigned' end,
        null::uuid,
        null::uuid,
        null::uuid,
        null::text,
        null::text,
        null::public.member_role,
        '{}'::text[];
      return;
    end if;
  end if;

  select coalesce(
    array_agg(ep.permission_key order by ep.permission_key),
    '{}'::text[]
  )
    into v_permissions
  from public.get_effective_permissions(v_membership.restaurant_id) as ep;

  return query
  select
    'ok'::text,
    v_user_id,
    v_membership.id,
    v_membership.restaurant_id,
    v_membership.name,
    v_membership.currency,
    v_membership.role,
    v_permissions;
end;
$$;

-- These tables are resolver backing data, not a browser-facing management API.
-- Keep them behind the database functions until a later audited management
-- surface is designed and tested.
alter table public.permission_catalog enable row level security;
alter table public.role_permissions enable row level security;
alter table public.permission_dependencies enable row level security;
alter table public.restaurant_member_permission_overrides enable row level security;

revoke all on public.permission_catalog,
  public.role_permissions,
  public.permission_dependencies,
  public.restaurant_member_permission_overrides
from public, anon, authenticated;

revoke all on function public.validate_operational_role_permission() from public;
revoke all on function public.validate_operational_permission_dependency() from public;
revoke all on function public.validate_permission_override() from public;
revoke all on function public.is_active_restaurant_member(uuid) from public;
revoke all on function public.is_restaurant_member(uuid) from public;
revoke all on function public.is_restaurant_manager(uuid) from public;
revoke all on function public.is_restaurant_owner(uuid) from public;
revoke all on function public.get_effective_permissions(uuid) from public;
revoke all on function public.has_effective_permission(uuid, text) from public;
revoke all on function public.resolve_staff_context(uuid) from public;

grant execute on function public.is_active_restaurant_member(uuid) to authenticated;
grant execute on function public.is_restaurant_member(uuid) to authenticated;
grant execute on function public.is_restaurant_manager(uuid) to authenticated;
grant execute on function public.is_restaurant_owner(uuid) to authenticated;
grant execute on function public.get_effective_permissions(uuid) to authenticated;
grant execute on function public.has_effective_permission(uuid, text) to authenticated;
grant execute on function public.resolve_staff_context(uuid) to authenticated;
