-- M2 — Server-only staff invitation entry points.
--
-- The invitation RPCs previously authorized through auth.uid(), which meant the
-- caller's own JWT had to be forwarded from the server. That is incompatible
-- with a server-only automation path: the browser session is verified by the
-- Next.js server, and the database must instead authorize an explicit actor id
-- that only trusted server code can supply. This migration therefore replaces
-- the three auth.uid()-keyed entry points with actor-keyed ones and adds the
-- read-only listing entry point.
--
-- Privilege model
-- ---------------
-- The sb_secret_ key maps to the project-level service_role, which keeps broad
-- privileges (BYPASSRLS and table DML) unless PostgreSQL itself removes them.
-- It is not a function-scoped credential. This migration makes the database,
-- not the key, the boundary:
--   * the four invitation RPCs are executable by service_role and nobody else;
--   * service_role loses all direct privileges on public.staff_invitations, so
--     the only reachable invitation surface is the audited procedures;
--   * the actor-aware helpers from M1 stay unexecutable by every API role.
-- service_role still holds BYPASSRLS for the rest of the project; that is a
-- project-wide property of the credential and is not narrowed here.
--
-- Actor ids are a trusted-server input only. They must never be read from a
-- request body, query string, header supplied by the browser, or email link.
-- Every entry point rejects a NULL actor and re-derives identity, membership,
-- role, tenant and effective permission from the database.
--
-- Locking: M1's staff_actor_membership() is STABLE and takes no row locks, so
-- the mutating procedures keep their explicit SELECT ... FOR UPDATE on the
-- actor membership and invitation rows. Acceptance therefore stays atomic:
-- the invitation row lock serializes competing accepts, exactly one transition
-- to ACCEPTED commits, and the membership insert is additionally protected by
-- the (restaurant_id, user_id) uniqueness constraint.

begin;

-- Old signatures cannot be replaced in place, and dropping them also drops
-- their authenticated EXECUTE grants. The explicit revokes keep the intent
-- visible even though the DROP is what removes the ACL entries.
revoke all on function public.create_staff_invitation(
  uuid, text, public.member_role, text, timestamptz
) from public, anon, authenticated, service_role;
revoke all on function public.accept_staff_invitation(text)
  from public, anon, authenticated, service_role;
revoke all on function public.revoke_staff_invitation(uuid)
  from public, anon, authenticated, service_role;

drop function public.create_staff_invitation(
  uuid, text, public.member_role, text, timestamptz
);
drop function public.accept_staff_invitation(text);
drop function public.revoke_staff_invitation(uuid);

create or replace function public.create_staff_invitation(
  p_actor_user_id uuid,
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
  if p_actor_user_id is null then
    raise exception 'Staff actor is required'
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

  -- Explicit row lock: the M1 helper is read-only and must not replace this.
  select rm.*
    into v_actor_membership
  from public.restaurant_members as rm
  join public.restaurants as r
    on r.id = rm.restaurant_id
  where rm.restaurant_id = p_restaurant_id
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
        p_restaurant_id
      ) as ep
      where ep.permission_key = 'staff.invite'
    ) then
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

create or replace function public.accept_staff_invitation(
  p_actor_user_id uuid,
  p_token_hash text
)
returns table (
  membership_id uuid,
  restaurant_id uuid,
  role public.member_role
)
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_invitation public.staff_invitations%rowtype;
  v_user_email text;
  v_email_confirmed_at timestamptz;
  v_restaurant_active boolean;
  v_existing_membership_id uuid;
  v_membership_id uuid;
begin
  if p_actor_user_id is null then
    raise exception 'Staff actor is required'
      using errcode = '42501';
  end if;

  if p_token_hash is null
    or p_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid staff invitation'
      using errcode = 'P0001';
  end if;

  -- Explicit row lock: serializes concurrent acceptance of the same token.
  select si.*
    into v_invitation
  from public.staff_invitations as si
  where si.token_hash = p_token_hash
  for update;

  if not found then
    raise exception 'Invalid staff invitation'
      using errcode = 'P0001';
  end if;

  if v_invitation.status = 'ACCEPTED' then
    raise exception 'Staff invitation has already been accepted'
      using errcode = 'P0001';
  elsif v_invitation.status = 'REVOKED' then
    raise exception 'Staff invitation has been revoked'
      using errcode = 'P0001';
  elsif v_invitation.status = 'EXPIRED'
    or v_invitation.expires_at <= current_timestamp then
    -- Keep the rejection atomic. A raised exception rolls back any preceding
    -- update in this transaction; the next creation for this email will
    -- materialize the expired state before checking pending uniqueness.
    raise exception 'Staff invitation has expired'
      using errcode = 'P0001';
  end if;

  select u.email, u.email_confirmed_at
    into v_user_email, v_email_confirmed_at
  from auth.users as u
  where u.id = p_actor_user_id;

  if not found or v_user_email is null then
    raise exception 'Authenticated user email could not be verified'
      using errcode = '42501';
  end if;

  if v_email_confirmed_at is null then
    raise exception 'Email verification is required before accepting this invitation'
      using errcode = '42501';
  end if;

  if lower(btrim(v_user_email)) <> v_invitation.email_normalized then
    raise exception 'Invitation email does not match the authenticated user'
      using errcode = '42501';
  end if;

  select r.is_active
    into v_restaurant_active
  from public.restaurants as r
  where r.id = v_invitation.restaurant_id;

  if not found or not v_restaurant_active then
    raise exception 'Invitation restaurant is inactive'
      using errcode = 'P0001';
  end if;

  select rm.id
    into v_existing_membership_id
  from public.restaurant_members as rm
  where rm.restaurant_id = v_invitation.restaurant_id
    and rm.user_id = p_actor_user_id
  for update;

  if found then
    raise exception 'User already has a membership in this restaurant'
      using errcode = 'P0001';
  end if;

  begin
    insert into public.restaurant_members (
      restaurant_id,
      user_id,
      role,
      is_active
    )
    values (
      v_invitation.restaurant_id,
      p_actor_user_id,
      v_invitation.role,
      true
    )
    returning id into v_membership_id;
  exception
    when unique_violation then
      raise exception 'User already has a membership in this restaurant'
        using errcode = 'P0001';
  end;

  update public.staff_invitations as si
  set status = 'ACCEPTED',
      accepted_at = current_timestamp,
      accepted_by_user_id = p_actor_user_id
  where si.id = v_invitation.id
    and si.status = 'PENDING';

  if not found then
    raise exception 'Staff invitation could not be accepted'
      using errcode = 'P0001';
  end if;

  return query
  select
    v_membership_id,
    v_invitation.restaurant_id,
    v_invitation.role;
end;
$$;

create or replace function public.revoke_staff_invitation(
  p_actor_user_id uuid,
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
  if p_actor_user_id is null then
    raise exception 'Staff actor is required'
      using errcode = '42501';
  end if;

  if p_invitation_id is null then
    raise exception 'Invalid staff invitation'
      using errcode = 'P0001';
  end if;

  -- Lock order is preserved: invitation first, then the actor membership.
  select si.*
    into v_invitation
  from public.staff_invitations as si
  where si.id = p_invitation_id
  for update;

  if not found then
    raise exception 'Staff invitation was not found'
      using errcode = 'P0001';
  end if;

  -- Explicit row lock: the M1 helper is read-only and must not replace this.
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
    or v_actor_membership.role <> 'OWNER'
    or not exists (
      select 1
      from public.staff_effective_permissions_for(
        p_actor_user_id,
        v_invitation.restaurant_id
      ) as ep
      where ep.permission_key = 'staff.invite'
    ) then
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

-- Read-only listing for the invitation management screen. Tenant-scoped by the
-- explicit restaurant id and gated on the effective staff.view permission.
-- Token hashes are never part of the result type, and the enum status is cast
-- to text because the status type's USAGE is revoked from the API roles.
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
  ) or not exists (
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

-- Revoke before granting: the four entry points are service_role-only.
revoke all on function public.create_staff_invitation(
  uuid, uuid, text, public.member_role, text, timestamptz
) from public, anon, authenticated, service_role;
revoke all on function public.accept_staff_invitation(uuid, text)
  from public, anon, authenticated, service_role;
revoke all on function public.revoke_staff_invitation(uuid, uuid)
  from public, anon, authenticated, service_role;
revoke all on function public.list_staff_invitations(uuid, uuid)
  from public, anon, authenticated, service_role;

grant execute on function public.create_staff_invitation(
  uuid, uuid, text, public.member_role, text, timestamptz
) to service_role;
grant execute on function public.accept_staff_invitation(uuid, text)
  to service_role;
grant execute on function public.revoke_staff_invitation(uuid, uuid)
  to service_role;
grant execute on function public.list_staff_invitations(uuid, uuid)
  to service_role;

-- The invitation table is not a REST resource for any role. service_role keeps
-- BYPASSRLS project-wide, so the grant removal is what makes direct table access
-- fail even for the secret key. Only the SECURITY DEFINER procedures above may
-- read or write these rows.
revoke all on public.staff_invitations
  from public, anon, authenticated, service_role;

commit;
