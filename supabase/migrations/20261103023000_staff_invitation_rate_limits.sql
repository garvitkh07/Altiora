-- M4: persistent, concurrency-safe staff invitation rate limiting.

-- ---------------------------------------------------------------------------
-- Configuration
-- ---------------------------------------------------------------------------

create table public.staff_invitation_rate_limit_config (
  config_key text primary key check (config_key = 'default'),
  create_per_actor_budget integer not null check (create_per_actor_budget between 1 and 100000),
  create_per_actor_window_minutes integer not null check (create_per_actor_window_minutes between 1 and 1440),
  create_per_restaurant_budget integer not null check (create_per_restaurant_budget between 1 and 100000),
  create_per_restaurant_window_minutes integer not null check (create_per_restaurant_window_minutes between 1 and 1440),
  create_per_restaurant_daily_budget integer not null check (create_per_restaurant_daily_budget between 1 and 1000000),
  accept_per_actor_budget integer not null check (accept_per_actor_budget between 1 and 100000),
  accept_per_actor_window_minutes integer not null check (accept_per_actor_window_minutes between 1 and 1440),
  accept_per_token_fingerprint_budget integer not null check (accept_per_token_fingerprint_budget between 1 and 100000),
  accept_per_token_fingerprint_window_minutes integer not null check (accept_per_token_fingerprint_window_minutes between 1 and 1440),
  updated_at timestamptz not null default now()
);

insert into public.staff_invitation_rate_limit_config (
  config_key,
  create_per_actor_budget,
  create_per_actor_window_minutes,
  create_per_restaurant_budget,
  create_per_restaurant_window_minutes,
  create_per_restaurant_daily_budget,
  accept_per_actor_budget,
  accept_per_actor_window_minutes,
  accept_per_token_fingerprint_budget,
  accept_per_token_fingerprint_window_minutes
) values (
  'default',
  10, 10,
  30, 10,
  100,
  10, 10,
  5, 15
)
on conflict (config_key) do nothing;

alter table public.staff_invitation_rate_limit_config enable row level security;
revoke all on public.staff_invitation_rate_limit_config from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Creation buckets
-- ---------------------------------------------------------------------------

create table public.staff_invitation_rate_limit_buckets (
  id bigint generated always as identity primary key,
  scope_kind text not null check (scope_kind in ('CREATE_ACTOR', 'CREATE_RESTAURANT', 'CREATE_RESTAURANT_DAILY')),
  actor_user_id uuid,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  bucket_started_at timestamptz not null,
  bucket_count integer not null default 0 check (bucket_count >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (
    (scope_kind = 'CREATE_ACTOR' and actor_user_id is not null)
    or (scope_kind in ('CREATE_RESTAURANT', 'CREATE_RESTAURANT_DAILY') and actor_user_id is null)
  )
);

create unique index staff_invitation_rate_limit_buckets_actor_key
  on public.staff_invitation_rate_limit_buckets (actor_user_id, bucket_started_at)
  where scope_kind = 'CREATE_ACTOR';

create unique index staff_invitation_rate_limit_buckets_restaurant_key
  on public.staff_invitation_rate_limit_buckets (restaurant_id, bucket_started_at)
  where scope_kind = 'CREATE_RESTAURANT';

create unique index staff_invitation_rate_limit_buckets_restaurant_daily_key
  on public.staff_invitation_rate_limit_buckets (restaurant_id, bucket_started_at)
  where scope_kind = 'CREATE_RESTAURANT_DAILY';

create index staff_invitation_rate_limit_buckets_retention_idx
  on public.staff_invitation_rate_limit_buckets (bucket_started_at);

alter table public.staff_invitation_rate_limit_buckets enable row level security;
revoke all on public.staff_invitation_rate_limit_buckets from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Acceptance attempts
-- ---------------------------------------------------------------------------

create table public.staff_invitation_accept_attempts (
  id bigint generated always as identity primary key,
  actor_user_id uuid not null,
  token_fingerprint text not null check (token_fingerprint ~ '^[0-9a-f]{64}$'),
  occurred_at timestamptz not null default now(),
  outcome text not null default 'ATTEMPTED'
    check (outcome in ('ATTEMPTED', 'SUCCEEDED', 'REJECTED', 'ERROR')),
  resolved_at timestamptz,
  check (
    (outcome = 'ATTEMPTED' and resolved_at is null)
    or (outcome in ('SUCCEEDED', 'REJECTED', 'ERROR') and resolved_at is not null)
  )
);

create index staff_invitation_accept_attempts_actor_idx
  on public.staff_invitation_accept_attempts (actor_user_id, occurred_at desc);

create index staff_invitation_accept_attempts_fingerprint_idx
  on public.staff_invitation_accept_attempts (token_fingerprint, occurred_at desc);

create index staff_invitation_accept_attempts_retention_idx
  on public.staff_invitation_accept_attempts (occurred_at);

alter table public.staff_invitation_accept_attempts enable row level security;
revoke all on public.staff_invitation_accept_attempts from public, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- record_staff_invitation_accept_attempt
-- ---------------------------------------------------------------------------

create or replace function public.record_staff_invitation_accept_attempt(
  p_actor_user_id uuid,
  p_token_hash text
)
returns bigint
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_config public.staff_invitation_rate_limit_config%rowtype;
  v_fingerprint text;
  v_actor_count integer;
  v_fingerprint_count integer;
  v_actor_window_start timestamptz;
  v_fingerprint_window_start timestamptz;
  v_attempt_id bigint;
begin
  if p_actor_user_id is null then
    raise exception 'Staff actor is required'
      using errcode = '42501';
  end if;

  if p_token_hash is null or p_token_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid invitation token hash'
      using errcode = 'P0001';
  end if;

  select *
    into v_config
  from public.staff_invitation_rate_limit_config
  where config_key = 'default';

  if not found then
    raise exception 'Staff invitation rate-limit configuration is unavailable'
      using errcode = 'PZ900';
  end if;

  v_fingerprint := encode(
    extensions.digest(
      convert_to('staff-invitation-accept:' || p_token_hash, 'UTF8'),
      'sha256'
    ),
    'hex'
  );

  v_actor_window_start := now() - make_interval(mins => v_config.accept_per_actor_window_minutes);
  v_fingerprint_window_start := now() - make_interval(mins => v_config.accept_per_token_fingerprint_window_minutes);

  -- Per-actor budget (all attempts within window count).
  select count(*)::integer
    into v_actor_count
  from public.staff_invitation_accept_attempts
  where actor_user_id = p_actor_user_id
    and occurred_at >= v_actor_window_start;

  if v_actor_count >= v_config.accept_per_actor_budget then
    raise exception 'Acceptance rate limit exceeded for this user'
      using errcode = 'P0001';
  end if;

  -- Per-token-fingerprint budget.
  select count(*)::integer
    into v_fingerprint_count
  from public.staff_invitation_accept_attempts
  where token_fingerprint = v_fingerprint
    and occurred_at >= v_fingerprint_window_start;

  if v_fingerprint_count >= v_config.accept_per_token_fingerprint_budget then
    raise exception 'Acceptance rate limit exceeded for this invitation'
      using errcode = 'P0001';
  end if;

  insert into public.staff_invitation_accept_attempts (
    actor_user_id,
    token_fingerprint,
    outcome
  ) values (
    p_actor_user_id,
    v_fingerprint,
    'ATTEMPTED'
  )
  returning id into v_attempt_id;

  return v_attempt_id;
end;
$function$;

-- ---------------------------------------------------------------------------
-- resolve_staff_invitation_accept_attempt
-- ---------------------------------------------------------------------------

create or replace function public.resolve_staff_invitation_accept_attempt(
  p_attempt_id bigint,
  p_outcome text
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
begin
  if p_attempt_id is null then
    raise exception 'Acceptance attempt id is required'
      using errcode = 'P0001';
  end if;

  if p_outcome not in ('SUCCEEDED', 'REJECTED', 'ERROR') then
    raise exception 'Invalid acceptance outcome'
      using errcode = 'P0001';
  end if;

  update public.staff_invitation_accept_attempts
  set outcome = p_outcome,
      resolved_at = now()
  where id = p_attempt_id
    and outcome = 'ATTEMPTED';

  if not found then
    raise exception 'Acceptance attempt cannot be resolved again'
      using errcode = 'P0001';
  end if;
end;
$function$;

-- ---------------------------------------------------------------------------
-- Lazy retention (bounded)
-- ---------------------------------------------------------------------------

create or replace function public.purge_staff_invitation_rate_limit_history(
  p_batch_limit integer default 1000
)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $function$
declare
  v_limit integer := least(greatest(coalesce(p_batch_limit, 1000), 1), 10000);
  v_accept_cutoff timestamptz;
  v_bucket_cutoff timestamptz;
begin
  -- Never delete records inside the longest active acceptance window (15 min)
  -- plus a safety margin.
  v_accept_cutoff := now() - interval '1 hour';
  v_bucket_cutoff := now() - interval '2 days';

  delete from public.staff_invitation_accept_attempts
  where id in (
    select id
    from public.staff_invitation_accept_attempts
    where occurred_at < v_accept_cutoff
    order by occurred_at
    limit v_limit
  );

  delete from public.staff_invitation_rate_limit_buckets
  where id in (
    select id
    from public.staff_invitation_rate_limit_buckets
    where bucket_started_at < v_bucket_cutoff
    order by bucket_started_at
    limit v_limit
  );
end;
$function$;

-- ---------------------------------------------------------------------------
-- Privileges for new RPCs
-- ---------------------------------------------------------------------------

revoke all on function public.record_staff_invitation_accept_attempt(uuid, text) from public, anon, authenticated, service_role;
revoke all on function public.resolve_staff_invitation_accept_attempt(bigint, text) from public, anon, authenticated, service_role;
revoke all on function public.purge_staff_invitation_rate_limit_history(integer) from public, anon, authenticated, service_role;

grant execute on function public.record_staff_invitation_accept_attempt(uuid, text) to service_role;
grant execute on function public.resolve_staff_invitation_accept_attempt(bigint, text) to service_role;
grant execute on function public.purge_staff_invitation_rate_limit_history(integer) to service_role;

-- ---------------------------------------------------------------------------
-- Integrate creation rate limits into create_staff_invitation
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

  -- Serialize concurrent creation per actor and per restaurant.
  perform pg_advisory_xact_lock(
    hashtextextended('staff-invitation-create-actor:' || p_actor_user_id::text, 0)
  );
  perform pg_advisory_xact_lock(
    hashtextextended('staff-invitation-create-restaurant:' || p_restaurant_id::text, 0)
  );

  -- Actor bucket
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

  -- Restaurant bucket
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

  -- Restaurant daily bucket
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

  -- Increment buckets before insert; transaction rollback restores counts if
  -- the insert fails (e.g. duplicate pending invitation).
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

  return query
  select
    v_invitation_id,
    p_restaurant_id,
    v_email,
    p_role,
    p_expires_at;
end;
$function$;
