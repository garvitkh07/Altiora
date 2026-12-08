-- M1 — Actor-aware permission resolver for the staff invitation system.
--
-- Why this migration exists
-- ------------------------
-- The invitation RPCs must authorize a server-verified actor on behalf of a
-- request whose credentials are not the actor's own JWT. They therefore need
-- the effective-permission calculation and the membership lookup keyed on an
-- explicit actor id instead of auth.uid(). This migration is purely additive:
-- it extracts the existing calculation, and leaves every browser-facing
-- signature, role default and lock in place.
--
-- Privilege model (read this before granting anything)
-- ---------------------------------------------------
-- A Supabase secret key (sb_secret_...) is a *project-level* credential. It
-- authenticates as the service_role database role, which keeps the broad
-- privileges it already has (BYPASSRLS plus table DML on this project). It is
-- NOT a function-scoped credential: handing it to an HTTP client, a browser, an
-- edge cache or a log line is equivalent to handing over the database. Its only
-- safe home is a server-only module, and the invariants it must satisfy are
-- enforced in PostgreSQL (explicit actor checks), not by the key's scope.
--
-- Consequently the actor-aware helpers added here are deliberately *not*
-- callable by service_role (or anon, authenticated or PUBLIC). They have no
-- EXECUTE grants at all. The owner, postgres, retains implicit rights, so the
-- SECURITY DEFINER RPCs that run as the function owner can call them, while the
-- PostgREST surface cannot. An authenticated caller can never pass a forged
-- actor id, because the only reachable entry points keep taking auth.uid().
--
-- The read helpers take no row locks. Callers that require serialization (the
-- invitation RPCs' existing `for update` membership and invitation selects)
-- keep owning that discipline themselves; extraction must not silently move or
-- drop a lock.
--
-- Forward only: no historical migration is edited and no existing signature is
-- replaced by a different parameter list.

begin;

-- Effective permissions for an explicit actor. Body is the existing recursive
-- calculation verbatim, with auth.uid() replaced by p_actor_user_id.
create or replace function public.staff_effective_permissions_for(
  p_actor_user_id uuid,
  p_restaurant_id uuid
)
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
  where p_actor_user_id is not null
    and p_restaurant_id is not null
    and rm.restaurant_id = p_restaurant_id
    and rm.user_id = p_actor_user_id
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

-- Active membership/role for an explicit actor. Returns zero rows for an
-- unknown actor, an inactive membership, an inactive restaurant or a
-- cross-tenant restaurant id, matching the resolver's fail-closed semantics.
-- It intentionally exposes no invitation or override data.
create or replace function public.staff_actor_membership(
  p_actor_user_id uuid,
  p_restaurant_id uuid
)
returns table(
  membership_id uuid,
  restaurant_id uuid,
  user_id uuid,
  role public.member_role
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select rm.id, rm.restaurant_id, rm.user_id, rm.role
  from public.restaurant_members as rm
  join public.restaurants as r
    on r.id = rm.restaurant_id
  where p_actor_user_id is not null
    and p_restaurant_id is not null
    and rm.restaurant_id = p_restaurant_id
    and rm.user_id = p_actor_user_id
    and rm.is_active
    and r.is_active;
$$;

-- Preserved browser-facing adapter: identity still comes from auth.uid() and
-- never from a request parameter.
create or replace function public.get_effective_permissions(p_restaurant_id uuid)
returns table(permission_key text)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select ep.permission_key
  from public.staff_effective_permissions_for(auth.uid(), p_restaurant_id) as ep
  order by ep.permission_key;
$$;

-- Preserved browser-facing adapter, same authorization input as before.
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
    from public.staff_effective_permissions_for(auth.uid(), p_restaurant_id) as ep
    where ep.permission_key = p_permission_key
  );
$$;

-- The actor-aware helpers are internal. No API role may execute them, so a
-- forged actor id cannot be exercised through PostgREST even though the
-- functions live in the exposed schema.
revoke all on function public.staff_effective_permissions_for(uuid, uuid)
  from public, anon, authenticated, service_role;
revoke all on function public.staff_actor_membership(uuid, uuid)
  from public, anon, authenticated, service_role;

-- Restate the existing adapter grants so the privilege set is explicit rather
-- than inherited from a previous migration.
revoke all on function public.get_effective_permissions(uuid)
  from public, anon, service_role;
revoke all on function public.has_effective_permission(uuid, text)
  from public, anon, service_role;

grant execute on function public.get_effective_permissions(uuid) to authenticated;
grant execute on function public.has_effective_permission(uuid, text) to authenticated;

commit;
