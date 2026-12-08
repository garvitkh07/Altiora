-- M6: secure compensation path for failed invitation email delivery.
-- The invitation is removed so it cannot remain as an unusable pending row,
-- while an append-only EMAIL_FAILED audit event preserves the historical
-- reference.

begin;

create or replace function public.compensate_staff_invitation_email_failure(
  p_actor_user_id uuid,
  p_invitation_id uuid
)
returns void
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_invitation public.staff_invitations%rowtype;
  v_actor_membership public.restaurant_members%rowtype;
begin
  if p_actor_user_id is null or p_invitation_id is null then
    raise exception 'Invalid staff invitation request'
      using errcode = 'P0001';
  end if;

  select si.*
    into v_invitation
  from public.staff_invitations as si
  where si.id = p_invitation_id
  for update;

  if not found then
    raise exception 'Staff invitation was not found'
      using errcode = 'P0001';
  end if;

  select rm.*
    into v_actor_membership
  from public.restaurant_members as rm
  join public.restaurants as r
    on r.id = rm.restaurant_id
  where rm.restaurant_id = v_invitation.restaurant_id
    and rm.user_id = p_actor_user_id
    and rm.is_active
    and r.is_active
  for update;

  if not found
    or v_actor_membership.role not in ('OWNER', 'MANAGER')
    or not exists (
      select 1
      from public.staff_effective_permissions_for(
        p_actor_user_id,
        v_invitation.restaurant_id
      ) as ep
      where ep.permission_key = 'staff.invite'
    ) then
    raise exception 'You are not authorized to compensate this staff invitation'
      using errcode = '42501';
  end if;

  if v_invitation.status <> 'PENDING' then
    raise exception 'Only pending staff invitations can be compensated'
      using errcode = 'P0001';
  end if;

  delete from public.staff_invitations
  where id = v_invitation.id;

  insert into public.staff_invitation_events (
    invitation_id,
    restaurant_id,
    event_type,
    actor_membership_id,
    metadata
  ) values (
    v_invitation.id,
    v_invitation.restaurant_id,
    'EMAIL_FAILED',
    v_actor_membership.id,
    jsonb_build_object('compensated', true)
  );
end;
$$;

revoke all on function public.compensate_staff_invitation_email_failure(uuid, uuid)
  from public, anon, authenticated, service_role;
grant execute on function public.compensate_staff_invitation_email_failure(uuid, uuid)
  to service_role;

commit;