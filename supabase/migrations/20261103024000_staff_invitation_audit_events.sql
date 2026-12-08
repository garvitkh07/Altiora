-- M5: append-only staff invitation audit events.

-- ---------------------------------------------------------------------------
-- Audit table
-- ---------------------------------------------------------------------------

create table public.staff_invitation_events (
  id uuid primary key default gen_random_uuid(),
  invitation_id uuid not null references public.staff_invitations(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  event_type text not null check (event_type in ('CREATED', 'ACCEPTED', 'REVOKED', 'EMAIL_FAILED')),
  actor_membership_id uuid references public.restaurant_members(id) on delete set null,
  occurred_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb
);

create index staff_invitation_events_invitation_occurred_idx
  on public.staff_invitation_events (invitation_id, occurred_at);

create index staff_invitation_events_restaurant_occurred_idx
  on public.staff_invitation_events (restaurant_id, occurred_at);

create index staff_invitation_events_type_occurred_idx
  on public.staff_invitation_events (event_type, occurred_at);

alter table public.staff_invitation_events enable row level security;
revoke all on public.staff_invitation_events from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- create_staff_invitation (M4 + audit event)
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
  v_config public.staff_invitation_rate_limit_config%rowtype;
  v_actor_bucket_started_at timestamptz;
  v_restaurant_bucket_started_at timestamptz;
  v_daily_bucket_started_at timestamptz;
  v_actor_count integer;
  v_restaurant_count integer;
  v_daily_count integer;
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

  select *
    into v_config
  from public.staff_invitation_rate_limit_config
  where config_key = 'default';

  if not found then
    raise exception 'Staff invitation rate-limit configuration is unavailable'
      using errcode = 'PZ900';
  end if;

  v_actor_bucket_started_at := date_bin(
    make_interval(mins => v_config.create_per_actor_window_minutes),
    now(),
    'epoch'::timestamptz
  );
  v_restaurant_bucket_started_at := date_bin(
    make_interval(mins => v_config.create_per_restaurant_window_minutes),
    now(),
    'epoch'::timestamptz
  );
  v_daily_bucket_started_at := date_trunc('day', now());

  perform pg_advisory_xact_lock(
    hashtextextended('staff-invitation-create-actor:' || p_actor_user_id::text, 0)
  );
  perform pg_advisory_xact_lock(
    hashtextextended('staff-invitation-create-restaurant:' || p_restaurant_id::text, 0)
  );

  insert into public.staff_invitation_rate_limit_buckets (
    scope_kind, actor_user_id, restaurant_id, bucket_started_at
  ) values (
    'CREATE_ACTOR', p_actor_user_id, p_restaurant_id, v_actor_bucket_started_at
  )
  on conflict do nothing;

  select b.bucket_count
    into v_actor_count
  from public.staff_invitation_rate_limit_buckets as b
  where b.scope_kind = 'CREATE_ACTOR'
    and b.actor_user_id = p_actor_user_id
    and b.bucket_started_at = v_actor_bucket_started_at
  for update;

  if v_actor_count is null then
    raise exception 'Staff invitation rate-limit bucket is unavailable'
      using errcode = 'PZ900';
  end if;

  if v_actor_count >= v_config.create_per_actor_budget then
    raise exception 'Invitation creation rate limit exceeded for this user'
      using errcode = 'P0001';
  end if;

  insert into public.staff_invitation_rate_limit_buckets (
    scope_kind, actor_user_id, restaurant_id, bucket_started_at
  ) values (
    'CREATE_RESTAURANT', null, p_restaurant_id, v_restaurant_bucket_started_at
  )
  on conflict do nothing;

  select b.bucket_count
    into v_restaurant_count
  from public.staff_invitation_rate_limit_buckets as b
  where b.scope_kind = 'CREATE_RESTAURANT'
    and b.restaurant_id = p_restaurant_id
    and b.bucket_started_at = v_restaurant_bucket_started_at
  for update;

  if v_restaurant_count is null then
    raise exception 'Staff invitation rate-limit bucket is unavailable'
      using errcode = 'PZ900';
  end if;

  if v_restaurant_count >= v_config.create_per_restaurant_budget then
    raise exception 'Invitation creation rate limit exceeded for this restaurant'
      using errcode = 'P0001';
  end if;

  insert into public.staff_invitation_rate_limit_buckets (
    scope_kind, actor_user_id, restaurant_id, bucket_started_at
  ) values (
    'CREATE_RESTAURANT_DAILY', null, p_restaurant_id, v_daily_bucket_started_at
  )
  on conflict do nothing;

  select b.bucket_count
    into v_daily_count
  from public.staff_invitation_rate_limit_buckets as b
  where b.scope_kind = 'CREATE_RESTAURANT_DAILY'
    and b.restaurant_id = p_restaurant_id
    and b.bucket_started_at = v_daily_bucket_started_at
  for update;

  if v_daily_count is null then
    raise exception 'Staff invitation rate-limit bucket is unavailable'
      using errcode = 'PZ900';
  end if;

  if v_daily_count >= v_config.create_per_restaurant_daily_budget then
    raise exception 'Daily invitation creation rate limit exceeded for this restaurant'
      using errcode = 'P0001';
  end if;

  update public.staff_invitation_rate_limit_buckets as b
  set bucket_count = b.bucket_count + 1,
      updated_at = now()
  where b.scope_kind = 'CREATE_ACTOR'
    and b.actor_user_id = p_actor_user_id
    and b.bucket_started_at = v_actor_bucket_started_at;

  update public.staff_invitation_rate_limit_buckets as b
  set bucket_count = b.bucket_count + 1,
      updated_at = now()
  where b.scope_kind = 'CREATE_RESTAURANT'
    and b.restaurant_id = p_restaurant_id
    and b.bucket_started_at = v_restaurant_bucket_started_at;

  update public.staff_invitation_rate_limit_buckets as b
  set bucket_count = b.bucket_count + 1,
      updated_at = now()
  where b.scope_kind = 'CREATE_RESTAURANT_DAILY'
    and b.restaurant_id = p_restaurant_id
    and b.bucket_started_at = v_daily_bucket_started_at;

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

  -- Audit event (atomic with creation).
  insert into public.staff_invitation_events (
    invitation_id,
    restaurant_id,
    event_type,
    actor_membership_id,
    metadata
  ) values (
    v_invitation_id,
    p_restaurant_id,
    'CREATED',
    v_actor_membership.id,
    jsonb_build_object('role', p_role::text)
  );

  return query
  select
    v_invitation_id,
    p_restaurant_id,
    v_email,
    p_role,
    p_expires_at;
end;
$function$;

-- ---------------------------------------------------------------------------
-- accept_staff_invitation (M2/M3 + audit event)
-- ---------------------------------------------------------------------------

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
security definer
set search_path = public, pg_temp
as $function$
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

  -- Audit event (atomic with acceptance).
  insert into public.staff_invitation_events (
    invitation_id,
    restaurant_id,
    event_type,
    actor_membership_id,
    metadata
  ) values (
    v_invitation.id,
    v_invitation.restaurant_id,
    'ACCEPTED',
    v_membership_id,
    jsonb_build_object('role', v_invitation.role::text)
  );

  return query
  select
    v_membership_id,
    v_invitation.restaurant_id,
    v_invitation.role;
end;
$function$;

-- ---------------------------------------------------------------------------
-- revoke_staff_invitation (M2/M3 + audit event)
-- ---------------------------------------------------------------------------

create or replace function public.revoke_staff_invitation(
  p_actor_user_id uuid,
  p_invitation_id uuid
)
returns table (
  invitation_id uuid,
  status text,
  revoked_at timestamp with time zone
)
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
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

  -- Audit event (atomic with revocation).
  insert into public.staff_invitation_events (
    invitation_id,
    restaurant_id,
    event_type,
    actor_membership_id,
    metadata
  ) values (
    v_invitation.id,
    v_invitation.restaurant_id,
    'REVOKED',
    v_actor_membership.id,
    '{}'::jsonb
  );

  return query
  select v_invitation.id, 'REVOKED'::text, v_revoked_at;
end;
$function$;
