-- M6: invitation listings must not be available to STAFF, even when a custom
-- staff.view permission override exists. Enforce the role restriction in the
-- database function itself.

begin;

create or replace function public.list_staff_invitations(
  p_actor_user_id uuid,
  p_restaurant_id uuid
)
returns table (
  invitation_id uuid,
  email_normalized text,
  role public.member_role,
  status text,
  created_at timestamptz,
  expires_at timestamptz,
  revoked_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
begin
  if p_actor_user_id is null then
    raise exception 'Staff actor is required'
      using errcode = '42501';
  end if;

  if p_restaurant_id is null then
    raise exception 'Invalid staff invitation request'
      using errcode = 'P0001';
  end if;

  if not exists (
    select 1
    from public.staff_actor_membership(
      p_actor_user_id,
      p_restaurant_id
    )
    where role in ('OWNER', 'MANAGER')
  )
  or not exists (
    select 1
    from public.staff_effective_permissions_for(
      p_actor_user_id,
      p_restaurant_id
    ) as ep
    where ep.permission_key = 'staff.view'
  ) then
    raise exception 'You are not authorized to view staff invitations'
      using errcode = '42501';
  end if;

  return query
  select
    si.id,
    si.email_normalized,
    si.role,
    si.status::text,
    si.created_at,
    si.expires_at,
    si.revoked_at
  from public.staff_invitations as si
  where si.restaurant_id = p_restaurant_id
  order by si.created_at desc, si.id;
end;
$$;

revoke all on function public.list_staff_invitations(uuid, uuid)
  from public, anon, authenticated, service_role;
grant execute on function public.list_staff_invitations(uuid, uuid)
  to service_role;

commit;