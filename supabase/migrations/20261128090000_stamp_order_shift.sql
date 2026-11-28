-- FP-084 / FP-128: stamp orders.shift_id on the server when the app sends it null.
-- Trigger only. The backfill of existing orders is NOT in this migration on purpose:
-- `db push` would run it on every business before it has been previewed and approved.
-- See shift_stamp_preview.sql and shift_stamp_backfill.sql.
--
-- Rules:
--   * only fills a NULL shift_id, never overwrites a value
--   * needs a cashier_id; same business as the shift
--   * uses the order's created_at (not the sync time)
--   * shift must have been open at created_at: opened_at <= created_at and
--     (closed_at is null or closed_at >= created_at)
--   * several candidates: the latest opened_at wins
--   * no candidate: shift_id stays null
--   * a lookup error never blocks a sale: it raises a WARNING and the order is saved as is

create or replace function public.stamp_order_shift()
returns trigger
language plpgsql
security definer
set search_path = public
as $fn$
begin
  if new.shift_id is null and new.cashier_id is not null then
    select s.id
      into new.shift_id
      from public.cashier_shifts s
     where s.business_id = new.business_id
       and s.staff_id = new.cashier_id
       and s.opened_at <= coalesce(new.created_at, now())
       and (s.closed_at is null or s.closed_at >= coalesce(new.created_at, now()))
     order by s.opened_at desc, s.id desc
     limit 1;
  end if;
  return new;
exception when others then
  raise warning 'stamp_order_shift failed, order saved without shift: %', sqlerrm;
  return new;
end;
$fn$;

revoke all on function public.stamp_order_shift() from public, anon, authenticated;

drop trigger if exists trg_orders_stamp_shift on public.orders;
create trigger trg_orders_stamp_shift
  before insert on public.orders
  for each row execute function public.stamp_order_shift();

-- Verify after the push (the earlier 1.2 revoke recorded as applied but did nothing):
--   select tgname, tgenabled from pg_trigger where tgrelid = 'public.orders'::regclass and tgname = 'trg_orders_stamp_shift';
--   select has_function_privilege('anon','public.stamp_order_shift()','execute'),
--          has_function_privilege('authenticated','public.stamp_order_shift()','execute');
--   select proconfig, prosecdef from pg_proc where proname = 'stamp_order_shift';
