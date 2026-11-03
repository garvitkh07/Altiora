-- Harden membership lifecycle semantics at the direct REST boundary.
--
-- There is no approved invitation/acceptance workflow in the current
-- application. Disable direct membership INSERT rather than allowing a client
-- to attach an arbitrary existing auth.users row to a restaurant.
--
-- Deactivation is intentionally narrower than the staff.deactivate permission:
-- MANAGER callers may deactivate STAFF only; OWNER callers may deactivate
-- STAFF or MANAGER; OWNER targets and self-deactivation are always rejected.
-- Reactivation is not part of this direct path.

create or replace function public.can_deactivate_restaurant_member(
  p_membership_id uuid
)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.restaurant_members as target_membership
    join public.restaurants as target_restaurant
      on target_restaurant.id = target_membership.restaurant_id
    join public.restaurant_members as actor_membership
      on actor_membership.restaurant_id = target_membership.restaurant_id
     and actor_membership.user_id = auth.uid()
    where target_membership.id = p_membership_id
      and target_membership.is_active
      and target_restaurant.is_active
      and actor_membership.is_active
      and target_membership.user_id <> auth.uid()
      and public.has_effective_permission(
        target_membership.restaurant_id,
        'staff.deactivate'
      )
      and actor_membership.role in ('OWNER', 'MANAGER')
      and (
        target_membership.role = 'STAFF'
        or (
          actor_membership.role = 'OWNER'
          and target_membership.role = 'MANAGER'
        )
      )
  );
$$;

revoke all on function public.can_deactivate_restaurant_member(uuid)
  from public, anon, authenticated, service_role;

drop policy if exists restaurant_members_staff_invite
  on public.restaurant_members;

drop policy if exists restaurant_members_staff_deactivate
  on public.restaurant_members;

-- No direct INSERT policy remains until a protected invitation/acceptance
-- workflow exists. The permission remains in the catalogue for that future
-- workflow and is not treated as authorization to trust client user_id input.
revoke insert on public.restaurant_members from authenticated;
revoke insert (
  restaurant_id,
  user_id,
  role,
  is_active
) on public.restaurant_members from authenticated;

create policy restaurant_members_staff_deactivate
on public.restaurant_members for update
to authenticated
using (
  public.can_deactivate_restaurant_member(id)
)
with check (
  not is_active
);
