-- Qualify invitation-table columns whose names overlap with RETURNS TABLE
-- output variables in PL/pgSQL. This is a forward-only correction to the
-- already-applied invitation foundation migration.

create or replace function public.create_staff_invitation(
  p_restaurant_id uuid,
  p_email_normalized text,
  p_role public.member_role,
  p_token_hash text,
  p_expires_at timestamptz
)
returns table (
  invitation_id uuid,
  restaurant_id uuid,
  email_normalized text,
  role public.member_role,
  expires_at timestamptz
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_actor_membership public.restaurant_members%rowtype;
  v_email text := lower(btrim(p_email_normalized));
  v_invitation_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Staff authentication is required'
      using errcode = '42501';
  end if;

  if p_restaurant_id is null
    or v_email = ''
    or position('@' in v_email) < 2
    or p_role is null
    or p_role not in ('MANAGER', 'STAFF') then
    raise exception 'Invalid staff invitation request'
      using errcode = 'P0001';
  end if;

  if p_token_hash is null
    or p_token_hash !~ '^[0-9a-f]{64}$'
    or p_expires_at is null
    or p_expires_at <= current_timestamp then
    raise exception 'Invalid staff invitation token or expiry'
      using errcode = 'P0001';
  end if;

  select rm.*
    into v_actor_membership
  from public.restaurant_members as rm
  join public.restaurants as r
    on r.id = rm.restaurant_id
  where rm.restaurant_id = p_restaurant_id
    and rm.user_id = auth.uid()
    and rm.is_active
    and r.is_active
  for update;

  if not found
    or v_actor_membership.role not in ('OWNER', 'MANAGER')
    or not public.has_effective_permission(p_restaurant_id, 'staff.invite') then
    raise exception 'You are not authorized to create staff invitations'
      using errcode = '42501';
  end if;

  if v_actor_membership.role = 'MANAGER' and p_role <> 'STAFF' then
    raise exception 'MANAGER callers may invite STAFF only'
      using errcode = '42501';
  end if;

  update public.staff_invitations as si
  set status = 'EXPIRED'
  where si.restaurant_id = p_restaurant_id
    and si.email_normalized = v_email
    and si.status = 'PENDING'
    and si.expires_at <= current_timestamp;

  begin
    insert into public.staff_invitations (
      restaurant_id,
      email_normalized,
      role,
      token_hash,
      expires_at,
      created_by_membership_id
    )
    values (
      p_restaurant_id,
      v_email,
      p_role,
      p_token_hash,
      p_expires_at,
      v_actor_membership.id
    )
    returning id into v_invitation_id;
  exception
    when unique_violation then
      raise exception 'A pending staff invitation already exists for this restaurant and email'
        using errcode = '23505';
  end;

  return query
  select
    v_invitation_id,
    p_restaurant_id,
    v_email,
    p_role,
    p_expires_at;
end;
$$;

create or replace function public.revoke_staff_invitation(
  p_invitation_id uuid
)
returns table (
  invitation_id uuid,
  status text,
  revoked_at timestamptz
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_invitation public.staff_invitations%rowtype;
  v_actor_membership public.restaurant_members%rowtype;
  v_revoked_at timestamptz;
begin
  if auth.uid() is null then
    raise exception 'Staff authentication is required'
      using errcode = '42501';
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
    and rm.user_id = auth.uid()
    and rm.is_active
    and r.is_active
  for update;

  if not found
    or v_actor_membership.role <> 'OWNER'
    or not public.has_effective_permission(v_invitation.restaurant_id, 'staff.invite') then
    raise exception 'You are not authorized to revoke this staff invitation'
      using errcode = '42501';
  end if;

  if v_invitation.status = 'PENDING'
    and v_invitation.expires_at <= current_timestamp then
    raise exception 'Staff invitation has expired'
      using errcode = 'P0001';
  end if;

  if v_invitation.status <> 'PENDING' then
    raise exception 'Only pending staff invitations can be revoked'
      using errcode = 'P0001';
  end if;

  v_revoked_at := current_timestamp;

  update public.staff_invitations as si
  set status = 'REVOKED',
      revoked_at = v_revoked_at,
      revoked_by_membership_id = v_actor_membership.id
  where si.id = v_invitation.id
    and si.status = 'PENDING';

  if not found then
    raise exception 'Staff invitation could not be revoked'
      using errcode = 'P0001';
  end if;

  return query
  select v_invitation.id, 'REVOKED'::text, v_revoked_at;
end;
$$;

revoke all on function public.create_staff_invitation(
  uuid, text, public.member_role, text, timestamptz
) from public, anon, authenticated, service_role;
revoke all on function public.revoke_staff_invitation(uuid)
  from public, anon, authenticated, service_role;

grant execute on function public.create_staff_invitation(
  uuid, text, public.member_role, text, timestamptz
) to authenticated;
grant execute on function public.revoke_staff_invitation(uuid)
  to authenticated;
