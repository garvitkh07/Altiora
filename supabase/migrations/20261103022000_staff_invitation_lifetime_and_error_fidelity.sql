-- M3: hard maximum invitation lifetime, unique-violation fidelity, and
-- strengthened normalized email validation.

-- ---------------------------------------------------------------------------
-- Maximum invitation lifetime (168 hours), database-enforced
-- ---------------------------------------------------------------------------

alter table public.staff_invitations
  add constraint staff_invitations_maximum_lifetime_check
  check (expires_at <= created_at + interval '168 hours')
  not valid;

alter table public.staff_invitations
  validate constraint staff_invitations_maximum_lifetime_check;

-- ---------------------------------------------------------------------------
-- Strengthened normalized email validation
-- ---------------------------------------------------------------------------

alter table public.staff_invitations
  drop constraint if exists staff_invitations_email_normalized_check;

alter table public.staff_invitations
  add constraint staff_invitations_email_normalized_check
  check (
    email_normalized is not null
    and email_normalized = lower(btrim(email_normalized))
    and btrim(email_normalized) <> ''
    and length(email_normalized) <= 254
    and email_normalized !~ '[[:space:]]'
    and (length(email_normalized) - length(replace(email_normalized, '@', ''))) = 1
  )
  not valid;

alter table public.staff_invitations
  validate constraint staff_invitations_email_normalized_check;

-- ---------------------------------------------------------------------------
-- create_staff_invitation: lifetime, email validation, unique-violation fidelity
-- ---------------------------------------------------------------------------

create or replace function public.create_staff_invitation(
  p_actor_user_id uuid,
  p_restaurant_id uuid,
  p_email_normalized text,
  p_role public.member_role,
  p_token_hash text,
  p_expires_at timestamp with time zone
)
returns table (
  invitation_id uuid,
  restaurant_id uuid,
  email_normalized text,
  role public.member_role,
  expires_at timestamp with time zone
)
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_actor_membership public.restaurant_members%rowtype;
  v_email text := lower(btrim(p_email_normalized));
  v_invitation_id uuid;
  v_constraint_name text;
begin
  if p_actor_user_id is null then
    raise exception 'Staff actor is required'
      using errcode = '42501';
  end if;

  if p_restaurant_id is null
    or v_email is null
    or v_email = ''
    or length(v_email) > 254
    or v_email ~ '[[:space:]]'
    or (length(v_email) - length(replace(v_email, '@', ''))) <> 1
    or position('@' in v_email) < 2
    or position('@' in v_email) = length(v_email)
    or p_role is null
    or p_role not in ('MANAGER', 'STAFF') then
    raise exception 'Invalid staff invitation request'
      using errcode = 'P0001';
  end if;

  if p_token_hash is null
    or p_token_hash !~ '^[0-9a-f]{64}$'
    or p_expires_at is null
    or p_expires_at <= current_timestamp
    or p_expires_at > current_timestamp + interval '168 hours' then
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
      get stacked diagnostics v_constraint_name = constraint_name;
      if v_constraint_name = 'staff_invitations_pending_restaurant_email_uidx' then
        raise exception 'A pending staff invitation already exists for this restaurant and email'
          using errcode = '23505';
      elsif v_constraint_name = 'staff_invitations_token_hash_uidx' then
        raise exception 'A staff invitation with this token hash already exists'
          using errcode = '23505';
      else
        raise;
      end if;
  end;

  return query
  select
    v_invitation_id,
    p_restaurant_id,
    v_email,
    p_role,
    p_expires_at;
end;
$function$;
