-- Secure staff invitation foundation.
--
-- Invitation rows are deliberately not a browser-facing table API. The only
-- authenticated write paths are the security-definer procedures below. Raw
-- invitation tokens never enter this table; callers provide a lowercase
-- SHA-256 hex digest instead.

do $$
begin
  create type public.staff_invitation_status as enum (
    'PENDING',
    'ACCEPTED',
    'REVOKED',
    'EXPIRED'
  );
exception
  when duplicate_object then null;
end;
$$;

create table public.staff_invitations (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null
    references public.restaurants(id)
    on delete cascade,
  email_normalized text not null check (
    email_normalized = lower(btrim(email_normalized))
    and btrim(email_normalized) <> ''
  ),
  role public.member_role not null check (role in ('MANAGER', 'STAFF')),
  token_hash text not null check (
    token_hash ~ '^[0-9a-f]{64}$'
  ),
  status public.staff_invitation_status not null default 'PENDING',
  expires_at timestamptz not null,
  created_at timestamptz not null default timezone('utc', now()),
  created_by_membership_id uuid not null,
  accepted_at timestamptz,
  accepted_by_user_id uuid
    references auth.users(id)
    on delete set null,
  revoked_at timestamptz,
  revoked_by_membership_id uuid,
  constraint staff_invitations_created_by_membership_fk
    foreign key (created_by_membership_id, restaurant_id)
    references public.restaurant_members(id, restaurant_id)
    on delete restrict,
  constraint staff_invitations_revoked_by_membership_fk
    foreign key (revoked_by_membership_id, restaurant_id)
    references public.restaurant_members(id, restaurant_id)
    on delete restrict,
  constraint staff_invitations_expiry_after_creation_check
    check (expires_at > created_at),
  constraint staff_invitations_status_timestamps_check
    check (
      (status = 'PENDING'
        and accepted_at is null
        and accepted_by_user_id is null
        and revoked_at is null
        and revoked_by_membership_id is null)
      or (status = 'ACCEPTED'
        and accepted_at is not null
        and revoked_at is null
        and revoked_by_membership_id is null)
      or (status = 'REVOKED'
        and accepted_at is null
        and accepted_by_user_id is null
        and revoked_at is not null
        and revoked_by_membership_id is not null)
      or (status = 'EXPIRED'
        and accepted_at is null
        and accepted_by_user_id is null
        and revoked_at is null
        and revoked_by_membership_id is null)
    )
);

create unique index staff_invitations_pending_restaurant_email_uidx
  on public.staff_invitations (restaurant_id, email_normalized)
  where status = 'PENDING';

create index staff_invitations_restaurant_status_expiry_idx
  on public.staff_invitations (restaurant_id, status, expires_at desc);

create index staff_invitations_creator_created_idx
  on public.staff_invitations (created_by_membership_id, created_at desc);

alter table public.staff_invitations enable row level security;

revoke all on public.staff_invitations
  from public, anon, authenticated;

revoke usage on type public.staff_invitation_status
  from public, anon, authenticated, service_role;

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

  -- Expiry is materialized before the pending uniqueness check so an old
  -- invitation does not block a fresh invitation forever.
  update public.staff_invitations
  set status = 'EXPIRED'
  where restaurant_id = p_restaurant_id
    and email_normalized = v_email
    and status = 'PENDING'
    and expires_at <= current_timestamp;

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
  if auth.uid() is null then
    raise exception 'Staff authentication is required'
      using errcode = '42501';
  end if;

  if p_token_hash is null
    or p_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid staff invitation'
      using errcode = 'P0001';
  end if;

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
  where u.id = auth.uid();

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
    and rm.user_id = auth.uid()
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
      auth.uid(),
      v_invitation.role,
      true
    )
    returning id into v_membership_id;
  exception
    when unique_violation then
      raise exception 'User already has a membership in this restaurant'
        using errcode = 'P0001';
  end;

  update public.staff_invitations
  set status = 'ACCEPTED',
      accepted_at = current_timestamp,
      accepted_by_user_id = auth.uid()
  where id = v_invitation.id
    and status = 'PENDING';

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

  update public.staff_invitations
  set status = 'REVOKED',
      revoked_at = v_revoked_at,
      revoked_by_membership_id = v_actor_membership.id
  where id = v_invitation.id
    and status = 'PENDING';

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
revoke all on function public.accept_staff_invitation(text)
  from public, anon, authenticated, service_role;
revoke all on function public.revoke_staff_invitation(uuid)
  from public, anon, authenticated, service_role;

grant execute on function public.create_staff_invitation(
  uuid, text, public.member_role, text, timestamptz
) to authenticated;
grant execute on function public.accept_staff_invitation(text)
  to authenticated;
grant execute on function public.revoke_staff_invitation(uuid)
  to authenticated;
