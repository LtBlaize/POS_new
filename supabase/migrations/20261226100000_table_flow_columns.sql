-- Table flow: bill out, seated, cleaning.
--
-- ADDITIVE and NULLABLE: existing rows are untouched and old app versions keep
-- working (they never send these columns). Deploy this BEFORE the app update.
-- Both POS devices must update together: an old app still treats a billed-out
-- unpaid order as an open ticket and would show the table as occupied.
--
-- No foreign keys, no triggers: a table action made offline can replay late.

alter table public.orders
  add column if not exists billed_out_at timestamptz;

alter table public.restaurant_tables
  add column if not exists seated_at timestamptz,
  add column if not exists cleaning_since timestamptz;

-- The cashier's "For Payment" list: billed-out orders that are still unpaid.
create index if not exists orders_billed_out_idx
  on public.orders (business_id)
  where billed_out_at is not null and paid_at is null;

-- Tables were never in the realtime publication, so the second POS device
-- could not hear about a table change. Guarded so a rerun does not fail.
do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'restaurant_tables'
  ) then
    alter publication supabase_realtime add table public.restaurant_tables;
  end if;
end $$;