-- RBAC Phase 1 security hardening.
--
-- Keep override revocation timestamps as actual revocation events. A future
-- revoked_at value would be treated as immediately revoked by the resolver
-- while still occupying the future part of the exclusion range, preventing an
-- immediate replacement. Rejecting future revocations keeps the resolver and
-- the generated effective range consistent.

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
  if new.revoked_at is not null
    and new.revoked_at > current_timestamp then
    raise exception 'revoked_at cannot be in the future'
      using errcode = 'P0001';
  end if;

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

-- These functions are invoked by triggers or by the authenticated server-side
-- context resolver. Remove inherited service_role/PUBLIC execution so their
-- direct RPC surface is the minimum required one.
revoke all on function public.validate_operational_role_permission() from PUBLIC, anon, authenticated, service_role;
revoke all on function public.validate_operational_permission_dependency() from PUBLIC, anon, authenticated, service_role;
revoke all on function public.validate_permission_override() from PUBLIC, anon, authenticated, service_role;

revoke all on function public.is_active_restaurant_member(uuid) from PUBLIC, anon, authenticated, service_role;
revoke all on function public.is_restaurant_member(uuid) from PUBLIC, anon, authenticated, service_role;
revoke all on function public.is_restaurant_manager(uuid) from PUBLIC, anon, authenticated, service_role;
revoke all on function public.is_restaurant_owner(uuid) from PUBLIC, anon, authenticated, service_role;
revoke all on function public.get_effective_permissions(uuid) from PUBLIC, anon, authenticated, service_role;
revoke all on function public.has_effective_permission(uuid, text) from PUBLIC, anon, authenticated, service_role;
revoke all on function public.resolve_staff_context(uuid) from PUBLIC, anon, authenticated, service_role;

grant execute on function public.is_active_restaurant_member(uuid) to authenticated;
grant execute on function public.is_restaurant_member(uuid) to authenticated;
grant execute on function public.is_restaurant_manager(uuid) to authenticated;
grant execute on function public.is_restaurant_owner(uuid) to authenticated;
grant execute on function public.get_effective_permissions(uuid) to authenticated;
grant execute on function public.has_effective_permission(uuid, text) to authenticated;
grant execute on function public.resolve_staff_context(uuid) to authenticated;
