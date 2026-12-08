-- Secure staff invitation concurrency coverage.
--
-- The fixture is committed before the asynchronous sessions start so both
-- sessions can see it. The test owns fixed IDs and removes them at the end;
-- its setup also cleans up leftovers from an interrupted local run.

select rolsuper as invitation_concurrency_superuser
from pg_roles
where rolname = current_user
\gset

create extension if not exists pgtap;

\if :invitation_concurrency_superuser

create extension if not exists dblink;

select plan(7);

delete from public.staff_invitations
where id = '71000000-0000-4000-8000-000000000301';
delete from public.restaurant_members
where id = '71000000-0000-4000-8000-000000000201';
delete from public.restaurants
where id = '71000000-0000-4000-8000-000000000101';
delete from auth.users
where id in (
  '71000000-0000-4000-8000-000000000001',
  '71000000-0000-4000-8000-000000000002'
);

insert into auth.users (id, aud, role, email, email_confirmed_at)
values (
  '71000000-0000-4000-8000-000000000001',
  'authenticated',
  'authenticated',
  'concurrent@example.test',
  now()
);
insert into auth.users (id, aud, role, email, email_confirmed_at)
values (
  '71000000-0000-4000-8000-000000000002',
  'authenticated',
  'authenticated',
  'concurrent-invitee@example.test',
  now()
);

insert into public.restaurants (id, name, slug, currency, is_active)
values (
  '71000000-0000-4000-8000-000000000101',
  'Invitation Concurrency Tenant',
  'invitation-concurrency-tenant',
  'INR',
  true
);

insert into public.restaurant_members (id, restaurant_id, user_id, role, is_active)
values (
  '71000000-0000-4000-8000-000000000201',
  '71000000-0000-4000-8000-000000000101',
  '71000000-0000-4000-8000-000000000001',
  'OWNER',
  true
);

insert into public.staff_invitations (
  id,
  restaurant_id,
  email_normalized,
  role,
  token_hash,
  expires_at,
  created_by_membership_id
)
values (
  '71000000-0000-4000-8000-000000000301',
  '71000000-0000-4000-8000-000000000101',
  'concurrent-invitee@example.test',
  'STAFF',
  repeat('a', 64),
  current_timestamp + interval '2 days',
  '71000000-0000-4000-8000-000000000201'
);

select ok(
  (select status = 'PENDING'
   from public.staff_invitations
   where id = '71000000-0000-4000-8000-000000000301'),
  'concurrency fixture starts with one pending invitation'
);

select dblink_connect(
  'staff_invitation_lock',
  'host=/var/run/postgresql dbname=postgres user=postgres'
);
select dblink_exec('staff_invitation_lock', 'begin');
select ok(
  (select id = '71000000-0000-4000-8000-000000000301'
   from dblink(
     'staff_invitation_lock',
     $$select id
       from public.staff_invitations
       where id = '71000000-0000-4000-8000-000000000301'
       for update$$
   ) as locked(id uuid)),
  'the concurrency coordinator holds the invitation row lock'
);

select dblink_connect(
  'staff_invitation_accept_a',
  'host=/var/run/postgresql dbname=postgres user=postgres'
);
select dblink_connect(
  'staff_invitation_accept_b',
  'host=/var/run/postgresql dbname=postgres user=postgres'
);

select dblink_exec('staff_invitation_accept_a', 'begin');
select dblink_exec('staff_invitation_accept_b', 'begin');
select dblink_exec('staff_invitation_accept_a', 'set local role service_role');
select dblink_exec('staff_invitation_accept_b', 'set local role service_role');
select * from dblink(
  'staff_invitation_accept_a',
  $$select set_config(
       'request.jwt.claim.sub',
       '71000000-0000-4000-8000-000000000002',
       true
     )$$
) as configured(value text);
select * from dblink(
  'staff_invitation_accept_b',
  $$select set_config(
       'request.jwt.claim.sub',
       '71000000-0000-4000-8000-000000000002',
       true
     )$$
) as configured(value text);
select dblink_exec(
  'staff_invitation_accept_a',
  'create temporary table invitation_accept_result (succeeded boolean not null, sqlstate text)'
);
select dblink_exec(
  'staff_invitation_accept_b',
  'create temporary table invitation_accept_result (succeeded boolean not null, sqlstate text)'
);

select dblink_send_query(
  'staff_invitation_accept_a',
  $$do $block$
  declare
    v_sqlstate text;
  begin
    begin
      perform public.accept_staff_invitation('71000000-0000-4000-8000-000000000002', repeat('a', 64));
      insert into invitation_accept_result values (true, null);
    exception when others then
      get stacked diagnostics v_sqlstate = returned_sqlstate;
      insert into invitation_accept_result values (false, v_sqlstate);
    end;
  end
  $block$;$$
);
select pg_sleep(0.1);
select dblink_send_query(
  'staff_invitation_accept_b',
  $$do $block$
  declare
    v_sqlstate text;
  begin
    begin
      perform public.accept_staff_invitation('71000000-0000-4000-8000-000000000002', repeat('a', 64));
      insert into invitation_accept_result values (true, null);
    exception when others then
      get stacked diagnostics v_sqlstate = returned_sqlstate;
      insert into invitation_accept_result values (false, v_sqlstate);
    end;
  end
  $block$;$$
);
select pg_sleep(0.1);
select ok(
  dblink_is_busy('staff_invitation_accept_a') = 1
  and dblink_is_busy('staff_invitation_accept_b') = 1,
  'two acceptance attempts are concurrently blocked on the invitation lock'
);

select dblink_exec('staff_invitation_lock', 'commit');

-- Whichever acceptance reaches the row first completes its procedure while
-- retaining the row lock. Commit that winner so the second session can read
-- the accepted state and fail as a single-use attempt.
create temporary table staff_invitation_concurrency_winner (connection_name text);
do $$
declare
  v_winner text;
  v_result_count integer;
begin
  loop
    if dblink_is_busy('staff_invitation_accept_a') = 0 then
      v_winner := 'staff_invitation_accept_a';
      exit;
    elsif dblink_is_busy('staff_invitation_accept_b') = 0 then
      v_winner := 'staff_invitation_accept_b';
      exit;
    end if;

    perform pg_sleep(0.01);
  end loop;

  insert into staff_invitation_concurrency_winner values (v_winner);
  loop
    select count(*)
      into v_result_count
    from dblink_get_result(v_winner) as result(status text);
    exit when v_result_count = 0;
  end loop;
  perform dblink_exec(v_winner, 'commit');
end;
$$;

do $$
declare
  v_loser text;
  v_result_count integer;
begin
  select case connection_name
    when 'staff_invitation_accept_a' then 'staff_invitation_accept_b'
    else 'staff_invitation_accept_a'
  end
    into v_loser
  from staff_invitation_concurrency_winner;

  while dblink_is_busy(v_loser) <> 0 loop
    perform pg_sleep(0.01);
  end loop;

  loop
    select count(*)
      into v_result_count
    from dblink_get_result(v_loser) as result(status text);
    exit when v_result_count = 0;
  end loop;
  perform dblink_exec(v_loser, 'commit');
end;
$$;

select ok(
  (select count(* )
   from dblink(
     'staff_invitation_accept_a',
     'select succeeded from invitation_accept_result'
   ) as result(succeeded boolean)
   where succeeded)
  + (select count(*)
     from dblink(
       'staff_invitation_accept_b',
       'select succeeded from invitation_accept_result'
     ) as result(succeeded boolean)
     where succeeded) = 1,
  'exactly one concurrent acceptance succeeds'
);
select ok(
  (select count(*)
   from dblink(
     'staff_invitation_accept_a',
     'select sqlstate from invitation_accept_result'
   ) as result(sqlstate text)
   where sqlstate = 'P0001')
  + (select count(*)
     from dblink(
       'staff_invitation_accept_b',
       'select sqlstate from invitation_accept_result'
     ) as result(sqlstate text)
     where sqlstate = 'P0001') = 1,
  'the losing concurrent acceptance is rejected as single-use'
);

select ok(
  (select count(*) = 1
   from public.restaurant_members
   where restaurant_id = '71000000-0000-4000-8000-000000000101'
     and user_id = '71000000-0000-4000-8000-000000000001'
     and role = 'OWNER')
  and (select count(*) = 1
       from public.restaurant_members
       where restaurant_id = '71000000-0000-4000-8000-000000000101'
         and user_id = '71000000-0000-4000-8000-000000000002'),
  'concurrent acceptance creates no duplicate membership'
);
select ok(
  (select status = 'ACCEPTED'
    and accepted_by_user_id = '71000000-0000-4000-8000-000000000002'
   from public.staff_invitations
   where id = '71000000-0000-4000-8000-000000000301'),
  'the invitation is accepted exactly once after concurrent attempts'
);

select dblink_disconnect('staff_invitation_accept_a');
select dblink_disconnect('staff_invitation_accept_b');
select dblink_disconnect('staff_invitation_lock');

delete from public.staff_invitations
where id = '71000000-0000-4000-8000-000000000301';
delete from public.restaurant_members
where id = '71000000-0000-4000-8000-000000000201';
delete from public.restaurants
where id = '71000000-0000-4000-8000-000000000101';
delete from auth.users
where id in (
  '71000000-0000-4000-8000-000000000001',
  '71000000-0000-4000-8000-000000000002'
);

select * from finish();

\else

select plan(1);
select skip(1, 'requires a local superuser connection for dblink concurrency sessions');
select * from finish();

\endif
