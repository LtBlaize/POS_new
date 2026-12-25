-- Table flow actions: seat, bill out, undo, customers left, table ready.
--
-- One server call each, so the order and the table cannot disagree, a second
-- tap on another device changes nothing, and every time comes from the server
-- clock. SECURITY INVOKER: the existing row level security still applies.
-- Each returns true only when it changed something.

create or replace function public.table_seat(
  p_table_id uuid,
  p_order_id uuid default null
) returns boolean
language plpgsql security invoker set search_path = public as $$
begin
  if p_order_id is null then
    -- Staff tapped Seat.
    update restaurant_tables set seated_at = now()
     where id = p_table_id and seated_at is null and cleaning_since is null
       and not exists (
         select 1 from orders o
          where o.table_id = p_table_id and o.paid_at is null
            and o.billed_out_at is null and o.status <> 'cancelled');
  else
    -- First order of a visit. The visit starts when that order was created.
    update restaurant_tables
       set seated_at = coalesce(
             (select created_at from orders where id = p_order_id), now()),
           cleaning_since = null
     where id = p_table_id
       and (seated_at is null or cleaning_since is not null);
  end if;
  return found;
end $$;

create or replace function public.table_bill_out(p_table_id uuid)
returns boolean
language plpgsql security invoker set search_path = public as $$
begin
  -- Lock the table row so two devices take turns.
  perform 1 from restaurant_tables where id = p_table_id for update;
  if not found then return false; end if;

  update orders set billed_out_at = now(), updated_at = now()
   where table_id = p_table_id and paid_at is null and billed_out_at is null
     and status <> 'cancelled' and samgyup_session_id is null;
  if not found then return false; end if;

  update restaurant_tables set cleaning_since = now() where id = p_table_id;
  return true;
end $$;

create or replace function public.table_undo_bill_out(p_table_id uuid)
returns boolean
language plpgsql security invoker set search_path = public as $$
declare
  v_since timestamptz;
begin
  select cleaning_since into v_since
    from restaurant_tables where id = p_table_id for update;
  if v_since is null then return false; end if;

  -- Only the bills from that Bill Out, and only while still unpaid.
  update orders set billed_out_at = null, updated_at = now()
   where table_id = p_table_id and billed_out_at = v_since
     and paid_at is null and status <> 'cancelled';
  if not found then return false; end if;

  update restaurant_tables set cleaning_since = null where id = p_table_id;
  return true;
end $$;

create or replace function public.table_customers_left(p_table_id uuid)
returns boolean
language plpgsql security invoker set search_path = public as $$
begin
  update restaurant_tables set cleaning_since = now()
   where id = p_table_id and seated_at is not null and cleaning_since is null
     and not exists (
       select 1 from orders o
        where o.table_id = p_table_id and o.paid_at is null
          and o.billed_out_at is null and o.status <> 'cancelled');
  return found;
end $$;

-- p_force resets a table that is not marked Cleaning (mistake, voided order).
create or replace function public.table_ready(
  p_table_id uuid,
  p_force boolean default false
) returns boolean
language plpgsql security invoker set search_path = public as $$
begin
  update restaurant_tables set seated_at = null, cleaning_since = null
   where id = p_table_id and (cleaning_since is not null or p_force);
  return found;
end $$;

revoke execute on function
  public.table_seat(uuid, uuid),
  public.table_bill_out(uuid),
  public.table_undo_bill_out(uuid),
  public.table_customers_left(uuid),
  public.table_ready(uuid, boolean)
from public, anon;

grant execute on function
  public.table_seat(uuid, uuid),
  public.table_bill_out(uuid),
  public.table_undo_bill_out(uuid),
  public.table_customers_left(uuid),
  public.table_ready(uuid, boolean)
to authenticated, service_role;
