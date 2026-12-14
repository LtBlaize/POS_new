-- Prepaid Samgyup dining: every bill of a session is linked to the session.
--
-- ADDITIVE and NULLABLE: existing rows are untouched and old app versions keep
-- working (they never send this column). Deploy this BEFORE the app update.
--
-- No foreign key on purpose: a follow-up bill made offline can replay before
-- its session has synced, and an FK would reject it.
alter table public.orders
  add column if not exists samgyup_session_id uuid;

create index if not exists orders_samgyup_session_idx
  on public.orders (samgyup_session_id)
  where samgyup_session_id is not null;
