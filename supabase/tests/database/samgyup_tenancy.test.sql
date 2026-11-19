-- pgTAP: Samgyup tenancy + session invariants.
-- Run with: supabase test db
-- Fixtures are inserted as postgres; assertions run as `authenticated`.

begin;
select plan(18);

-- ── Fixtures (postgres) ────────────────────────────────────────────────────
-- business_type is an enum whose labels we don't assume: take the first label.
do $$
declare lbl text;
begin
  select e.enumlabel into lbl
  from pg_enum e
  where e.enumtypid = (
    select atttypid from pg_attribute
    where attrelid = 'public.businesses'::regclass and attname = 'business_type'
  )
  order by e.enumsortorder limit 1;

  execute format(
    'insert into public.businesses (id, name, business_type) values (%L, %L, %L), (%L, %L, %L)',
    'a0000000-0000-0000-0000-00000000000a', 'Biz A', lbl,
    'b0000000-0000-0000-0000-00000000000b', 'Biz B', lbl);
end $$;

insert into auth.users (id, aud, role, email) values
  ('a1000000-0000-0000-0000-00000000000a', 'authenticated', 'authenticated', 'a@test.local'),
  ('b1000000-0000-0000-0000-00000000000b', 'authenticated', 'authenticated', 'b@test.local')
on conflict (id) do nothing;

insert into public.profiles (id, business_id, full_name) values
  ('a1000000-0000-0000-0000-00000000000a', 'a0000000-0000-0000-0000-00000000000a', 'User A'),
  ('b1000000-0000-0000-0000-00000000000b', 'b0000000-0000-0000-0000-00000000000b', 'User B')
on conflict (id) do update set business_id = excluded.business_id;

insert into public.restaurant_tables (id, business_id, table_number) values
  ('a2000000-0000-0000-0000-00000000000a', 'a0000000-0000-0000-0000-00000000000a', 'A1'),
  ('b2000000-0000-0000-0000-00000000000b', 'b0000000-0000-0000-0000-00000000000b', 'B1');

-- ── As user A ──────────────────────────────────────────────────────────────
select set_config('request.jwt.claims',
  '{"sub":"a1000000-0000-0000-0000-00000000000a","role":"authenticated"}', true);
set local role authenticated;

select lives_ok($$
  insert into public.samgyup_packages (id, business_id, name, price_adult_cents)
  values ('a3000000-0000-0000-0000-00000000000a',
          'a0000000-0000-0000-0000-00000000000a', 'Unlimited A', 39900)
$$, '1. A can create a package in its own business');

select throws_ok($$
  insert into public.samgyup_packages (business_id, name, price_adult_cents)
  values ('b0000000-0000-0000-0000-00000000000b', 'Sneaky', 100)
$$, '42501', null, '2. A cannot create a package for business B');

-- ── As user B ──────────────────────────────────────────────────────────────
select set_config('request.jwt.claims',
  '{"sub":"b1000000-0000-0000-0000-00000000000b","role":"authenticated"}', true);

select is(
  (select count(*)::int from public.samgyup_packages
    where id = 'a3000000-0000-0000-0000-00000000000a'),
  0, '3. B cannot read A''s package');

select lives_ok($$
  update public.samgyup_packages set name = 'Hijacked'
  where id = 'a3000000-0000-0000-0000-00000000000a'
$$, '4. B''s update of A''s package is a silent no-op (RLS)');

-- ── Back to A ──────────────────────────────────────────────────────────────
select set_config('request.jwt.claims',
  '{"sub":"a1000000-0000-0000-0000-00000000000a","role":"authenticated"}', true);

select throws_ok($$
  delete from public.samgyup_packages
  where id = 'a3000000-0000-0000-0000-00000000000a'
$$, '42501', null, '5. A cannot DELETE (privilege revoked)');

reset role;
select is(
  (select name from public.samgyup_packages
    where id = 'a3000000-0000-0000-0000-00000000000a'),
  'Unlimited A', '6. package name untouched by B');

set local role authenticated;

select lives_ok($$
  insert into public.samgyup_sessions (id, business_id, table_id, started_at)
  values ('a4000000-0000-0000-0000-000000000001',
          'a0000000-0000-0000-0000-00000000000a',
          'a2000000-0000-0000-0000-00000000000a', now())
$$, '7. A opens a session on its table');

select throws_ok($$
  insert into public.samgyup_sessions (id, business_id, table_id, started_at)
  values ('a4000000-0000-0000-0000-000000000002',
          'a0000000-0000-0000-0000-00000000000a',
          'a2000000-0000-0000-0000-00000000000a', now())
$$, '23505', null, '8. second open session on the same table is rejected');

select throws_ok($$
  insert into public.samgyup_sessions (id, business_id, table_id, started_at)
  values ('a4000000-0000-0000-0000-000000000009',
          'a0000000-0000-0000-0000-00000000000a',
          'b2000000-0000-0000-0000-00000000000b', now())
$$, '23503', null, '9. session pointing at another tenant''s table is rejected');

select throws_ok($$
  insert into public.samgyup_sessions (id, business_id, started_at, status, ended_at)
  values ('a4000000-0000-0000-0000-000000000004',
          'a0000000-0000-0000-0000-00000000000a', now(), 'open', now())
$$, '23514', null, '10. open session with ended_at violates the status CHECK');

-- ── As user B: cross-tenant child rows ─────────────────────────────────────
select set_config('request.jwt.claims',
  '{"sub":"b1000000-0000-0000-0000-00000000000b","role":"authenticated"}', true);

select throws_ok($$
  insert into public.samgyup_guest_packages
    (business_id, session_id, package_id, package_name, head_count,
     unit_price_cents, time_limit_minutes)
  values ('b0000000-0000-0000-0000-00000000000b',
          'a4000000-0000-0000-0000-000000000001',
          'a3000000-0000-0000-0000-00000000000a',
          'Unlimited A', 2, 39900, 90)
$$, '23503', null, '11. B cannot attach guests to A''s session (composite FK)');

-- ── Back to A: close, reopen, version, append-only ─────────────────────────
select set_config('request.jwt.claims',
  '{"sub":"a1000000-0000-0000-0000-00000000000a","role":"authenticated"}', true);

select lives_ok($$
  update public.samgyup_sessions set status = 'closed', ended_at = now()
  where id = 'a4000000-0000-0000-0000-000000000001'
$$, '12. A closes the session');

select lives_ok($$
  insert into public.samgyup_sessions (id, business_id, table_id, started_at)
  values ('a4000000-0000-0000-0000-000000000003',
          'a0000000-0000-0000-0000-00000000000a',
          'a2000000-0000-0000-0000-00000000000a', now())
$$, '13. table can be reopened once the previous session is closed');

select lives_ok($$
  insert into public.samgyup_clock_events
    (id, business_id, session_id, event_type, occurred_at)
  values ('a5000000-0000-0000-0000-000000000001',
          'a0000000-0000-0000-0000-00000000000a',
          'a4000000-0000-0000-0000-000000000003', 'start', now())
$$, '14. A appends a clock event');

select throws_ok($$
  update public.samgyup_clock_events set note = 'tamper'
  where id = 'a5000000-0000-0000-0000-000000000001'
$$, '42501', null, '15. clock log is append-only (UPDATE privilege revoked)');

select throws_ok($$
  update public.samgyup_sessions
     set business_id = 'b0000000-0000-0000-0000-00000000000b'
  where id = 'a4000000-0000-0000-0000-000000000003'
$$, '23514', null, '16. business_id cannot be changed');

reset role;

select is(
  (select version from public.samgyup_sessions
    where id = 'a4000000-0000-0000-0000-000000000001'),
  2::bigint, '17. version incremented on update');

select is(
  (select note from public.samgyup_clock_events
    where id = 'a5000000-0000-0000-0000-000000000001'),
  null, '18. clock event unchanged');

select * from finish();
rollback;