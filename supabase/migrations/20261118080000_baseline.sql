


SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;


CREATE EXTENSION IF NOT EXISTS "pg_cron" WITH SCHEMA "pg_catalog";






COMMENT ON SCHEMA "public" IS 'standard public schema';



CREATE EXTENSION IF NOT EXISTS "pg_stat_statements" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "pgcrypto" WITH SCHEMA "extensions";






CREATE EXTENSION IF NOT EXISTS "supabase_vault" WITH SCHEMA "vault";






CREATE EXTENSION IF NOT EXISTS "uuid-ossp" WITH SCHEMA "extensions";






CREATE TYPE "public"."business_type" AS ENUM (
    'restaurant',
    'retail'
);


ALTER TYPE "public"."business_type" OWNER TO "postgres";


CREATE TYPE "public"."inventory_action" AS ENUM (
    'restock',
    'sale',
    'adjustment',
    'spoilage',
    'return',
    'void'
);


ALTER TYPE "public"."inventory_action" OWNER TO "postgres";


CREATE TYPE "public"."kitchen_status" AS ENUM (
    'queued',
    'preparing',
    'ready',
    'served'
);


ALTER TYPE "public"."kitchen_status" OWNER TO "postgres";


CREATE TYPE "public"."order_status" AS ENUM (
    'pending',
    'confirmed',
    'preparing',
    'ready',
    'completed',
    'cancelled'
);


ALTER TYPE "public"."order_status" OWNER TO "postgres";


CREATE TYPE "public"."order_type" AS ENUM (
    'dine_in',
    'takeout',
    'delivery',
    'walk_in'
);


ALTER TYPE "public"."order_type" OWNER TO "postgres";


CREATE TYPE "public"."payment_method" AS ENUM (
    'cash',
    'card',
    'gcash',
    'maya',
    'other'
);


ALTER TYPE "public"."payment_method" OWNER TO "postgres";


CREATE TYPE "public"."subscription_plan" AS ENUM (
    'starter',
    'growth',
    'pro'
);


ALTER TYPE "public"."subscription_plan" OWNER TO "postgres";


CREATE TYPE "public"."user_role" AS ENUM (
    'owner',
    'manager',
    'cashier',
    'kitchen_staff',
    'waiter'
);


ALTER TYPE "public"."user_role" OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."access_enforced"() RETURNS boolean
    LANGUAGE "sql" STABLE
    AS $$ select false $$;


ALTER FUNCTION "public"."access_enforced"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."add_credit"("p_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_order_id" "uuid", "p_created_at" timestamp with time zone DEFAULT "now"()) RETURNS "void"
    LANGUAGE "plpgsql"
    AS $$
begin
  insert into credit_transactions
    (id, customer_id, business_id, type, amount, amount_remaining,
     is_settled, note, order_id, created_at)
  values
    (p_id, p_customer_id, p_business_id, 'credit', p_amount, p_amount,
     false, p_note, p_order_id, p_created_at)
  on conflict (id) do nothing;

  if found then  -- only the first call changes the balance
    update credit_customers
       set total_owed = total_owed + p_amount, updated_at = now()
     where id = p_customer_id;
  end if;
end $$;


ALTER FUNCTION "public"."add_credit"("p_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_order_id" "uuid", "p_created_at" timestamp with time zone) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_change_plan"("p_business_id" "uuid", "p_new_plan" "text", "p_admin_user_id" "uuid", "p_trial_ends_at" timestamp with time zone DEFAULT NULL::timestamp with time zone, "p_duration_months" integer DEFAULT NULL::integer, "p_metadata" "jsonb" DEFAULT '{}'::"jsonb") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_old_plan                    subscription_plan;
  v_old_subscription_expires_at timestamptz;
  v_new_subscription_expires_at timestamptz;
  v_base_from                   timestamptz;
  v_blockers                    jsonb;
begin
  select subscription_plan, subscription_expires_at
  into v_old_plan, v_old_subscription_expires_at
  from public.businesses
  where id = p_business_id
  for update;

  if not found then
    raise exception 'business % not found', p_business_id;
  end if;

  -- Only when the plan actually changes, so same-plan renewals never get blocked.
  if v_old_plan::text is distinct from p_new_plan then
    v_blockers := public.check_downgrade(p_business_id, p_new_plan);
    if jsonb_array_length(v_blockers) > 0 then
      raise exception 'downgrade_blocked' using detail = v_blockers::text;
    end if;
  end if;

  if p_duration_months is not null then
    if p_duration_months <= 0 then
      raise exception 'p_duration_months must be positive, got %', p_duration_months;
    end if;
    v_base_from := greatest(now(), coalesce(v_old_subscription_expires_at, now()));
    v_new_subscription_expires_at := v_base_from + (p_duration_months || ' months')::interval;
  else
    v_new_subscription_expires_at := v_old_subscription_expires_at;
  end if;

  update public.businesses
  set subscription_plan       = p_new_plan::subscription_plan,
      trial_ends_at           = coalesce(p_trial_ends_at, trial_ends_at),
      subscription_expires_at = v_new_subscription_expires_at,
      updated_at              = now()
  where id = p_business_id;

  insert into public.admin_activity_logs (admin_user_id, action, target_type, target_id, metadata)
  values (
    p_admin_user_id, 'change_plan', 'business', p_business_id::text,
    p_metadata || jsonb_build_object(
      'previous_plan', v_old_plan,
      'new_plan', p_new_plan,
      'trial_ends_at', p_trial_ends_at,
      'duration_months', p_duration_months,
      'previous_subscription_expires_at', v_old_subscription_expires_at,
      'new_subscription_expires_at', v_new_subscription_expires_at
    )
  );
end;
$$;


ALTER FUNCTION "public"."admin_change_plan"("p_business_id" "uuid", "p_new_plan" "text", "p_admin_user_id" "uuid", "p_trial_ends_at" timestamp with time zone, "p_duration_months" integer, "p_metadata" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_extend_trial"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_trial_ends_at" timestamp with time zone, "p_metadata" "jsonb" DEFAULT '{}'::"jsonb") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_old_trial_ends_at timestamp with time zone;
BEGIN
  -- Capture previous value before it's overwritten.
  SELECT trial_ends_at INTO v_old_trial_ends_at
  FROM public.businesses
  WHERE id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'business % not found', p_business_id;
  END IF;

  UPDATE public.businesses
  SET trial_ends_at = p_trial_ends_at,
      updated_at    = now()
  WHERE id = p_business_id;

  INSERT INTO public.admin_activity_logs (admin_user_id, action, target_type, target_id, metadata)
  VALUES (
    p_admin_user_id,
    'extend_trial',
    'business',
    p_business_id::text,
    p_metadata || jsonb_build_object(
      'previous_trial_ends_at', v_old_trial_ends_at,
      'new_trial_ends_at',      p_trial_ends_at
    )
  );
END;
$$;


ALTER FUNCTION "public"."admin_extend_trial"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_trial_ends_at" timestamp with time zone, "p_metadata" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_manage_admin_user"("p_target_admin_id" "uuid", "p_action" "text", "p_admin_user_id" "uuid", "p_role" "text" DEFAULT NULL::"text", "p_metadata" "jsonb" DEFAULT '{}'::"jsonb") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_other_active_admins int;
begin
  if p_action not in ('deactivate', 'reactivate', 'set_role') then
    raise exception 'invalid action: %', p_action;
  end if;

  -- Guardrail 1: never let a platform_admin deactivate their own row.
  if p_action = 'deactivate' and p_target_admin_id = p_admin_user_id then
    raise exception 'cannot deactivate your own admin account';
  end if;

  -- Guardrail 2: never remove the last active platform_admin — via
  -- deactivation OR a role downgrade — since that locks everyone out of
  -- /admin/settings with no way back short of a direct DB edit.
  if p_action in ('deactivate', 'set_role') then
    select count(*) into v_other_active_admins
    from public.admin_users
    where role = 'platform_admin' and is_active = true
      and id != p_target_admin_id;

    if v_other_active_admins = 0 and exists (
      select 1 from public.admin_users
      where id = p_target_admin_id and role = 'platform_admin' and is_active = true
    ) then
      raise exception 'cannot remove the last active platform_admin';
    end if;
  end if;

  if p_action = 'deactivate' then
    update public.admin_users set is_active = false, updated_at = now()
    where id = p_target_admin_id;
  elsif p_action = 'reactivate' then
    update public.admin_users set is_active = true, updated_at = now()
    where id = p_target_admin_id;
  elsif p_action = 'set_role' then
    if p_role not in ('platform_admin', 'platform_support', 'platform_viewer') then
      raise exception 'invalid role: %', p_role;
    end if;
    update public.admin_users set role = p_role, updated_at = now()
    where id = p_target_admin_id;
  end if;

  if not found then
    raise exception 'admin user not found: %', p_target_admin_id;
  end if;

  insert into public.admin_activity_logs (admin_user_id, action, target_type, target_id, metadata)
  values (p_admin_user_id, 'admin_user.' || p_action, 'admin_user', p_target_admin_id::text, p_metadata);
end;
$$;


ALTER FUNCTION "public"."admin_manage_admin_user"("p_target_admin_id" "uuid", "p_action" "text", "p_admin_user_id" "uuid", "p_role" "text", "p_metadata" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_record_payment"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_amount" numeric, "p_currency" "text", "p_status" "text", "p_reference" "text", "p_metadata" "jsonb" DEFAULT '{}'::"jsonb") RETURNS "uuid"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_payment_id uuid;
begin
  if not exists (select 1 from public.businesses where id = p_business_id) then
    raise exception 'business % not found', p_business_id;
  end if;

  insert into public.payments (business_id, amount, currency, status, provider, reference)
  values (p_business_id, p_amount, p_currency, p_status, 'manual', p_reference)
  returning id into v_payment_id;

  insert into public.admin_activity_logs (admin_user_id, action, target_type, target_id, metadata)
  values (
    p_admin_user_id,
    'record_manual_payment',
    'payment',
    v_payment_id::text,
    p_metadata || jsonb_build_object('business_id', p_business_id, 'amount', p_amount, 'status', p_status)
  );

  return v_payment_id;
end;
$$;


ALTER FUNCTION "public"."admin_record_payment"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_amount" numeric, "p_currency" "text", "p_status" "text", "p_reference" "text", "p_metadata" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_schema_set_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."admin_schema_set_updated_at"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."admin_set_business_active"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_is_active" boolean, "p_metadata" "jsonb" DEFAULT '{}'::"jsonb") RETURNS "void"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
DECLARE
  v_old_is_active boolean;
  v_action        text;
BEGIN
  SELECT is_active INTO v_old_is_active
  FROM public.businesses
  WHERE id = p_business_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'business % not found', p_business_id;
  END IF;

  UPDATE public.businesses
  SET is_active  = p_is_active,
      updated_at = now()
  WHERE id = p_business_id;

  v_action := CASE WHEN p_is_active THEN 'reactivate' ELSE 'suspend' END;

  INSERT INTO public.admin_activity_logs (admin_user_id, action, target_type, target_id, metadata)
  VALUES (
    p_admin_user_id,
    v_action,
    'business',
    p_business_id::text,
    p_metadata || jsonb_build_object(
      'previous_is_active', v_old_is_active,
      'new_is_active',      p_is_active
    )
  );
END;
$$;


ALTER FUNCTION "public"."admin_set_business_active"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_is_active" boolean, "p_metadata" "jsonb") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."apply_credit_payment"("p_payment_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_created_at" timestamp with time zone DEFAULT "now"()) RETURNS numeric
    LANGUAGE "plpgsql"
    AS $$
declare
  v_remaining numeric := p_amount;
  v_applied numeric;
  v_total numeric := 0;
  r record;
begin
  insert into credit_transactions
    (id, customer_id, business_id, type, amount, amount_remaining,
     is_settled, note, created_at)
  values
    (p_payment_id, p_customer_id, p_business_id, 'payment', p_amount, 0,
     true, p_note, p_created_at)
  on conflict (id) do nothing;
  if not found then return 0; end if;  -- already applied

  for r in
    select id, amount_remaining from credit_transactions
    where customer_id = p_customer_id and type = 'credit' and is_settled = false
    order by created_at asc
    for update
  loop
    exit when v_remaining <= 0;
    v_applied := least(v_remaining, r.amount_remaining);
    update credit_transactions
       set amount_remaining = amount_remaining - v_applied,
           is_settled = (amount_remaining - v_applied) <= 0,
           settled_at = case when (amount_remaining - v_applied) <= 0
                             then now() else null end
     where id = r.id;
    insert into credit_settlements (payment_tx_id, credit_tx_id, amount_applied)
    values (p_payment_id, r.id, v_applied);
    v_remaining := v_remaining - v_applied;
    v_total := v_total + v_applied;
  end loop;

  update credit_customers
     set total_owed = greatest(0, total_owed - v_total), updated_at = now()
   where id = p_customer_id;
  return v_total;
end $$;


ALTER FUNCTION "public"."apply_credit_payment"("p_payment_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_created_at" timestamp with time zone) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."apply_stock_change"("p_business_id" "uuid", "p_product_id" "uuid", "p_variant_id" "uuid", "p_delta" integer, "p_action" "public"."inventory_action", "p_performed_by" "uuid", "p_notes" "text", "p_idempotency_key" "text") RETURNS "void"
    LANGUAGE "plpgsql"
    AS $$
declare v_before int; v_after int;
begin
  if p_idempotency_key is not null and exists
     (select 1 from inventory_logs where idempotency_key = p_idempotency_key) then
    return;
  end if;
  if p_variant_id is null then
    select stock_quantity into v_before from products where id = p_product_id for update;
    v_after := greatest(0, v_before + p_delta);
    update products set stock_quantity = v_after, is_available = v_after > 0,
      updated_at = now() where id = p_product_id;
  else
    select stock_quantity into v_before from product_variants where id = p_variant_id for update;
    v_after := greatest(0, v_before + p_delta);
    update product_variants set stock_quantity = v_after, updated_at = now()
      where id = p_variant_id;
  end if;
  insert into inventory_logs (business_id, product_id, variant_id, action,
    quantity_change, quantity_before, quantity_after, performed_by, notes, idempotency_key)
  values (p_business_id, p_product_id, p_variant_id, p_action,
    v_after - v_before, v_before, v_after, p_performed_by, p_notes, p_idempotency_key);
end $$;


ALTER FUNCTION "public"."apply_stock_change"("p_business_id" "uuid", "p_product_id" "uuid", "p_variant_id" "uuid", "p_delta" integer, "p_action" "public"."inventory_action", "p_performed_by" "uuid", "p_notes" "text", "p_idempotency_key" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."assign_order_number"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_date date := coalesce(new.order_date,
    (coalesce(new.created_at, now()) at time zone 'Asia/Manila')::date);
begin
  insert into public.business_order_counters (business_id, counter_date, last_number)
  values (new.business_id, v_date, 1)
  on conflict (business_id, counter_date)
  do update set last_number = business_order_counters.last_number + 1
  returning last_number into new.order_number;
  return new;
end;
$$;


ALTER FUNCTION "public"."assign_order_number"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."business_is_unclaimed"("p_business_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  select not exists (
    select 1 from public.profiles where business_id = p_business_id
  );
$$;


ALTER FUNCTION "public"."business_is_unclaimed"("p_business_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."can_create_order"("p_business_id" "uuid", "p_created_at" timestamp with time zone) RETURNS boolean
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_active boolean;
  v_end timestamptz;
begin
  if not public.access_enforced() then return true; end if;

  select b.is_active,
         greatest(coalesce(b.trial_ends_at, '-infinity'::timestamptz),
                  coalesce(b.subscription_expires_at, '-infinity'::timestamptz))
    into v_active, v_end
  from public.businesses b where b.id = p_business_id;

  if not found or not v_active then return false; end if;
  if v_end > now() then return true; end if;

  -- 7-day sync grace, matching the app's offline grace: an order the device
  -- created BEFORE expiry may still sync for 7 days afterwards.
  return p_created_at <= v_end and now() <= v_end + interval '7 days';
end $$;


ALTER FUNCTION "public"."can_create_order"("p_business_id" "uuid", "p_created_at" timestamp with time zone) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."check_downgrade"("p_business_id" "uuid", "p_target_plan" "text") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  l jsonb := plan_limits(p_target_plan);
  v_count int;
  v_max int;
  blockers jsonb := '[]'::jsonb;
begin
  if l is null then
    raise exception 'unknown plan %', p_target_plan;
  end if;

  -- Staff (non-owner, active)
  v_max := (l->>'max_staff')::int;
  if v_max is not null then
    select count(*) into v_count from staff_members
    where business_id = p_business_id and role <> 'owner' and is_active;
    if v_count > v_max then
      blockers := blockers || jsonb_build_array(jsonb_build_object(
        'limit','staff','current',v_count,'allowed',v_max,'must_remove',v_count - v_max));
    end if;
  end if;

  -- Active promos
  v_max := (l->>'max_active_promos')::int;
  if v_max is not null then
    select count(*) into v_count from promos
    where business_id = p_business_id and is_active;
    if v_count > v_max then
      blockers := blockers || jsonb_build_array(jsonb_build_object(
        'limit','promos','current',v_count,'allowed',v_max,'must_remove',v_count - v_max));
    end if;
  end if;

  if (l->>'tables_included')::boolean then
    -- Plan keeps tables: enforce counts (matters for Pro -> Growth)
    v_max := (l->>'max_tables')::int;
    if v_max is not null then
      select count(*) into v_count from restaurant_tables
      where business_id = p_business_id and is_active;
      if v_count > v_max then
        blockers := blockers || jsonb_build_array(jsonb_build_object(
          'limit','tables','current',v_count,'allowed',v_max,'must_remove',v_count - v_max));
      end if;
    end if;
    v_max := (l->>'max_rooms')::int;
    if v_max is not null then
      select count(*) into v_count from restaurant_rooms
      where business_id = p_business_id;
      if v_count > v_max then
        blockers := blockers || jsonb_build_array(jsonb_build_object(
          'limit','rooms','current',v_count,'allowed',v_max,'must_remove',v_count - v_max));
      end if;
    end if;
  else
    -- Plan drops tables/kitchen: table data is kept (hidden), but unpaid
    -- open orders would be stranded, so they must be settled or cancelled.
    select count(*) into v_count from orders
    where business_id = p_business_id
      and paid_at is null
      and status::text in ('pending','preparing','ready');
    if v_count > 0 then
      blockers := blockers || jsonb_build_array(jsonb_build_object(
        'limit','open_orders','current',v_count,'allowed',0,'must_remove',v_count));
    end if;
  end if;

  return blockers;
end;
$$;


ALTER FUNCTION "public"."check_downgrade"("p_business_id" "uuid", "p_target_plan" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."cleanup_old_data"() RETURNS "void"
    LANGUAGE "plpgsql"
    AS $$
begin
  delete from public.inventory_logs
    where created_at < now() - interval '90 days' and public.is_business_live(business_id);
  delete from public.kitchen_tickets
    where created_at < now() - interval '30 days' and public.is_business_live(business_id);
  delete from public.order_items
    where order_id in (
      select id from public.orders
      where created_at < now() - interval '6 months'
        and status in ('completed', 'cancelled')
        and public.is_business_live(business_id));
  delete from public.orders
    where created_at < now() - interval '6 months'
      and status in ('completed', 'cancelled')
      and public.is_business_live(business_id);
end;
$$;


ALTER FUNCTION "public"."cleanup_old_data"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."decrement_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) RETURNS "void"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
  UPDATE public.credit_customers
  SET
    total_owed = GREATEST(0, total_owed - p_amount),
    updated_at = now()
  WHERE id = p_customer_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'credit_customer not found: %', p_customer_id;
  END IF;
END;
$$;


ALTER FUNCTION "public"."decrement_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."decrement_stock"("p_product_id" "uuid", "p_qty" integer) RETURNS "void"
    LANGUAGE "sql"
    AS $$
  UPDATE products
  SET stock_quantity = GREATEST(stock_quantity - p_qty, 0),
      updated_at = now()
  WHERE id = p_product_id;
$$;


ALTER FUNCTION "public"."decrement_stock"("p_product_id" "uuid", "p_qty" integer) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."effective_plan_limits"("p_business_id" "uuid") RETURNS "jsonb"
    LANGUAGE "plpgsql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_plan text; v_mode text;
begin
  select subscription_plan::text into v_plan
  from businesses where id = p_business_id;
  select dining_mode into v_mode
  from business_configs where business_id = p_business_id;

  if v_plan = 'growth' and v_mode = 'samgyup' then
    return plan_limits(v_plan)
           || jsonb_build_object('max_tables', 60, 'max_rooms', 5);
  end if;
  return plan_limits(v_plan);
end;
$$;


ALTER FUNCTION "public"."effective_plan_limits"("p_business_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_promo_limit"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_plan text;
  v_max int;
  v_count int;
begin
  if NEW.is_active is not true then
    return NEW;
  end if;
  -- On UPDATE, only inactive -> active can add to the count.
  if TG_OP = 'UPDATE' and OLD.is_active is true then
    return NEW;
  end if;

  select subscription_plan::text into v_plan
  from businesses where id = NEW.business_id for update;

  v_max := (plan_limits(v_plan)->>'max_active_promos')::int;
  if v_max is not null then
    select count(*) into v_count from promos
    where business_id = NEW.business_id and is_active
      and id is distinct from NEW.id;
    if v_count >= v_max then
      raise exception 'promo_limit_exceeded';
    end if;
  end if;
  return NEW;
end;
$$;


ALTER FUNCTION "public"."enforce_promo_limit"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_room_limit"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_plan text; l jsonb; v_max int; v_count int;
begin
  if NEW.business_id is null then return NEW; end if;

  select subscription_plan::text into v_plan
  from businesses where id = NEW.business_id for update;

  l := effective_plan_limits(NEW.business_id);   -- changed line
  if l is null then return NEW; end if;
  if not (l->>'tables_included')::boolean then
    raise exception 'room_limit_exceeded';
  end if;

  v_max := (l->>'max_rooms')::int;
  if v_max is not null then
    select count(*) into v_count from restaurant_rooms
    where business_id = NEW.business_id;
    if v_count >= v_max then raise exception 'room_limit_exceeded'; end if;
  end if;
  return NEW;
end;
$$;


ALTER FUNCTION "public"."enforce_room_limit"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_staff_limit"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_plan text;
  v_max int;
  v_count int;
begin
  if NEW.role = 'owner' or NEW.is_active is not true then
    return NEW;
  end if;
  -- On UPDATE, only a reactivation (false -> true) can add to the count.
  if TG_OP = 'UPDATE' and OLD.is_active is true and OLD.role <> 'owner' then
    return NEW;
  end if;

  select subscription_plan::text into v_plan
  from businesses where id = NEW.business_id for update;

  v_max := (plan_limits(v_plan)->>'max_staff')::int;
  if v_max is not null then
    select count(*) into v_count from staff_members
    where business_id = NEW.business_id and role <> 'owner' and is_active
      and id is distinct from NEW.id;
    if v_count >= v_max then
      raise exception 'staff_limit_exceeded';
    end if;
  end if;
  return NEW;
end;
$$;


ALTER FUNCTION "public"."enforce_staff_limit"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."enforce_table_limit"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare
  v_plan text; l jsonb; v_max int; v_count int;
begin
  if NEW.is_active is not true then return NEW; end if;
  if TG_OP = 'UPDATE' and OLD.is_active is true then return NEW; end if;

  select subscription_plan::text into v_plan
  from businesses where id = NEW.business_id for update;

  l := effective_plan_limits(NEW.business_id);   -- changed line
  if l is null then return NEW; end if;
  if not (l->>'tables_included')::boolean then
    raise exception 'table_limit_exceeded';
  end if;

  v_max := (l->>'max_tables')::int;
  if v_max is not null then
    select count(*) into v_count from restaurant_tables
    where business_id = NEW.business_id and is_active
      and id is distinct from NEW.id;
    if v_count >= v_max then raise exception 'table_limit_exceeded'; end if;
  end if;
  return NEW;
end;
$$;


ALTER FUNCTION "public"."enforce_table_limit"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."get_my_business_id"() RETURNS "uuid"
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT business_id FROM profiles WHERE id = auth.uid();
$$;


ALTER FUNCTION "public"."get_my_business_id"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."increment_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) RETURNS "void"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
  UPDATE public.credit_customers
  SET
    total_owed = total_owed + p_amount,
    updated_at = now()
  WHERE id = p_customer_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'credit_customer not found: %', p_customer_id;
  END IF;
END;
$$;


ALTER FUNCTION "public"."increment_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."increment_shift_expenses"("p_shift_id" "uuid", "p_amount" numeric) RETURNS "void"
    LANGUAGE "plpgsql"
    SET "search_path" TO 'public'
    AS $$
BEGIN
  UPDATE public.cashier_shifts
  SET expenses = expenses + p_amount
  WHERE id = p_shift_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'cashier_shift not found: %', p_shift_id;
  END IF;
END;
$$;


ALTER FUNCTION "public"."increment_shift_expenses"("p_shift_id" "uuid", "p_amount" numeric) OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_business_live"("p_business_id" "uuid") RETURNS boolean
    LANGUAGE "sql" STABLE
    AS $$
  select exists (
    select 1 from public.businesses b
    where b.id = p_business_id and b.is_active
      and (b.trial_ends_at > now() or b.subscription_expires_at > now())
  );
$$;


ALTER FUNCTION "public"."is_business_live"("p_business_id" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."is_platform_admin"("required_role" "text" DEFAULT NULL::"text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.admin_users
    WHERE auth_user_id = auth.uid()
      AND is_active = true
      AND (required_role IS NULL OR role = required_role)
  );
$$;


ALTER FUNCTION "public"."is_platform_admin"("required_role" "text") OWNER TO "postgres";


COMMENT ON FUNCTION "public"."is_platform_admin"("required_role" "text") IS 'True if the current session belongs to an active admin_users row. Pass a role to require that specific role. Used in RLS policies and as the Flutter client-side gate (Phase 4).';



CREATE OR REPLACE FUNCTION "public"."list_admin_users"() RETURNS TABLE("id" "uuid", "auth_user_id" "uuid", "email" "text", "role" "text", "is_active" boolean, "created_at" timestamp with time zone, "updated_at" timestamp with time zone)
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  -- Scoped to platform_admin specifically, not "any active admin" — the
  -- required_role arg is what makes that distinction (matches how the
  -- Edge Function below calls is_platform_admin too).
  if not public.is_platform_admin('platform_admin') then
    raise exception 'forbidden: platform_admin required';
  end if;

  return query
    select au.id, au.auth_user_id, u.email::text, au.role, au.is_active,
           au.created_at, au.updated_at
    from public.admin_users au
    join auth.users u on u.id = au.auth_user_id
    order by au.created_at asc;
end;
$$;


ALTER FUNCTION "public"."list_admin_users"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."lock_dining_mode"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
begin
  if NEW.dining_mode is distinct from OLD.dining_mode
     and coalesce(auth.role(), '') = 'authenticated'
     and not exists (
       select 1 from admin_users
       where auth_user_id = auth.uid() and is_active
         and role = 'platform_admin') then
    raise exception 'dining_mode_locked';
  end if;
  return NEW;
end;
$$;


ALTER FUNCTION "public"."lock_dining_mode"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."next_order_number"("p_business_id" "uuid", "p_tz" "text" DEFAULT 'Asia/Manila'::"text") RETURNS integer
    LANGUAGE "plpgsql" SECURITY DEFINER
    AS $$
declare v_date date := (now() at time zone p_tz)::date; v_num integer;
begin
  insert into public.business_order_counters (business_id, counter_date, last_number)
  values (p_business_id, v_date, 1)
  on conflict (business_id, counter_date)
  do update set last_number = business_order_counters.last_number + 1
  returning last_number into v_num;
  return v_num;
end $$;


ALTER FUNCTION "public"."next_order_number"("p_business_id" "uuid", "p_tz" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."orders_set_order_date"() RETURNS "trigger"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'public'
    AS $$
declare v_cutoff integer;
begin
  select coalesce(business_day_cutoff_hour, 0) into v_cutoff
  from public.businesses where id = new.business_id;
  new.order_date := (
    (coalesce(new.created_at, now()) at time zone 'Asia/Manila')
    - make_interval(hours => coalesce(v_cutoff, 0))
  )::date;
  return new;
end $$;


ALTER FUNCTION "public"."orders_set_order_date"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."plan_limits"("p_plan" "text") RETURNS "jsonb"
    LANGUAGE "sql" IMMUTABLE
    AS $$
  select case p_plan
    when 'starter' then jsonb_build_object(
      'max_staff', 2, 'max_active_promos', 5,
      'tables_included', false, 'max_tables', 0, 'max_rooms', 0)
    when 'growth' then jsonb_build_object(
      'max_staff', null, 'max_active_promos', null,
      'tables_included', true, 'max_tables', 6, 'max_rooms', 1)
    when 'pro' then jsonb_build_object(
      'max_staff', null, 'max_active_promos', null,
      'tables_included', true, 'max_tables', null, 'max_rooms', null)
  end;
$$;


ALTER FUNCTION "public"."plan_limits"("p_plan" "text") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."samgyup_assert_owned"("p_table" "text", "p_id" "uuid", "p_business" "uuid") RETURNS "void"
    LANGUAGE "plpgsql"
    AS $_$
declare ok boolean;
begin
  if p_id is null then return; end if;
  execute format(
    'select exists (select 1 from public.%I where id = $1 and business_id = $2)',
    p_table
  ) into ok using p_id, p_business;
  if not ok then
    raise exception 'samgyup: % % is not in this business', p_table, p_id
      using errcode = '23503';
  end if;
end $_$;


ALTER FUNCTION "public"."samgyup_assert_owned"("p_table" "text", "p_id" "uuid", "p_business" "uuid") OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."samgyup_clock_events_check_refs"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  perform public.samgyup_assert_owned('staff_members', new.staff_id, new.business_id);
  return new;
end $$;


ALTER FUNCTION "public"."samgyup_clock_events_check_refs"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."samgyup_package_items_check_refs"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  perform public.samgyup_assert_owned('products', new.product_id, new.business_id);
  return new;
end $$;


ALTER FUNCTION "public"."samgyup_package_items_check_refs"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."samgyup_refills_check_refs"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  perform public.samgyup_assert_owned('products',      new.product_id, new.business_id);
  perform public.samgyup_assert_owned('orders',        new.order_id,   new.business_id);
  perform public.samgyup_assert_owned('staff_members', new.staff_id,   new.business_id);
  if new.variant_id is not null and not exists (
    select 1 from public.product_variants v
    where v.id = new.variant_id and v.product_id = new.product_id
  ) then
    raise exception 'samgyup: variant % does not belong to product %',
      new.variant_id, new.product_id using errcode = '23503';
  end if;
  return new;
end $$;


ALTER FUNCTION "public"."samgyup_refills_check_refs"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."samgyup_sessions_check_refs"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  perform public.samgyup_assert_owned('restaurant_tables', new.table_id, new.business_id);
  perform public.samgyup_assert_owned('orders',            new.order_id, new.business_id);
  perform public.samgyup_assert_owned('staff_members',     new.staff_id, new.business_id);
  return new;
end $$;


ALTER FUNCTION "public"."samgyup_sessions_check_refs"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."samgyup_touch_row"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
begin
  if new.business_id is distinct from old.business_id then
    raise exception 'samgyup: business_id is immutable' using errcode = '23514';
  end if;
  new.version    := old.version + 1;
  new.updated_at := now();
  return new;
end $$;


ALTER FUNCTION "public"."samgyup_touch_row"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."server_now"() RETURNS timestamp with time zone
    LANGUAGE "sql" STABLE
    AS $$ select now(); $$;


ALTER FUNCTION "public"."server_now"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_business_trial_defaults"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  NEW.trial_started_at := now();
  NEW.trial_ends_at    := now() + interval '7 days';
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_business_trial_defaults"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."set_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."set_updated_at"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."summarize_and_cleanup"() RETURNS "void"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  -- Summarize orders into daily_business_stats
  INSERT INTO public.daily_business_stats (
    business_id, stat_date, total_orders, total_revenue,
    cash_revenue, gcash_revenue, other_revenue,
    total_discount, total_tax, avg_order_value
  )
  SELECT
    business_id,
    DATE(created_at) AS stat_date,
    COUNT(*) AS total_orders,
    SUM(total_amount) AS total_revenue,
    SUM(CASE WHEN payment_method = 'cash' THEN total_amount ELSE 0 END) AS cash_revenue,
    SUM(CASE WHEN payment_method = 'gcash' THEN total_amount ELSE 0 END) AS gcash_revenue,
    SUM(CASE WHEN payment_method NOT IN ('cash', 'gcash') THEN total_amount ELSE 0 END) AS other_revenue,
    SUM(discount_amount) AS total_discount,
    SUM(tax_amount) AS total_tax,
    AVG(total_amount) AS avg_order_value
  FROM public.orders
  WHERE status = 'completed'
    AND created_at < NOW() - INTERVAL '30 days'
  GROUP BY business_id, DATE(created_at)
  ON CONFLICT (business_id, stat_date) DO NOTHING;

  -- Summarize product sales into daily_product_stats
  INSERT INTO public.daily_product_stats (
    business_id, product_id, product_name, stat_date, total_sold, total_revenue
  )
  SELECT
    o.business_id,
    oi.product_id,
    oi.product_name,
    DATE(o.created_at) AS stat_date,
    SUM(oi.quantity) AS total_sold,
    SUM(oi.subtotal) AS total_revenue
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE o.status = 'completed'
    AND o.created_at < NOW() - INTERVAL '30 days'
  GROUP BY o.business_id, oi.product_id, oi.product_name, DATE(o.created_at)
  ON CONFLICT (business_id, product_id, stat_date) DO NOTHING;

  -- Delete old raw data (already summarized)
  DELETE FROM public.inventory_logs 
    WHERE created_at < NOW() - INTERVAL '30 days';

  DELETE FROM public.kitchen_tickets 
    WHERE created_at < NOW() - INTERVAL '30 days';

  DELETE FROM public.order_items 
    WHERE order_id IN (
      SELECT id FROM public.orders 
      WHERE created_at < NOW() - INTERVAL '30 days'
      AND status IN ('completed', 'cancelled')
    );

  DELETE FROM public.orders 
    WHERE created_at < NOW() - INTERVAL '30 days'
    AND status IN ('completed', 'cancelled');

END;
$$;


ALTER FUNCTION "public"."summarize_and_cleanup"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."sync_product_availability"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  IF NEW.track_inventory = true THEN
    IF EXISTS (
      SELECT 1 FROM public.product_variants
      WHERE product_id = NEW.id AND is_active = true
    ) THEN
      NEW.is_available := true;
    ELSE
      NEW.is_available := NEW.stock_quantity > 0;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;


ALTER FUNCTION "public"."sync_product_availability"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."touch_parent_product"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN
  UPDATE public.products
  SET updated_at = now()
  WHERE id = COALESCE(NEW.product_id, OLD.product_id);
  RETURN COALESCE(NEW, OLD);
END;
$$;


ALTER FUNCTION "public"."touch_parent_product"() OWNER TO "postgres";


CREATE OR REPLACE FUNCTION "public"."update_updated_at"() RETURNS "trigger"
    LANGUAGE "plpgsql"
    AS $$
BEGIN NEW.updated_at = now(); RETURN NEW; END;
$$;


ALTER FUNCTION "public"."update_updated_at"() OWNER TO "postgres";

SET default_tablespace = '';

SET default_table_access_method = "heap";


CREATE TABLE IF NOT EXISTS "public"."admin_activity_logs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "admin_user_id" "uuid" NOT NULL,
    "action" "text" NOT NULL,
    "target_type" "text",
    "target_id" "text",
    "metadata" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."admin_activity_logs" OWNER TO "postgres";


COMMENT ON TABLE "public"."admin_activity_logs" IS 'Append-only log of admin actions. Written atomically alongside the action itself (Edge Functions in Phase 2+).';



CREATE TABLE IF NOT EXISTS "public"."admin_users" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "auth_user_id" "uuid" NOT NULL,
    "role" "text" DEFAULT 'platform_support'::"text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "admin_users_role_check" CHECK (("role" = ANY (ARRAY['platform_admin'::"text", 'platform_support'::"text", 'platform_viewer'::"text"])))
);


ALTER TABLE "public"."admin_users" OWNER TO "postgres";


COMMENT ON TABLE "public"."admin_users" IS 'Platform-level admin accounts. Separate from profiles (business-scoped). No RLS yet — added in Phase 2.';



CREATE TABLE IF NOT EXISTS "public"."audit_logs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "performed_by_staff_id" "uuid",
    "performed_by_staff_name" "text" NOT NULL,
    "performed_by_role" "text" NOT NULL,
    "authorised_by_staff_id" "uuid",
    "authorised_by_staff_name" "text",
    "action_type" "text" NOT NULL,
    "entity_type" "text",
    "entity_id" "text",
    "description" "text" NOT NULL,
    "metadata" "jsonb",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."audit_logs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."business_configs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "tax_rate" numeric(5,2) DEFAULT 0.00 NOT NULL,
    "receipt_footer" "text",
    "allow_discounts" boolean DEFAULT true NOT NULL,
    "require_table_on_order" boolean DEFAULT false NOT NULL,
    "enable_kitchen_display" boolean DEFAULT false NOT NULL,
    "enable_table_management" boolean DEFAULT false NOT NULL,
    "num_tables" integer DEFAULT 0,
    "enable_barcode_scanner" boolean DEFAULT false NOT NULL,
    "enable_inventory_alerts" boolean DEFAULT false NOT NULL,
    "low_stock_threshold" integer DEFAULT 5,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "role_permissions" "jsonb" DEFAULT '{"cashier": ["pos", "orders", "utang"], "kitchen": ["kitchen"], "manager": ["pos", "orders", "kitchen", "inventory", "utang", "reports"]}'::"jsonb" NOT NULL,
    "kitchen_mode" "text" DEFAULT 'single_device'::"text" NOT NULL,
    "dining_mode" "text" DEFAULT 'standard'::"text" NOT NULL,
    CONSTRAINT "business_configs_dining_mode_check" CHECK (("dining_mode" = ANY (ARRAY['standard'::"text", 'samgyup'::"text"])))
);


ALTER TABLE "public"."business_configs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."business_order_counters" (
    "business_id" "uuid" NOT NULL,
    "last_number" integer DEFAULT 0 NOT NULL,
    "counter_date" "date" DEFAULT (("now"() AT TIME ZONE 'Asia/Manila'::"text"))::"date" NOT NULL
);


ALTER TABLE "public"."business_order_counters" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."businesses" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "business_type" "public"."business_type" NOT NULL,
    "subscription_plan" "public"."subscription_plan" DEFAULT 'starter'::"public"."subscription_plan" NOT NULL,
    "logo_url" "text",
    "address" "text",
    "phone" "text",
    "email" "text",
    "currency" "text" DEFAULT 'PHP'::"text" NOT NULL,
    "timezone" "text" DEFAULT 'Asia/Manila'::"text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "trial_started_at" timestamp with time zone,
    "trial_ends_at" timestamp with time zone,
    "subscription_expires_at" timestamp with time zone,
    "business_day_cutoff_hour" integer DEFAULT 0 NOT NULL,
    CONSTRAINT "businesses_business_day_cutoff_hour_check" CHECK ((("business_day_cutoff_hour" >= 0) AND ("business_day_cutoff_hour" <= 12)))
);


ALTER TABLE "public"."businesses" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."cashier_shifts" (
    "id" "uuid" NOT NULL,
    "business_id" "uuid" NOT NULL,
    "staff_id" "uuid" NOT NULL,
    "staff_name" "text" NOT NULL,
    "opening_cash" numeric DEFAULT 0 NOT NULL,
    "opened_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "closed_at" timestamp with time zone,
    "actual_cash_count" numeric,
    "notes" "text",
    "total_sales" numeric DEFAULT 0 NOT NULL,
    "cash_sales" numeric DEFAULT 0 NOT NULL,
    "gcash_sales" numeric DEFAULT 0 NOT NULL,
    "other_sales" numeric DEFAULT 0 NOT NULL,
    "credit_given" numeric DEFAULT 0 NOT NULL,
    "expenses" numeric DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "device_id" "text",
    "tips_collected" numeric(12,2) DEFAULT 0 NOT NULL,
    "credits_paid" numeric DEFAULT 0 NOT NULL,
    CONSTRAINT "cashier_shifts_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'closed'::"text"])))
);


ALTER TABLE "public"."cashier_shifts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."cashier_shifts_backup_20261104" (
    "id" "uuid",
    "business_id" "uuid",
    "staff_id" "uuid",
    "staff_name" "text",
    "opening_cash" numeric,
    "opened_at" timestamp with time zone,
    "status" "text",
    "closed_at" timestamp with time zone,
    "actual_cash_count" numeric,
    "notes" "text",
    "total_sales" numeric,
    "cash_sales" numeric,
    "gcash_sales" numeric,
    "other_sales" numeric,
    "credit_given" numeric,
    "expenses" numeric,
    "created_at" timestamp with time zone,
    "device_id" "text",
    "tips_collected" numeric(12,2),
    "credits_paid" numeric
);


ALTER TABLE "public"."cashier_shifts_backup_20261104" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."categories" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "icon" "text",
    "sort_order" integer DEFAULT 0 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."categories" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."credit_customers" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "phone" "text" NOT NULL,
    "total_owed" numeric DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."credit_customers" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."credit_settlements" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "payment_tx_id" "uuid" NOT NULL,
    "credit_tx_id" "uuid" NOT NULL,
    "amount_applied" numeric NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "credit_settlements_amount_applied_check" CHECK (("amount_applied" > (0)::numeric))
);


ALTER TABLE "public"."credit_settlements" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."credit_transactions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "customer_id" "uuid" NOT NULL,
    "business_id" "uuid" NOT NULL,
    "type" "text" NOT NULL,
    "amount" numeric NOT NULL,
    "note" "text",
    "order_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "amount_remaining" numeric,
    "is_settled" boolean DEFAULT false NOT NULL,
    "settled_at" timestamp with time zone,
    CONSTRAINT "credit_transactions_amount_check" CHECK (("amount" > (0)::numeric)),
    CONSTRAINT "credit_transactions_type_check" CHECK (("type" = ANY (ARRAY['credit'::"text", 'payment'::"text"])))
);


ALTER TABLE "public"."credit_transactions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."daily_business_stats" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "stat_date" "date" NOT NULL,
    "total_orders" integer DEFAULT 0 NOT NULL,
    "total_revenue" numeric DEFAULT 0 NOT NULL,
    "cash_revenue" numeric DEFAULT 0 NOT NULL,
    "gcash_revenue" numeric DEFAULT 0 NOT NULL,
    "other_revenue" numeric DEFAULT 0 NOT NULL,
    "total_discount" numeric DEFAULT 0 NOT NULL,
    "total_tax" numeric DEFAULT 0 NOT NULL,
    "avg_order_value" numeric DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."daily_business_stats" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."daily_product_stats" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "product_id" "uuid",
    "product_name" "text" NOT NULL,
    "stat_date" "date" NOT NULL,
    "total_sold" integer DEFAULT 0 NOT NULL,
    "total_revenue" numeric DEFAULT 0 NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."daily_product_stats" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."inventory_logs" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "product_id" "uuid" NOT NULL,
    "action" "public"."inventory_action" NOT NULL,
    "quantity_change" integer NOT NULL,
    "quantity_before" integer NOT NULL,
    "quantity_after" integer NOT NULL,
    "performed_by" "uuid",
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "variant_id" "uuid",
    "idempotency_key" "text"
);


ALTER TABLE "public"."inventory_logs" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."kitchen_tickets" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "order_id" "uuid" NOT NULL,
    "business_id" "uuid" NOT NULL,
    "status" "public"."kitchen_status" DEFAULT 'queued'::"public"."kitchen_status" NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "round" integer DEFAULT 1 NOT NULL
);


ALTER TABLE "public"."kitchen_tickets" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."order_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "order_id" "uuid" NOT NULL,
    "product_id" "uuid",
    "product_name" "text" NOT NULL,
    "unit_price" numeric(10,2) NOT NULL,
    "quantity" integer DEFAULT 1 NOT NULL,
    "subtotal" numeric(10,2) NOT NULL,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "cost_at_sale" numeric DEFAULT 0 NOT NULL,
    "cost_price" numeric DEFAULT 0 NOT NULL,
    "promo_id" "uuid",
    "promo_group_id" "uuid",
    "variant_id" "uuid",
    "round" integer DEFAULT 1 NOT NULL,
    "discount_amount" numeric DEFAULT 0 NOT NULL,
    "discount_type" "text" DEFAULT 'fixed'::"text" NOT NULL,
    "kitchen_status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "line_kind" "text" DEFAULT 'item'::"text" NOT NULL,
    "guest_package_id" "uuid",
    CONSTRAINT "order_items_discount_type_check" CHECK (("discount_type" = ANY (ARRAY['fixed'::"text", 'percentage'::"text"]))),
    CONSTRAINT "order_items_kitchen_status_check" CHECK (("kitchen_status" = ANY (ARRAY['pending'::"text", 'preparing'::"text", 'ready'::"text", 'served'::"text"]))),
    CONSTRAINT "order_items_line_kind_check" CHECK (("line_kind" = ANY (ARRAY['item'::"text", 'package'::"text", 'overtime'::"text", 'refill'::"text"])))
);


ALTER TABLE "public"."order_items" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."order_payments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "order_id" "uuid" NOT NULL,
    "business_id" "uuid" NOT NULL,
    "method" "text" NOT NULL,
    "amount" numeric NOT NULL,
    "reference_number" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "order_payments_amount_check" CHECK (("amount" > (0)::numeric)),
    CONSTRAINT "order_payments_method_check" CHECK (("method" = ANY (ARRAY['cash'::"text", 'card'::"text", 'gcash'::"text", 'maya'::"text", 'credit'::"text"])))
);


ALTER TABLE "public"."order_payments" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."orders" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "table_id" "uuid",
    "cashier_id" "uuid",
    "order_number" integer NOT NULL,
    "order_type" "public"."order_type" DEFAULT 'walk_in'::"public"."order_type" NOT NULL,
    "status" "public"."order_status" DEFAULT 'pending'::"public"."order_status" NOT NULL,
    "subtotal" numeric(10,2) DEFAULT 0 NOT NULL,
    "tax_amount" numeric(10,2) DEFAULT 0 NOT NULL,
    "discount_amount" numeric(10,2) DEFAULT 0 NOT NULL,
    "total_amount" numeric(10,2) DEFAULT 0 NOT NULL,
    "payment_method" "public"."payment_method",
    "amount_tendered" numeric(10,2),
    "change_amount" numeric(10,2),
    "notes" "text",
    "paid_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "reference_number" "text",
    "tip_amount" numeric(12,2) DEFAULT 0 NOT NULL,
    "is_split_payment" boolean DEFAULT false NOT NULL,
    "idempotency_key" "text",
    "customer_name" "text",
    "shift_id" "uuid",
    "order_date" "date" NOT NULL
);


ALTER TABLE "public"."orders" OWNER TO "postgres";


CREATE SEQUENCE IF NOT EXISTS "public"."orders_order_number_seq"
    AS integer
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


ALTER SEQUENCE "public"."orders_order_number_seq" OWNER TO "postgres";


ALTER SEQUENCE "public"."orders_order_number_seq" OWNED BY "public"."orders"."order_number";



CREATE TABLE IF NOT EXISTS "public"."payments" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "amount" numeric NOT NULL,
    "currency" "text" DEFAULT 'PHP'::"text" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "provider" "text" DEFAULT 'manual'::"text" NOT NULL,
    "reference" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "payments_amount_check" CHECK (("amount" > (0)::numeric)),
    CONSTRAINT "payments_provider_check" CHECK (("provider" = ANY (ARRAY['manual'::"text", 'paymongo'::"text"]))),
    CONSTRAINT "payments_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'completed'::"text", 'failed'::"text", 'refunded'::"text"])))
);


ALTER TABLE "public"."payments" OWNER TO "postgres";


COMMENT ON TABLE "public"."payments" IS 'Payment records against businesses. Manual entries (provider=manual) only until Phase 8/PayMongo integration.';



CREATE TABLE IF NOT EXISTS "public"."product_components" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "parent_product_id" "uuid" NOT NULL,
    "component_product_id" "uuid" NOT NULL,
    "component_variant_id" "uuid",
    "quantity" integer NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "no_self_component" CHECK (("parent_product_id" <> "component_product_id")),
    CONSTRAINT "product_components_quantity_check" CHECK (("quantity" > 0))
);


ALTER TABLE "public"."product_components" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."product_variants" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "product_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "option_type" "text",
    "price_delta" numeric DEFAULT 0 NOT NULL,
    "sku" "text",
    "barcode" "text",
    "stock_quantity" integer DEFAULT 0 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "cost_price" numeric DEFAULT 0 NOT NULL
);


ALTER TABLE "public"."product_variants" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."products" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "category_id" "uuid",
    "name" "text" NOT NULL,
    "description" "text",
    "price" numeric(10,2) NOT NULL,
    "image_url" "text",
    "sku" "text",
    "barcode" "text",
    "track_inventory" boolean DEFAULT false NOT NULL,
    "stock_quantity" integer DEFAULT 0 NOT NULL,
    "is_available" boolean DEFAULT true NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "category_name" "text",
    "send_to_kitchen" boolean DEFAULT true NOT NULL,
    "cost_price" numeric DEFAULT 0 NOT NULL
);


ALTER TABLE "public"."products" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."profiles" (
    "id" "uuid" NOT NULL,
    "business_id" "uuid",
    "full_name" "text" NOT NULL,
    "role" "public"."user_role" DEFAULT 'owner'::"public"."user_role" NOT NULL,
    "avatar_url" "text",
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."profiles" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."promo_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "promo_id" "uuid" NOT NULL,
    "product_id" "uuid" NOT NULL,
    "variant_id" "uuid",
    "quantity" integer NOT NULL,
    "role" "text" DEFAULT 'bundle'::"text" NOT NULL,
    "choice_group" "text",
    "pick_count" integer,
    CONSTRAINT "promo_items_quantity_check" CHECK (("quantity" > 0)),
    CONSTRAINT "promo_items_role_check" CHECK (("role" = ANY (ARRAY['bundle'::"text", 'buy'::"text", 'get'::"text", 'choice'::"text"])))
);


ALTER TABLE "public"."promo_items" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."promos" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "description" "text",
    "image_url" "text",
    "promo_type" "text" NOT NULL,
    "bundle_price" numeric,
    "buy_quantity" integer,
    "get_quantity" integer,
    "get_discount_percent" numeric,
    "is_active" boolean DEFAULT true NOT NULL,
    "start_date" timestamp with time zone,
    "end_date" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "promos_promo_type_check" CHECK (("promo_type" = ANY (ARRAY['bundle'::"text", 'buy_x_get_y'::"text"])))
);


ALTER TABLE "public"."promos" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."public_sites" (
    "business_id" "uuid" NOT NULL,
    "slug" "text" NOT NULL,
    "accepting_orders" boolean DEFAULT false NOT NULL,
    "accepting_reservations" boolean DEFAULT false NOT NULL,
    "prep_minutes" integer DEFAULT 20 NOT NULL,
    "hours" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."public_sites" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."receipts" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "order_id" "uuid" NOT NULL,
    "receipt_number" "text" NOT NULL,
    "subtotal" numeric DEFAULT 0 NOT NULL,
    "tax_amount" numeric DEFAULT 0 NOT NULL,
    "discount_amount" numeric DEFAULT 0 NOT NULL,
    "total_amount" numeric DEFAULT 0 NOT NULL,
    "amount_tendered" numeric,
    "change_amount" numeric,
    "payment_method" "public"."payment_method",
    "business_name" "text" NOT NULL,
    "business_address" "text",
    "business_phone" "text",
    "business_email" "text",
    "tax_rate" numeric DEFAULT 0.00 NOT NULL,
    "currency" "text" DEFAULT 'PHP'::"text" NOT NULL,
    "footer_text" "text",
    "issued_by" "uuid",
    "issued_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "is_voided" boolean DEFAULT false NOT NULL,
    "voided_at" timestamp with time zone,
    "voided_by" "uuid",
    "void_reason" "text",
    "reprint_count" integer DEFAULT 0 NOT NULL,
    "last_reprinted_at" timestamp with time zone,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "reference_number" "text"
);


ALTER TABLE "public"."receipts" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."refill_requests" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "session_id" "uuid" NOT NULL,
    "table_id" "uuid" NOT NULL,
    "items" "jsonb" NOT NULL,
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "reject_reason" "text",
    "result" "jsonb",
    "client_request_id" "text" NOT NULL,
    "claimed_by" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "processed_at" timestamp with time zone,
    CONSTRAINT "refill_requests_items_check" CHECK ((("jsonb_typeof"("items") = 'array'::"text") AND (("jsonb_array_length"("items") >= 1) AND ("jsonb_array_length"("items") <= 20)))),
    CONSTRAINT "refill_requests_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'processing'::"text", 'sent'::"text", 'cancelled'::"text", 'rejected'::"text"])))
);


ALTER TABLE "public"."refill_requests" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."reservations" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "guest_name" "text" NOT NULL,
    "phone" "text" NOT NULL,
    "party_size" integer NOT NULL,
    "reserved_for" timestamp with time zone NOT NULL,
    "package_id" "uuid",
    "table_id" "uuid",
    "notes" "text",
    "status" "text" DEFAULT 'pending'::"text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "reservations_guest_name_check" CHECK (("length"("btrim"("guest_name")) > 0)),
    CONSTRAINT "reservations_party_size_check" CHECK ((("party_size" >= 1) AND ("party_size" <= 50))),
    CONSTRAINT "reservations_status_check" CHECK (("status" = ANY (ARRAY['pending'::"text", 'confirmed'::"text", 'cancelled'::"text", 'seated'::"text", 'no_show'::"text"])))
);


ALTER TABLE "public"."reservations" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."restaurant_rooms" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid",
    "name" "text" NOT NULL,
    "sort_order" integer DEFAULT 0,
    "created_at" timestamp with time zone DEFAULT "now"()
);


ALTER TABLE "public"."restaurant_rooms" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."restaurant_tables" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "table_number" "text" NOT NULL,
    "capacity" integer DEFAULT 4 NOT NULL,
    "is_occupied" boolean DEFAULT false NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "room_id" "uuid",
    "metadata" "jsonb" DEFAULT '{}'::"jsonb"
);


ALTER TABLE "public"."restaurant_tables" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."samgyup_clock_events" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "session_id" "uuid" NOT NULL,
    "event_type" "text" NOT NULL,
    "minutes" integer,
    "occurred_at" timestamp with time zone NOT NULL,
    "recorded_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "staff_id" "uuid",
    "note" "text",
    CONSTRAINT "samgyup_clock_events_check" CHECK ((("event_type" = 'extend'::"text") = ("minutes" IS NOT NULL))),
    CONSTRAINT "samgyup_clock_events_event_type_check" CHECK (("event_type" = ANY (ARRAY['start'::"text", 'pause'::"text", 'resume'::"text", 'extend'::"text", 'stop'::"text"]))),
    CONSTRAINT "samgyup_clock_events_minutes_check" CHECK ((("minutes" IS NULL) OR ("minutes" > 0))),
    CONSTRAINT "samgyup_clock_extend_minutes_chk" CHECK ((("event_type" = 'extend'::"text") = ("minutes" IS NOT NULL)))
);


ALTER TABLE "public"."samgyup_clock_events" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."samgyup_guest_packages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "session_id" "uuid" NOT NULL,
    "package_id" "uuid" NOT NULL,
    "package_name" "text" NOT NULL,
    "guest_type" "text" DEFAULT 'adult'::"text" NOT NULL,
    "head_count" integer NOT NULL,
    "unit_price_cents" bigint NOT NULL,
    "time_limit_minutes" integer NOT NULL,
    "grace_minutes" integer DEFAULT 0 NOT NULL,
    "overtime_fee_cents" bigint DEFAULT 0 NOT NULL,
    "overtime_block_minutes" integer DEFAULT 30 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "version" bigint DEFAULT 1 NOT NULL,
    CONSTRAINT "samgyup_guest_packages_grace_minutes_check" CHECK (("grace_minutes" >= 0)),
    CONSTRAINT "samgyup_guest_packages_guest_type_check" CHECK (("guest_type" = ANY (ARRAY['adult'::"text", 'child'::"text", 'senior'::"text"]))),
    CONSTRAINT "samgyup_guest_packages_head_count_check" CHECK (("head_count" > 0)),
    CONSTRAINT "samgyup_guest_packages_overtime_block_minutes_check" CHECK (("overtime_block_minutes" > 0)),
    CONSTRAINT "samgyup_guest_packages_overtime_fee_cents_check" CHECK (("overtime_fee_cents" >= 0)),
    CONSTRAINT "samgyup_guest_packages_time_limit_minutes_check" CHECK (("time_limit_minutes" > 0)),
    CONSTRAINT "samgyup_guest_packages_unit_price_cents_check" CHECK (("unit_price_cents" >= 0))
);


ALTER TABLE "public"."samgyup_guest_packages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."samgyup_package_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "package_id" "uuid" NOT NULL,
    "product_id" "uuid" NOT NULL,
    "product_name" "text" NOT NULL,
    "max_per_head" integer,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "version" bigint DEFAULT 1 NOT NULL,
    CONSTRAINT "samgyup_package_items_max_per_head_check" CHECK ((("max_per_head" IS NULL) OR ("max_per_head" > 0)))
);


ALTER TABLE "public"."samgyup_package_items" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."samgyup_packages" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "description" "text",
    "price_adult_cents" bigint NOT NULL,
    "price_child_cents" bigint,
    "price_senior_cents" bigint,
    "time_limit_minutes" integer DEFAULT 90 NOT NULL,
    "grace_minutes" integer DEFAULT 0 NOT NULL,
    "overtime_fee_cents" bigint DEFAULT 0 NOT NULL,
    "overtime_block_minutes" integer DEFAULT 30 NOT NULL,
    "sort_order" integer DEFAULT 0 NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "version" bigint DEFAULT 1 NOT NULL,
    CONSTRAINT "samgyup_packages_grace_minutes_check" CHECK (("grace_minutes" >= 0)),
    CONSTRAINT "samgyup_packages_name_check" CHECK (("length"("btrim"("name")) > 0)),
    CONSTRAINT "samgyup_packages_overtime_block_minutes_check" CHECK (("overtime_block_minutes" > 0)),
    CONSTRAINT "samgyup_packages_overtime_fee_cents_check" CHECK (("overtime_fee_cents" >= 0)),
    CONSTRAINT "samgyup_packages_price_adult_cents_check" CHECK (("price_adult_cents" >= 0)),
    CONSTRAINT "samgyup_packages_price_child_cents_check" CHECK (("price_child_cents" >= 0)),
    CONSTRAINT "samgyup_packages_price_senior_cents_check" CHECK (("price_senior_cents" >= 0)),
    CONSTRAINT "samgyup_packages_time_limit_minutes_check" CHECK (("time_limit_minutes" > 0))
);


ALTER TABLE "public"."samgyup_packages" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."samgyup_refills" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "session_id" "uuid" NOT NULL,
    "order_id" "uuid",
    "order_item_id" "uuid",
    "product_id" "uuid" NOT NULL,
    "variant_id" "uuid",
    "product_name" "text" NOT NULL,
    "quantity" integer NOT NULL,
    "staff_id" "uuid",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "samgyup_refills_quantity_check" CHECK (("quantity" > 0))
);


ALTER TABLE "public"."samgyup_refills" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."samgyup_sessions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "table_id" "uuid",
    "order_id" "uuid",
    "staff_id" "uuid",
    "staff_name" "text",
    "shift_id" "uuid",
    "status" "text" DEFAULT 'open'::"text" NOT NULL,
    "started_at" timestamp with time zone NOT NULL,
    "ended_at" timestamp with time zone,
    "notes" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "version" bigint DEFAULT 1 NOT NULL,
    CONSTRAINT "samgyup_sessions_check" CHECK ((("status" = 'open'::"text") = ("ended_at" IS NULL))),
    CONSTRAINT "samgyup_sessions_status_check" CHECK (("status" = ANY (ARRAY['open'::"text", 'closed'::"text", 'cancelled'::"text"]))),
    CONSTRAINT "samgyup_sessions_status_ended_chk" CHECK ((("status" = 'open'::"text") = ("ended_at" IS NULL)))
);


ALTER TABLE "public"."samgyup_sessions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."staff_members" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "name" "text" NOT NULL,
    "role" "text" DEFAULT 'cashier'::"text" NOT NULL,
    "pin_hash" "text" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "profile_id" "uuid",
    "pin_salt" "text",
    "auto_lock" boolean DEFAULT true NOT NULL
);


ALTER TABLE "public"."staff_members" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."staff_sessions" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "business_id" "uuid" NOT NULL,
    "staff_id" "uuid" NOT NULL,
    "device_id" "text" NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."staff_sessions" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."subscription_plans" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "name" "text" NOT NULL,
    "price" numeric DEFAULT 0 NOT NULL,
    "billing_interval" "text" DEFAULT 'monthly'::"text" NOT NULL,
    "features" "jsonb" DEFAULT '{}'::"jsonb" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "updated_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "subscription_plans_billing_interval_check" CHECK (("billing_interval" = ANY (ARRAY['monthly'::"text", 'yearly'::"text"])))
);


ALTER TABLE "public"."subscription_plans" OWNER TO "postgres";


COMMENT ON TABLE "public"."subscription_plans" IS 'Display/pricing config for plans, admin-editable. NOT enforced — businesses.subscription_plan is still the source of truth (see Phase 13).';



CREATE TABLE IF NOT EXISTS "public"."table_qr_tokens" (
    "token" "text" DEFAULT ("replace"(("gen_random_uuid"())::"text", '-'::"text", ''::"text") || "replace"(("gen_random_uuid"())::"text", '-'::"text", ''::"text")) NOT NULL,
    "business_id" "uuid" NOT NULL,
    "table_id" "uuid" NOT NULL,
    "is_active" boolean DEFAULT true NOT NULL,
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL
);


ALTER TABLE "public"."table_qr_tokens" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."void_order_items" (
    "id" "uuid" DEFAULT "gen_random_uuid"() NOT NULL,
    "order_id" "uuid" NOT NULL,
    "product_id" "uuid",
    "product_name" "text" NOT NULL,
    "unit_price" numeric(12,2) NOT NULL,
    "quantity" integer NOT NULL,
    "subtotal" numeric(12,2) NOT NULL,
    "reason" "text" NOT NULL,
    "voided_by_staff_id" "uuid" NOT NULL,
    "voided_by_staff_name" "text" NOT NULL,
    "voided_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    "promo_id" "uuid",
    "promo_group_id" "uuid",
    "variant_id" "uuid",
    CONSTRAINT "void_order_items_quantity_check" CHECK (("quantity" > 0))
);


ALTER TABLE "public"."void_order_items" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."web_categories" AS
 SELECT "c"."id",
    "c"."business_id",
    "c"."name",
    "c"."sort_order"
   FROM ("public"."categories" "c"
     JOIN "public"."public_sites" "s" ON (("s"."business_id" = "c"."business_id")))
  WHERE "c"."is_active";


ALTER VIEW "public"."web_categories" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."web_product_flags" (
    "product_id" "uuid" NOT NULL,
    "business_id" "uuid" NOT NULL,
    "available_online" boolean DEFAULT false NOT NULL
);


ALTER TABLE "public"."web_product_flags" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."web_menu_items" AS
 SELECT "p"."id",
    "p"."business_id",
    "p"."category_id",
    "p"."name",
    "p"."description",
    "p"."price",
    "p"."image_url"
   FROM (("public"."products" "p"
     JOIN "public"."public_sites" "s" ON (("s"."business_id" = "p"."business_id")))
     JOIN "public"."web_product_flags" "f" ON ((("f"."product_id" = "p"."id") AND "f"."available_online")))
  WHERE ("p"."is_active" AND "p"."is_available");


ALTER VIEW "public"."web_menu_items" OWNER TO "postgres";


CREATE TABLE IF NOT EXISTS "public"."web_orders" (
    "order_id" "uuid" NOT NULL,
    "business_id" "uuid" NOT NULL,
    "customer_name" "text" NOT NULL,
    "customer_phone" "text" NOT NULL,
    "pickup_at" timestamp with time zone NOT NULL,
    "payment_status" "text" DEFAULT 'awaiting'::"text" NOT NULL,
    "paymongo_checkout_id" "text",
    "created_at" timestamp with time zone DEFAULT "now"() NOT NULL,
    CONSTRAINT "web_orders_payment_status_check" CHECK (("payment_status" = ANY (ARRAY['awaiting'::"text", 'paid'::"text", 'failed'::"text", 'expired'::"text"])))
);


ALTER TABLE "public"."web_orders" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."web_package_items" AS
 SELECT "i"."package_id",
    "i"."business_id",
    "i"."product_name"
   FROM ("public"."samgyup_package_items" "i"
     JOIN "public"."public_sites" "s" ON (("s"."business_id" = "i"."business_id")))
  WHERE "i"."is_active";


ALTER VIEW "public"."web_package_items" OWNER TO "postgres";


CREATE OR REPLACE VIEW "public"."web_packages" AS
 SELECT "k"."id",
    "k"."business_id",
    "k"."name",
    "k"."description",
    "k"."price_adult_cents",
    "k"."price_child_cents",
    "k"."price_senior_cents",
    "k"."time_limit_minutes",
    "k"."sort_order"
   FROM ("public"."samgyup_packages" "k"
     JOIN "public"."public_sites" "s" ON (("s"."business_id" = "k"."business_id")))
  WHERE "k"."is_active";


ALTER VIEW "public"."web_packages" OWNER TO "postgres";


ALTER TABLE ONLY "public"."admin_activity_logs"
    ADD CONSTRAINT "admin_activity_logs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."admin_users"
    ADD CONSTRAINT "admin_users_auth_user_id_key" UNIQUE ("auth_user_id");



ALTER TABLE ONLY "public"."admin_users"
    ADD CONSTRAINT "admin_users_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."audit_logs"
    ADD CONSTRAINT "audit_logs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."business_configs"
    ADD CONSTRAINT "business_configs_business_id_key" UNIQUE ("business_id");



ALTER TABLE ONLY "public"."business_configs"
    ADD CONSTRAINT "business_configs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."business_order_counters"
    ADD CONSTRAINT "business_order_counters_pkey" PRIMARY KEY ("business_id", "counter_date");



ALTER TABLE ONLY "public"."businesses"
    ADD CONSTRAINT "businesses_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."cashier_shifts"
    ADD CONSTRAINT "cashier_shifts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."categories"
    ADD CONSTRAINT "categories_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."credit_customers"
    ADD CONSTRAINT "credit_customers_business_phone_unique" UNIQUE ("business_id", "phone");



ALTER TABLE ONLY "public"."credit_customers"
    ADD CONSTRAINT "credit_customers_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."credit_settlements"
    ADD CONSTRAINT "credit_settlements_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."credit_transactions"
    ADD CONSTRAINT "credit_transactions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."daily_business_stats"
    ADD CONSTRAINT "daily_business_stats_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."daily_business_stats"
    ADD CONSTRAINT "daily_business_stats_unique" UNIQUE ("business_id", "stat_date");



ALTER TABLE ONLY "public"."daily_product_stats"
    ADD CONSTRAINT "daily_product_stats_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."daily_product_stats"
    ADD CONSTRAINT "daily_product_stats_unique" UNIQUE ("business_id", "product_id", "stat_date");



ALTER TABLE ONLY "public"."inventory_logs"
    ADD CONSTRAINT "inventory_logs_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."kitchen_tickets"
    ADD CONSTRAINT "kitchen_tickets_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."order_payments"
    ADD CONSTRAINT "order_payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."orders"
    ADD CONSTRAINT "orders_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."product_components"
    ADD CONSTRAINT "product_components_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."product_variants"
    ADD CONSTRAINT "product_variants_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."promo_items"
    ADD CONSTRAINT "promo_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."promos"
    ADD CONSTRAINT "promos_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."public_sites"
    ADD CONSTRAINT "public_sites_pkey" PRIMARY KEY ("business_id");



ALTER TABLE ONLY "public"."public_sites"
    ADD CONSTRAINT "public_sites_slug_key" UNIQUE ("slug");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_receipt_number_unique" UNIQUE ("business_id", "receipt_number");



ALTER TABLE ONLY "public"."refill_requests"
    ADD CONSTRAINT "refill_requests_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."refill_requests"
    ADD CONSTRAINT "refill_requests_session_id_client_request_id_key" UNIQUE ("session_id", "client_request_id");



ALTER TABLE ONLY "public"."reservations"
    ADD CONSTRAINT "reservations_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."restaurant_rooms"
    ADD CONSTRAINT "restaurant_rooms_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."restaurant_tables"
    ADD CONSTRAINT "restaurant_tables_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."samgyup_clock_events"
    ADD CONSTRAINT "samgyup_clock_events_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."samgyup_guest_packages"
    ADD CONSTRAINT "samgyup_guest_packages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."samgyup_package_items"
    ADD CONSTRAINT "samgyup_package_items_package_id_product_id_key" UNIQUE ("package_id", "product_id");



ALTER TABLE ONLY "public"."samgyup_package_items"
    ADD CONSTRAINT "samgyup_package_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."samgyup_packages"
    ADD CONSTRAINT "samgyup_packages_id_business_id_key" UNIQUE ("id", "business_id");



ALTER TABLE ONLY "public"."samgyup_packages"
    ADD CONSTRAINT "samgyup_packages_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."samgyup_refills"
    ADD CONSTRAINT "samgyup_refills_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."samgyup_sessions"
    ADD CONSTRAINT "samgyup_sessions_id_business_id_key" UNIQUE ("id", "business_id");



ALTER TABLE ONLY "public"."samgyup_sessions"
    ADD CONSTRAINT "samgyup_sessions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."staff_members"
    ADD CONSTRAINT "staff_members_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."staff_sessions"
    ADD CONSTRAINT "staff_sessions_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."staff_sessions"
    ADD CONSTRAINT "staff_sessions_staff_id_key" UNIQUE ("staff_id");



ALTER TABLE ONLY "public"."subscription_plans"
    ADD CONSTRAINT "subscription_plans_name_key" UNIQUE ("name");



ALTER TABLE ONLY "public"."subscription_plans"
    ADD CONSTRAINT "subscription_plans_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."table_qr_tokens"
    ADD CONSTRAINT "table_qr_tokens_pkey" PRIMARY KEY ("token");



ALTER TABLE ONLY "public"."void_order_items"
    ADD CONSTRAINT "void_order_items_pkey" PRIMARY KEY ("id");



ALTER TABLE ONLY "public"."web_orders"
    ADD CONSTRAINT "web_orders_paymongo_checkout_id_key" UNIQUE ("paymongo_checkout_id");



ALTER TABLE ONLY "public"."web_orders"
    ADD CONSTRAINT "web_orders_pkey" PRIMARY KEY ("order_id");



ALTER TABLE ONLY "public"."web_product_flags"
    ADD CONSTRAINT "web_product_flags_pkey" PRIMARY KEY ("product_id");



CREATE INDEX "audit_logs_action_idx" ON "public"."audit_logs" USING "btree" ("business_id", "action_type");



CREATE INDEX "audit_logs_business_date_idx" ON "public"."audit_logs" USING "btree" ("business_id", "created_at" DESC);



CREATE INDEX "audit_logs_staff_idx" ON "public"."audit_logs" USING "btree" ("performed_by_staff_id");



CREATE INDEX "idx_admin_activity_logs_admin_user_id" ON "public"."admin_activity_logs" USING "btree" ("admin_user_id");



CREATE INDEX "idx_admin_activity_logs_created_at" ON "public"."admin_activity_logs" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_admin_activity_logs_target" ON "public"."admin_activity_logs" USING "btree" ("target_type", "target_id");



CREATE INDEX "idx_cashier_shifts_staff_status" ON "public"."cashier_shifts" USING "btree" ("business_id", "staff_id", "status");



CREATE INDEX "idx_categories_business" ON "public"."categories" USING "btree" ("business_id");



CREATE INDEX "idx_credit_customers_business_id" ON "public"."credit_customers" USING "btree" ("business_id");



CREATE INDEX "idx_credit_customers_phone" ON "public"."credit_customers" USING "btree" ("business_id", "phone");



CREATE INDEX "idx_credit_settle_credit" ON "public"."credit_settlements" USING "btree" ("credit_tx_id");



CREATE INDEX "idx_credit_settle_payment" ON "public"."credit_settlements" USING "btree" ("payment_tx_id");



CREATE INDEX "idx_credit_transactions_business_id" ON "public"."credit_transactions" USING "btree" ("business_id");



CREATE INDEX "idx_credit_transactions_customer_id" ON "public"."credit_transactions" USING "btree" ("customer_id");



CREATE INDEX "idx_credit_tx_unsettled" ON "public"."credit_transactions" USING "btree" ("customer_id") WHERE (NOT "is_settled");



CREATE INDEX "idx_daily_business_stats" ON "public"."daily_business_stats" USING "btree" ("business_id", "stat_date" DESC);



CREATE INDEX "idx_daily_product_stats" ON "public"."daily_product_stats" USING "btree" ("business_id", "stat_date" DESC);



CREATE INDEX "idx_inventory_logs_product" ON "public"."inventory_logs" USING "btree" ("product_id");



CREATE INDEX "idx_kitchen_tickets_business" ON "public"."kitchen_tickets" USING "btree" ("business_id");



CREATE INDEX "idx_kitchen_tickets_order" ON "public"."kitchen_tickets" USING "btree" ("order_id");



CREATE UNIQUE INDEX "idx_one_open_shift_per_staff" ON "public"."cashier_shifts" USING "btree" ("staff_id") WHERE ("status" = 'open'::"text");



CREATE INDEX "idx_order_items_order" ON "public"."order_items" USING "btree" ("order_id");



CREATE INDEX "idx_order_items_order_round" ON "public"."order_items" USING "btree" ("order_id", "round");



CREATE INDEX "idx_order_items_product" ON "public"."order_items" USING "btree" ("product_id");



CREATE INDEX "idx_order_items_promo_group" ON "public"."order_items" USING "btree" ("promo_group_id") WHERE ("promo_group_id" IS NOT NULL);



CREATE INDEX "idx_order_payments_business" ON "public"."order_payments" USING "btree" ("business_id");



CREATE INDEX "idx_order_payments_order" ON "public"."order_payments" USING "btree" ("order_id");



CREATE INDEX "idx_orders_business" ON "public"."orders" USING "btree" ("business_id");



CREATE INDEX "idx_orders_business_created" ON "public"."orders" USING "btree" ("business_id", "created_at" DESC);



CREATE INDEX "idx_orders_cashier_created" ON "public"."orders" USING "btree" ("business_id", "cashier_id", "created_at");



CREATE INDEX "idx_orders_open_tickets" ON "public"."orders" USING "btree" ("business_id", "created_at" DESC) WHERE (("paid_at" IS NULL) AND ("status" <> 'cancelled'::"public"."order_status"));



CREATE INDEX "idx_orders_shift" ON "public"."orders" USING "btree" ("shift_id") WHERE ("shift_id" IS NOT NULL);



CREATE INDEX "idx_orders_shift_id" ON "public"."orders" USING "btree" ("shift_id") WHERE ("shift_id" IS NOT NULL);



CREATE INDEX "idx_orders_status" ON "public"."orders" USING "btree" ("status");



CREATE INDEX "idx_payments_business_id" ON "public"."payments" USING "btree" ("business_id");



CREATE INDEX "idx_payments_created_at" ON "public"."payments" USING "btree" ("created_at" DESC);



CREATE INDEX "idx_payments_status" ON "public"."payments" USING "btree" ("status");



CREATE INDEX "idx_product_components_parent" ON "public"."product_components" USING "btree" ("parent_product_id");



CREATE INDEX "idx_product_variants_barcode" ON "public"."product_variants" USING "btree" ("barcode") WHERE ("barcode" IS NOT NULL);



CREATE INDEX "idx_product_variants_product_id" ON "public"."product_variants" USING "btree" ("product_id");



CREATE INDEX "idx_products_business" ON "public"."products" USING "btree" ("business_id");



CREATE INDEX "idx_products_category" ON "public"."products" USING "btree" ("category_id");



CREATE INDEX "idx_profiles_business" ON "public"."profiles" USING "btree" ("business_id");



CREATE INDEX "idx_promo_items_promo" ON "public"."promo_items" USING "btree" ("promo_id");



CREATE INDEX "idx_promos_business" ON "public"."promos" USING "btree" ("business_id");



CREATE INDEX "idx_receipts_issued_at" ON "public"."receipts" USING "btree" ("issued_at");



CREATE INDEX "idx_receipts_order_id" ON "public"."receipts" USING "btree" ("order_id");



CREATE INDEX "idx_receipts_receipt_number" ON "public"."receipts" USING "btree" ("receipt_number");



CREATE INDEX "idx_receipts_voided" ON "public"."receipts" USING "btree" ("is_voided") WHERE ("is_voided" = true);



CREATE INDEX "idx_rrooms_business" ON "public"."restaurant_rooms" USING "btree" ("business_id");



CREATE INDEX "idx_rtables_business" ON "public"."restaurant_tables" USING "btree" ("business_id");



CREATE INDEX "idx_void_order_items_order_id" ON "public"."void_order_items" USING "btree" ("order_id");



CREATE UNIQUE INDEX "inventory_logs_idem_key" ON "public"."inventory_logs" USING "btree" ("idempotency_key") WHERE ("idempotency_key" IS NOT NULL);



CREATE UNIQUE INDEX "kitchen_tickets_order_round_uidx" ON "public"."kitchen_tickets" USING "btree" ("order_id", "round");



CREATE INDEX "order_items_guest_package_idx" ON "public"."order_items" USING "btree" ("guest_package_id") WHERE ("guest_package_id" IS NOT NULL);



CREATE UNIQUE INDEX "orders_business_date_number_uq" ON "public"."orders" USING "btree" ("business_id", "order_date", "order_number");



CREATE UNIQUE INDEX "orders_idempotency_key_uidx" ON "public"."orders" USING "btree" ("idempotency_key") WHERE ("idempotency_key" IS NOT NULL);



CREATE UNIQUE INDEX "orders_one_open_per_table_uidx" ON "public"."orders" USING "btree" ("table_id") WHERE (("table_id" IS NOT NULL) AND ("paid_at" IS NULL) AND ("status" <> 'cancelled'::"public"."order_status"));



CREATE UNIQUE INDEX "payments_provider_reference_uq" ON "public"."payments" USING "btree" ("provider", "reference") WHERE ("reference" IS NOT NULL);



CREATE INDEX "refill_requests_session_idx" ON "public"."refill_requests" USING "btree" ("session_id", "created_at");



CREATE INDEX "refill_requests_status_idx" ON "public"."refill_requests" USING "btree" ("business_id", "status", "created_at");



CREATE INDEX "reservations_business_time_idx" ON "public"."reservations" USING "btree" ("business_id", "reserved_for");



CREATE UNIQUE INDEX "restaurant_tables_business_name_uidx" ON "public"."restaurant_tables" USING "btree" ("business_id", "table_number") WHERE "is_active";



CREATE INDEX "samgyup_clock_events_session_idx" ON "public"."samgyup_clock_events" USING "btree" ("session_id", "occurred_at", "id");



CREATE UNIQUE INDEX "samgyup_clock_one_start_per_session" ON "public"."samgyup_clock_events" USING "btree" ("session_id") WHERE ("event_type" = 'start'::"text");



CREATE INDEX "samgyup_guest_packages_session_idx" ON "public"."samgyup_guest_packages" USING "btree" ("session_id");



CREATE INDEX "samgyup_packages_business_idx" ON "public"."samgyup_packages" USING "btree" ("business_id", "sort_order");



CREATE INDEX "samgyup_refills_order_idx" ON "public"."samgyup_refills" USING "btree" ("order_id");



CREATE INDEX "samgyup_refills_session_product_idx" ON "public"."samgyup_refills" USING "btree" ("session_id", "product_id");



CREATE INDEX "samgyup_sessions_business_started_idx" ON "public"."samgyup_sessions" USING "btree" ("business_id", "started_at");



CREATE UNIQUE INDEX "samgyup_sessions_one_open_per_table" ON "public"."samgyup_sessions" USING "btree" ("table_id") WHERE (("status" = 'open'::"text") AND ("table_id" IS NOT NULL));



CREATE UNIQUE INDEX "samgyup_sessions_one_per_order" ON "public"."samgyup_sessions" USING "btree" ("order_id") WHERE ("order_id" IS NOT NULL);



CREATE INDEX "staff_members_business_id_idx" ON "public"."staff_members" USING "btree" ("business_id");



CREATE UNIQUE INDEX "table_qr_tokens_one_active_idx" ON "public"."table_qr_tokens" USING "btree" ("table_id") WHERE "is_active";



CREATE OR REPLACE TRIGGER "a_orders_set_order_date" BEFORE INSERT ON "public"."orders" FOR EACH ROW EXECUTE FUNCTION "public"."orders_set_order_date"();



CREATE OR REPLACE TRIGGER "lock_dining_mode" BEFORE UPDATE ON "public"."business_configs" FOR EACH ROW EXECUTE FUNCTION "public"."lock_dining_mode"();



CREATE OR REPLACE TRIGGER "samgyup_clock_events_refs" BEFORE INSERT ON "public"."samgyup_clock_events" FOR EACH ROW EXECUTE FUNCTION "public"."samgyup_clock_events_check_refs"();



CREATE OR REPLACE TRIGGER "samgyup_guest_packages_touch" BEFORE UPDATE ON "public"."samgyup_guest_packages" FOR EACH ROW EXECUTE FUNCTION "public"."samgyup_touch_row"();



CREATE OR REPLACE TRIGGER "samgyup_package_items_refs" BEFORE INSERT OR UPDATE OF "product_id" ON "public"."samgyup_package_items" FOR EACH ROW EXECUTE FUNCTION "public"."samgyup_package_items_check_refs"();



CREATE OR REPLACE TRIGGER "samgyup_package_items_touch" BEFORE UPDATE ON "public"."samgyup_package_items" FOR EACH ROW EXECUTE FUNCTION "public"."samgyup_touch_row"();



CREATE OR REPLACE TRIGGER "samgyup_packages_touch" BEFORE UPDATE ON "public"."samgyup_packages" FOR EACH ROW EXECUTE FUNCTION "public"."samgyup_touch_row"();



CREATE OR REPLACE TRIGGER "samgyup_refills_refs" BEFORE INSERT ON "public"."samgyup_refills" FOR EACH ROW EXECUTE FUNCTION "public"."samgyup_refills_check_refs"();



CREATE OR REPLACE TRIGGER "samgyup_sessions_refs" BEFORE INSERT OR UPDATE OF "table_id", "order_id", "staff_id" ON "public"."samgyup_sessions" FOR EACH ROW EXECUTE FUNCTION "public"."samgyup_sessions_check_refs"();



CREATE OR REPLACE TRIGGER "samgyup_sessions_touch" BEFORE UPDATE ON "public"."samgyup_sessions" FOR EACH ROW EXECUTE FUNCTION "public"."samgyup_touch_row"();



CREATE OR REPLACE TRIGGER "set_product_variants_updated_at" BEFORE UPDATE ON "public"."product_variants" FOR EACH ROW EXECUTE FUNCTION "public"."set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."admin_users" FOR EACH ROW EXECUTE FUNCTION "public"."admin_schema_set_updated_at"();



CREATE OR REPLACE TRIGGER "set_updated_at" BEFORE UPDATE ON "public"."subscription_plans" FOR EACH ROW EXECUTE FUNCTION "public"."admin_schema_set_updated_at"();



CREATE OR REPLACE TRIGGER "trg_assign_order_number" BEFORE INSERT ON "public"."orders" FOR EACH ROW EXECUTE FUNCTION "public"."assign_order_number"();



CREATE OR REPLACE TRIGGER "trg_business_configs" BEFORE UPDATE ON "public"."business_configs" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at"();



CREATE OR REPLACE TRIGGER "trg_businesses" BEFORE UPDATE ON "public"."businesses" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at"();



CREATE OR REPLACE TRIGGER "trg_kitchen_tickets" BEFORE UPDATE ON "public"."kitchen_tickets" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at"();



CREATE OR REPLACE TRIGGER "trg_orders" BEFORE UPDATE ON "public"."orders" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at"();



CREATE OR REPLACE TRIGGER "trg_products" BEFORE UPDATE ON "public"."products" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at"();



CREATE OR REPLACE TRIGGER "trg_profiles" BEFORE UPDATE ON "public"."profiles" FOR EACH ROW EXECUTE FUNCTION "public"."update_updated_at"();



CREATE OR REPLACE TRIGGER "trg_promo_limit" BEFORE INSERT OR UPDATE OF "is_active" ON "public"."promos" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_promo_limit"();



CREATE OR REPLACE TRIGGER "trg_room_limit" BEFORE INSERT ON "public"."restaurant_rooms" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_room_limit"();



CREATE OR REPLACE TRIGGER "trg_set_business_trial_defaults" BEFORE INSERT ON "public"."businesses" FOR EACH ROW EXECUTE FUNCTION "public"."set_business_trial_defaults"();



CREATE OR REPLACE TRIGGER "trg_staff_limit" BEFORE INSERT OR UPDATE OF "is_active", "role" ON "public"."staff_members" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_staff_limit"();



CREATE OR REPLACE TRIGGER "trg_sync_product_availability" BEFORE UPDATE ON "public"."products" FOR EACH ROW WHEN (("old"."stock_quantity" IS DISTINCT FROM "new"."stock_quantity")) EXECUTE FUNCTION "public"."sync_product_availability"();



CREATE OR REPLACE TRIGGER "trg_table_limit" BEFORE INSERT OR UPDATE OF "is_active" ON "public"."restaurant_tables" FOR EACH ROW EXECUTE FUNCTION "public"."enforce_table_limit"();



CREATE OR REPLACE TRIGGER "trg_variants_touch_parent" AFTER INSERT OR DELETE OR UPDATE OF "is_active" ON "public"."product_variants" FOR EACH ROW EXECUTE FUNCTION "public"."touch_parent_product"();



ALTER TABLE ONLY "public"."admin_activity_logs"
    ADD CONSTRAINT "admin_activity_logs_admin_user_id_fkey" FOREIGN KEY ("admin_user_id") REFERENCES "public"."admin_users"("id");



ALTER TABLE ONLY "public"."admin_users"
    ADD CONSTRAINT "admin_users_auth_user_id_fkey" FOREIGN KEY ("auth_user_id") REFERENCES "auth"."users"("id");



ALTER TABLE ONLY "public"."audit_logs"
    ADD CONSTRAINT "audit_logs_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."business_configs"
    ADD CONSTRAINT "business_configs_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."business_order_counters"
    ADD CONSTRAINT "business_order_counters_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."cashier_shifts"
    ADD CONSTRAINT "cashier_shifts_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."categories"
    ADD CONSTRAINT "categories_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."credit_customers"
    ADD CONSTRAINT "credit_customers_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."credit_settlements"
    ADD CONSTRAINT "credit_settlements_credit_tx_id_fkey" FOREIGN KEY ("credit_tx_id") REFERENCES "public"."credit_transactions"("id");



ALTER TABLE ONLY "public"."credit_settlements"
    ADD CONSTRAINT "credit_settlements_payment_tx_id_fkey" FOREIGN KEY ("payment_tx_id") REFERENCES "public"."credit_transactions"("id");



ALTER TABLE ONLY "public"."credit_transactions"
    ADD CONSTRAINT "credit_transactions_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."credit_transactions"
    ADD CONSTRAINT "credit_transactions_customer_id_fkey" FOREIGN KEY ("customer_id") REFERENCES "public"."credit_customers"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."credit_transactions"
    ADD CONSTRAINT "credit_transactions_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."daily_business_stats"
    ADD CONSTRAINT "daily_business_stats_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."daily_product_stats"
    ADD CONSTRAINT "daily_product_stats_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."inventory_logs"
    ADD CONSTRAINT "inventory_logs_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."inventory_logs"
    ADD CONSTRAINT "inventory_logs_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."inventory_logs"
    ADD CONSTRAINT "inventory_logs_variant_id_fkey" FOREIGN KEY ("variant_id") REFERENCES "public"."product_variants"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."kitchen_tickets"
    ADD CONSTRAINT "kitchen_tickets_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."kitchen_tickets"
    ADD CONSTRAINT "kitchen_tickets_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_promo_id_fkey" FOREIGN KEY ("promo_id") REFERENCES "public"."promos"("id");



ALTER TABLE ONLY "public"."order_items"
    ADD CONSTRAINT "order_items_variant_id_fkey" FOREIGN KEY ("variant_id") REFERENCES "public"."product_variants"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."order_payments"
    ADD CONSTRAINT "order_payments_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."order_payments"
    ADD CONSTRAINT "order_payments_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id");



ALTER TABLE ONLY "public"."orders"
    ADD CONSTRAINT "orders_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."orders"
    ADD CONSTRAINT "orders_cashier_id_fkey" FOREIGN KEY ("cashier_id") REFERENCES "public"."staff_members"("id");



ALTER TABLE ONLY "public"."orders"
    ADD CONSTRAINT "orders_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."payments"
    ADD CONSTRAINT "payments_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."product_components"
    ADD CONSTRAINT "product_components_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."product_components"
    ADD CONSTRAINT "product_components_component_product_id_fkey" FOREIGN KEY ("component_product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."product_components"
    ADD CONSTRAINT "product_components_component_variant_id_fkey" FOREIGN KEY ("component_variant_id") REFERENCES "public"."product_variants"("id");



ALTER TABLE ONLY "public"."product_components"
    ADD CONSTRAINT "product_components_parent_product_id_fkey" FOREIGN KEY ("parent_product_id") REFERENCES "public"."products"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."product_variants"
    ADD CONSTRAINT "product_variants_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."products"
    ADD CONSTRAINT "products_category_id_fkey" FOREIGN KEY ("category_id") REFERENCES "public"."categories"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."profiles"
    ADD CONSTRAINT "profiles_id_fkey" FOREIGN KEY ("id") REFERENCES "auth"."users"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."promo_items"
    ADD CONSTRAINT "promo_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."promo_items"
    ADD CONSTRAINT "promo_items_promo_id_fkey" FOREIGN KEY ("promo_id") REFERENCES "public"."promos"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."promo_items"
    ADD CONSTRAINT "promo_items_variant_id_fkey" FOREIGN KEY ("variant_id") REFERENCES "public"."product_variants"("id");



ALTER TABLE ONLY "public"."promos"
    ADD CONSTRAINT "promos_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."public_sites"
    ADD CONSTRAINT "public_sites_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_issued_by_fkey" FOREIGN KEY ("issued_by") REFERENCES "public"."profiles"("id");



ALTER TABLE ONLY "public"."receipts"
    ADD CONSTRAINT "receipts_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id");



ALTER TABLE ONLY "public"."refill_requests"
    ADD CONSTRAINT "refill_requests_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."refill_requests"
    ADD CONSTRAINT "refill_requests_session_id_fkey" FOREIGN KEY ("session_id") REFERENCES "public"."samgyup_sessions"("id");



ALTER TABLE ONLY "public"."refill_requests"
    ADD CONSTRAINT "refill_requests_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id");



ALTER TABLE ONLY "public"."reservations"
    ADD CONSTRAINT "reservations_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."reservations"
    ADD CONSTRAINT "reservations_package_id_fkey" FOREIGN KEY ("package_id") REFERENCES "public"."samgyup_packages"("id");



ALTER TABLE ONLY "public"."reservations"
    ADD CONSTRAINT "reservations_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id");



ALTER TABLE ONLY "public"."restaurant_rooms"
    ADD CONSTRAINT "restaurant_rooms_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."restaurant_tables"
    ADD CONSTRAINT "restaurant_tables_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."restaurant_tables"
    ADD CONSTRAINT "restaurant_tables_room_id_fkey" FOREIGN KEY ("room_id") REFERENCES "public"."restaurant_rooms"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."samgyup_clock_events"
    ADD CONSTRAINT "samgyup_clock_events_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."samgyup_clock_events"
    ADD CONSTRAINT "samgyup_clock_events_session_id_business_id_fkey" FOREIGN KEY ("session_id", "business_id") REFERENCES "public"."samgyup_sessions"("id", "business_id");



ALTER TABLE ONLY "public"."samgyup_clock_events"
    ADD CONSTRAINT "samgyup_clock_events_staff_id_fkey" FOREIGN KEY ("staff_id") REFERENCES "public"."staff_members"("id");



ALTER TABLE ONLY "public"."samgyup_guest_packages"
    ADD CONSTRAINT "samgyup_guest_packages_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."samgyup_guest_packages"
    ADD CONSTRAINT "samgyup_guest_packages_package_id_business_id_fkey" FOREIGN KEY ("package_id", "business_id") REFERENCES "public"."samgyup_packages"("id", "business_id");



ALTER TABLE ONLY "public"."samgyup_guest_packages"
    ADD CONSTRAINT "samgyup_guest_packages_session_id_business_id_fkey" FOREIGN KEY ("session_id", "business_id") REFERENCES "public"."samgyup_sessions"("id", "business_id");



ALTER TABLE ONLY "public"."samgyup_package_items"
    ADD CONSTRAINT "samgyup_package_items_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."samgyup_package_items"
    ADD CONSTRAINT "samgyup_package_items_package_id_business_id_fkey" FOREIGN KEY ("package_id", "business_id") REFERENCES "public"."samgyup_packages"("id", "business_id");



ALTER TABLE ONLY "public"."samgyup_package_items"
    ADD CONSTRAINT "samgyup_package_items_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."samgyup_packages"
    ADD CONSTRAINT "samgyup_packages_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."samgyup_refills"
    ADD CONSTRAINT "samgyup_refills_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."samgyup_refills"
    ADD CONSTRAINT "samgyup_refills_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id");



ALTER TABLE ONLY "public"."samgyup_refills"
    ADD CONSTRAINT "samgyup_refills_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



ALTER TABLE ONLY "public"."samgyup_refills"
    ADD CONSTRAINT "samgyup_refills_session_id_business_id_fkey" FOREIGN KEY ("session_id", "business_id") REFERENCES "public"."samgyup_sessions"("id", "business_id");



ALTER TABLE ONLY "public"."samgyup_refills"
    ADD CONSTRAINT "samgyup_refills_staff_id_fkey" FOREIGN KEY ("staff_id") REFERENCES "public"."staff_members"("id");



ALTER TABLE ONLY "public"."samgyup_refills"
    ADD CONSTRAINT "samgyup_refills_variant_id_fkey" FOREIGN KEY ("variant_id") REFERENCES "public"."product_variants"("id");



ALTER TABLE ONLY "public"."samgyup_sessions"
    ADD CONSTRAINT "samgyup_sessions_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."samgyup_sessions"
    ADD CONSTRAINT "samgyup_sessions_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id");



ALTER TABLE ONLY "public"."samgyup_sessions"
    ADD CONSTRAINT "samgyup_sessions_staff_id_fkey" FOREIGN KEY ("staff_id") REFERENCES "public"."staff_members"("id");



ALTER TABLE ONLY "public"."samgyup_sessions"
    ADD CONSTRAINT "samgyup_sessions_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id");



ALTER TABLE ONLY "public"."staff_members"
    ADD CONSTRAINT "staff_members_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."staff_sessions"
    ADD CONSTRAINT "staff_sessions_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."staff_sessions"
    ADD CONSTRAINT "staff_sessions_staff_id_fkey" FOREIGN KEY ("staff_id") REFERENCES "public"."staff_members"("id");



ALTER TABLE ONLY "public"."table_qr_tokens"
    ADD CONSTRAINT "table_qr_tokens_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."table_qr_tokens"
    ADD CONSTRAINT "table_qr_tokens_table_id_fkey" FOREIGN KEY ("table_id") REFERENCES "public"."restaurant_tables"("id");



ALTER TABLE ONLY "public"."void_order_items"
    ADD CONSTRAINT "void_order_items_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id") ON DELETE CASCADE;



ALTER TABLE ONLY "public"."void_order_items"
    ADD CONSTRAINT "void_order_items_promo_id_fkey" FOREIGN KEY ("promo_id") REFERENCES "public"."promos"("id");



ALTER TABLE ONLY "public"."void_order_items"
    ADD CONSTRAINT "void_order_items_variant_id_fkey" FOREIGN KEY ("variant_id") REFERENCES "public"."product_variants"("id") ON DELETE SET NULL;



ALTER TABLE ONLY "public"."web_orders"
    ADD CONSTRAINT "web_orders_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."web_orders"
    ADD CONSTRAINT "web_orders_order_id_fkey" FOREIGN KEY ("order_id") REFERENCES "public"."orders"("id");



ALTER TABLE ONLY "public"."web_product_flags"
    ADD CONSTRAINT "web_product_flags_business_id_fkey" FOREIGN KEY ("business_id") REFERENCES "public"."businesses"("id");



ALTER TABLE ONLY "public"."web_product_flags"
    ADD CONSTRAINT "web_product_flags_product_id_fkey" FOREIGN KEY ("product_id") REFERENCES "public"."products"("id");



CREATE POLICY "Business can manage own staff" ON "public"."staff_members" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "Business members can insert voids" ON "public"."void_order_items" FOR INSERT WITH CHECK (("order_id" IN ( SELECT "orders"."id"
   FROM "public"."orders"
  WHERE ("orders"."business_id" IN ( SELECT "profiles"."business_id"
           FROM "public"."profiles"
          WHERE ("profiles"."id" = "auth"."uid"()))))));



CREATE POLICY "Business members can manage credit_customers" ON "public"."credit_customers" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "Business members can manage credit_transactions" ON "public"."credit_transactions" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "Business members can view voids" ON "public"."void_order_items" FOR SELECT USING (("order_id" IN ( SELECT "orders"."id"
   FROM "public"."orders"
  WHERE ("orders"."business_id" IN ( SELECT "profiles"."business_id"
           FROM "public"."profiles"
          WHERE ("profiles"."id" = "auth"."uid"()))))));



ALTER TABLE "public"."admin_activity_logs" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "admin_activity_logs_select" ON "public"."admin_activity_logs" FOR SELECT TO "authenticated" USING ("public"."is_platform_admin"());



ALTER TABLE "public"."admin_users" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "admin_users_select_all_for_platform_admin" ON "public"."admin_users" FOR SELECT TO "authenticated" USING ("public"."is_platform_admin"('platform_admin'::"text"));



CREATE POLICY "admin_users_select_self" ON "public"."admin_users" FOR SELECT TO "authenticated" USING (("auth_user_id" = "auth"."uid"()));



ALTER TABLE "public"."audit_logs" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "audit_logs_insert" ON "public"."audit_logs" FOR INSERT TO "authenticated" WITH CHECK (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "audit_logs_select" ON "public"."audit_logs" FOR SELECT TO "authenticated" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "business members can manage rooms" ON "public"."restaurant_rooms" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "business members manage recipes" ON "public"."product_components" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"())))) WITH CHECK (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



ALTER TABLE "public"."business_configs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."business_order_counters" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "business_owns_settlements" ON "public"."credit_settlements" USING (("payment_tx_id" IN ( SELECT "credit_transactions"."id"
   FROM "public"."credit_transactions"
  WHERE ("credit_transactions"."business_id" = ( SELECT "profiles"."business_id"
           FROM "public"."profiles"
          WHERE ("profiles"."id" = "auth"."uid"()))))));



CREATE POLICY "business_owns_shifts" ON "public"."cashier_shifts" USING (("business_id" = ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "business_scoped" ON "public"."categories" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "business_scoped" ON "public"."inventory_logs" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "business_scoped" ON "public"."kitchen_tickets" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "business_scoped" ON "public"."order_items" USING (("order_id" IN ( SELECT "orders"."id"
   FROM "public"."orders"
  WHERE ("orders"."business_id" = "public"."get_my_business_id"()))));



CREATE POLICY "business_scoped" ON "public"."order_payments" USING (("business_id" = "public"."get_my_business_id"())) WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "business_scoped" ON "public"."orders" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "business_scoped" ON "public"."products" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "business_scoped" ON "public"."restaurant_tables" USING (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."businesses" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "businesses_insert" ON "public"."businesses" FOR INSERT TO "authenticated" WITH CHECK (true);



CREATE POLICY "businesses_select" ON "public"."businesses" FOR SELECT TO "authenticated" USING (("id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "businesses_update" ON "public"."businesses" FOR UPDATE TO "authenticated" USING (("id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



ALTER TABLE "public"."cashier_shifts" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."cashier_shifts_backup_20261104" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."categories" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "configs_insert" ON "public"."business_configs" FOR INSERT TO "authenticated" WITH CHECK (true);



CREATE POLICY "configs_select" ON "public"."business_configs" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "configs_update" ON "public"."business_configs" FOR UPDATE TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."credit_customers" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."credit_settlements" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."credit_transactions" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."daily_business_stats" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "daily_business_stats_all" ON "public"."daily_business_stats" TO "authenticated" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"())))) WITH CHECK (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



ALTER TABLE "public"."daily_product_stats" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "daily_product_stats_all" ON "public"."daily_product_stats" TO "authenticated" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"())))) WITH CHECK (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



ALTER TABLE "public"."inventory_logs" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."kitchen_tickets" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."order_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "order_items_require_access" ON "public"."order_items" AS RESTRICTIVE FOR INSERT TO "authenticated" WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."orders" "o"
  WHERE (("o"."id" = "order_items"."order_id") AND "public"."can_create_order"("o"."business_id", "o"."created_at")))));



ALTER TABLE "public"."order_payments" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."orders" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "orders_require_access" ON "public"."orders" AS RESTRICTIVE FOR INSERT TO "authenticated" WITH CHECK ("public"."can_create_order"("business_id", "created_at"));



ALTER TABLE "public"."payments" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "payments_select" ON "public"."payments" FOR SELECT TO "authenticated" USING ("public"."is_platform_admin"());



CREATE POLICY "platform_admins_select_all_businesses" ON "public"."businesses" FOR SELECT USING ("public"."is_platform_admin"(NULL::"text"));



CREATE POLICY "platform_admins_select_all_daily_business_stats" ON "public"."daily_business_stats" FOR SELECT USING ("public"."is_platform_admin"(NULL::"text"));



CREATE POLICY "platform_admins_select_all_daily_product_stats" ON "public"."daily_product_stats" FOR SELECT USING ("public"."is_platform_admin"(NULL::"text"));



CREATE POLICY "platform_admins_select_all_profiles" ON "public"."profiles" FOR SELECT USING ("public"."is_platform_admin"(NULL::"text"));



CREATE POLICY "platform_admins_select_all_staff_members" ON "public"."staff_members" FOR SELECT USING ("public"."is_platform_admin"(NULL::"text"));



ALTER TABLE "public"."product_components" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."product_variants" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."products" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."profiles" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "profiles_insert" ON "public"."profiles" FOR INSERT TO "authenticated" WITH CHECK ((("id" = "auth"."uid"()) AND ("role" = 'owner'::"public"."user_role") AND ("is_active" = true) AND ("business_id" IS NOT NULL) AND "public"."business_is_unclaimed"("business_id")));



CREATE POLICY "profiles_select" ON "public"."profiles" FOR SELECT TO "authenticated" USING (("id" = "auth"."uid"()));



CREATE POLICY "profiles_update" ON "public"."profiles" FOR UPDATE TO "authenticated" USING (("id" = "auth"."uid"()));



ALTER TABLE "public"."promo_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "promo_items_business_isolation" ON "public"."promo_items" USING (("promo_id" IN ( SELECT "promos"."id"
   FROM "public"."promos"
  WHERE ("promos"."business_id" IN ( SELECT "profiles"."business_id"
           FROM "public"."profiles"
          WHERE ("profiles"."id" = "auth"."uid"()))))));



ALTER TABLE "public"."promos" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "promos_business_isolation" ON "public"."promos" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



ALTER TABLE "public"."public_sites" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."receipts" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "receipts_insert" ON "public"."receipts" FOR INSERT WITH CHECK (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "receipts_select" ON "public"."receipts" FOR SELECT TO "authenticated" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "receipts_update" ON "public"."receipts" FOR UPDATE TO "authenticated" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"())))) WITH CHECK (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



ALTER TABLE "public"."refill_requests" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "refill_requests_select" ON "public"."refill_requests" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "refill_requests_update" ON "public"."refill_requests" FOR UPDATE TO "authenticated" USING (("business_id" = "public"."get_my_business_id"())) WITH CHECK (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."reservations" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."restaurant_rooms" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."restaurant_tables" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."samgyup_clock_events" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "samgyup_clock_events_insert" ON "public"."samgyup_clock_events" FOR INSERT TO "authenticated" WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_clock_events_select" ON "public"."samgyup_clock_events" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."samgyup_guest_packages" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "samgyup_guest_packages_insert" ON "public"."samgyup_guest_packages" FOR INSERT TO "authenticated" WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_guest_packages_select" ON "public"."samgyup_guest_packages" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_guest_packages_update" ON "public"."samgyup_guest_packages" FOR UPDATE TO "authenticated" USING (("business_id" = "public"."get_my_business_id"())) WITH CHECK (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."samgyup_package_items" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "samgyup_package_items_insert" ON "public"."samgyup_package_items" FOR INSERT TO "authenticated" WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_package_items_select" ON "public"."samgyup_package_items" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_package_items_update" ON "public"."samgyup_package_items" FOR UPDATE TO "authenticated" USING (("business_id" = "public"."get_my_business_id"())) WITH CHECK (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."samgyup_packages" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "samgyup_packages_insert" ON "public"."samgyup_packages" FOR INSERT TO "authenticated" WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_packages_select" ON "public"."samgyup_packages" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_packages_update" ON "public"."samgyup_packages" FOR UPDATE TO "authenticated" USING (("business_id" = "public"."get_my_business_id"())) WITH CHECK (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."samgyup_refills" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "samgyup_refills_insert" ON "public"."samgyup_refills" FOR INSERT TO "authenticated" WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_refills_select" ON "public"."samgyup_refills" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."samgyup_sessions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "samgyup_sessions_insert" ON "public"."samgyup_sessions" FOR INSERT TO "authenticated" WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_sessions_select" ON "public"."samgyup_sessions" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "samgyup_sessions_update" ON "public"."samgyup_sessions" FOR UPDATE TO "authenticated" USING (("business_id" = "public"."get_my_business_id"())) WITH CHECK (("business_id" = "public"."get_my_business_id"()));



ALTER TABLE "public"."staff_members" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."staff_sessions" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "staff_sessions_delete" ON "public"."staff_sessions" FOR DELETE TO "authenticated" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "staff_sessions_insert" ON "public"."staff_sessions" FOR INSERT TO "authenticated" WITH CHECK (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "staff_sessions_select" ON "public"."staff_sessions" FOR SELECT TO "authenticated" USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



CREATE POLICY "staff_sessions_update" ON "public"."staff_sessions" FOR UPDATE USING (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"())))) WITH CHECK (("business_id" IN ( SELECT "profiles"."business_id"
   FROM "public"."profiles"
  WHERE ("profiles"."id" = "auth"."uid"()))));



ALTER TABLE "public"."subscription_plans" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "subscription_plans_select_admin" ON "public"."subscription_plans" FOR SELECT TO "authenticated" USING ("public"."is_platform_admin"());



ALTER TABLE "public"."table_qr_tokens" ENABLE ROW LEVEL SECURITY;


CREATE POLICY "table_qr_tokens_insert" ON "public"."table_qr_tokens" FOR INSERT TO "authenticated" WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "table_qr_tokens_select" ON "public"."table_qr_tokens" FOR SELECT TO "authenticated" USING (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "table_qr_tokens_update" ON "public"."table_qr_tokens" FOR UPDATE TO "authenticated" USING (("business_id" = "public"."get_my_business_id"())) WITH CHECK (("business_id" = "public"."get_my_business_id"()));



CREATE POLICY "variants_delete" ON "public"."product_variants" FOR DELETE USING ((EXISTS ( SELECT 1
   FROM "public"."products" "p"
  WHERE (("p"."id" = "product_variants"."product_id") AND ("p"."business_id" IN ( SELECT "profiles"."business_id"
           FROM "public"."profiles"
          WHERE ("profiles"."id" = "auth"."uid"())))))));



CREATE POLICY "variants_insert" ON "public"."product_variants" FOR INSERT WITH CHECK ((EXISTS ( SELECT 1
   FROM "public"."products" "p"
  WHERE (("p"."id" = "product_variants"."product_id") AND ("p"."business_id" IN ( SELECT "profiles"."business_id"
           FROM "public"."profiles"
          WHERE ("profiles"."id" = "auth"."uid"())))))));



CREATE POLICY "variants_select" ON "public"."product_variants" FOR SELECT USING ((EXISTS ( SELECT 1
   FROM "public"."products" "p"
  WHERE (("p"."id" = "product_variants"."product_id") AND ("p"."business_id" IN ( SELECT "profiles"."business_id"
           FROM "public"."profiles"
          WHERE ("profiles"."id" = "auth"."uid"())))))));



CREATE POLICY "variants_update" ON "public"."product_variants" FOR UPDATE USING ((EXISTS ( SELECT 1
   FROM "public"."products" "p"
  WHERE (("p"."id" = "product_variants"."product_id") AND ("p"."business_id" IN ( SELECT "profiles"."business_id"
           FROM "public"."profiles"
          WHERE ("profiles"."id" = "auth"."uid"())))))));



ALTER TABLE "public"."void_order_items" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."web_orders" ENABLE ROW LEVEL SECURITY;


ALTER TABLE "public"."web_product_flags" ENABLE ROW LEVEL SECURITY;




ALTER PUBLICATION "supabase_realtime" OWNER TO "postgres";






ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."inventory_logs";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."order_items";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."orders";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."product_variants";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."products";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."promo_items";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."promos";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."refill_requests";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."samgyup_clock_events";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."samgyup_guest_packages";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."samgyup_package_items";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."samgyup_packages";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."samgyup_refills";



ALTER PUBLICATION "supabase_realtime" ADD TABLE ONLY "public"."samgyup_sessions";






GRANT USAGE ON SCHEMA "public" TO "postgres";
GRANT USAGE ON SCHEMA "public" TO "anon";
GRANT USAGE ON SCHEMA "public" TO "authenticated";
GRANT USAGE ON SCHEMA "public" TO "service_role";











































































































































































GRANT ALL ON FUNCTION "public"."access_enforced"() TO "anon";
GRANT ALL ON FUNCTION "public"."access_enforced"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."access_enforced"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."add_credit"("p_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_order_id" "uuid", "p_created_at" timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."add_credit"("p_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_order_id" "uuid", "p_created_at" timestamp with time zone) TO "authenticated";
GRANT ALL ON FUNCTION "public"."add_credit"("p_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_order_id" "uuid", "p_created_at" timestamp with time zone) TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_change_plan"("p_business_id" "uuid", "p_new_plan" "text", "p_admin_user_id" "uuid", "p_trial_ends_at" timestamp with time zone, "p_duration_months" integer, "p_metadata" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_change_plan"("p_business_id" "uuid", "p_new_plan" "text", "p_admin_user_id" "uuid", "p_trial_ends_at" timestamp with time zone, "p_duration_months" integer, "p_metadata" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_extend_trial"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_trial_ends_at" timestamp with time zone, "p_metadata" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_extend_trial"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_trial_ends_at" timestamp with time zone, "p_metadata" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_manage_admin_user"("p_target_admin_id" "uuid", "p_action" "text", "p_admin_user_id" "uuid", "p_role" "text", "p_metadata" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_manage_admin_user"("p_target_admin_id" "uuid", "p_action" "text", "p_admin_user_id" "uuid", "p_role" "text", "p_metadata" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_record_payment"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_amount" numeric, "p_currency" "text", "p_status" "text", "p_reference" "text", "p_metadata" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_record_payment"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_amount" numeric, "p_currency" "text", "p_status" "text", "p_reference" "text", "p_metadata" "jsonb") TO "service_role";



GRANT ALL ON FUNCTION "public"."admin_schema_set_updated_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."admin_schema_set_updated_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."admin_schema_set_updated_at"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."admin_set_business_active"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_is_active" boolean, "p_metadata" "jsonb") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."admin_set_business_active"("p_business_id" "uuid", "p_admin_user_id" "uuid", "p_is_active" boolean, "p_metadata" "jsonb") TO "service_role";



REVOKE ALL ON FUNCTION "public"."apply_credit_payment"("p_payment_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_created_at" timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."apply_credit_payment"("p_payment_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_created_at" timestamp with time zone) TO "authenticated";
GRANT ALL ON FUNCTION "public"."apply_credit_payment"("p_payment_id" "uuid", "p_customer_id" "uuid", "p_business_id" "uuid", "p_amount" numeric, "p_note" "text", "p_created_at" timestamp with time zone) TO "service_role";



REVOKE ALL ON FUNCTION "public"."apply_stock_change"("p_business_id" "uuid", "p_product_id" "uuid", "p_variant_id" "uuid", "p_delta" integer, "p_action" "public"."inventory_action", "p_performed_by" "uuid", "p_notes" "text", "p_idempotency_key" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."apply_stock_change"("p_business_id" "uuid", "p_product_id" "uuid", "p_variant_id" "uuid", "p_delta" integer, "p_action" "public"."inventory_action", "p_performed_by" "uuid", "p_notes" "text", "p_idempotency_key" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."apply_stock_change"("p_business_id" "uuid", "p_product_id" "uuid", "p_variant_id" "uuid", "p_delta" integer, "p_action" "public"."inventory_action", "p_performed_by" "uuid", "p_notes" "text", "p_idempotency_key" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."assign_order_number"() TO "anon";
GRANT ALL ON FUNCTION "public"."assign_order_number"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."assign_order_number"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."business_is_unclaimed"("p_business_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."business_is_unclaimed"("p_business_id" "uuid") TO "authenticated";
GRANT ALL ON FUNCTION "public"."business_is_unclaimed"("p_business_id" "uuid") TO "service_role";



REVOKE ALL ON FUNCTION "public"."can_create_order"("p_business_id" "uuid", "p_created_at" timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."can_create_order"("p_business_id" "uuid", "p_created_at" timestamp with time zone) TO "authenticated";
GRANT ALL ON FUNCTION "public"."can_create_order"("p_business_id" "uuid", "p_created_at" timestamp with time zone) TO "service_role";



REVOKE ALL ON FUNCTION "public"."check_downgrade"("p_business_id" "uuid", "p_target_plan" "text") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."check_downgrade"("p_business_id" "uuid", "p_target_plan" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."cleanup_old_data"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."cleanup_old_data"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."decrement_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."decrement_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."decrement_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."decrement_stock"("p_product_id" "uuid", "p_qty" integer) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."decrement_stock"("p_product_id" "uuid", "p_qty" integer) TO "authenticated";
GRANT ALL ON FUNCTION "public"."decrement_stock"("p_product_id" "uuid", "p_qty" integer) TO "service_role";



GRANT ALL ON FUNCTION "public"."effective_plan_limits"("p_business_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."enforce_promo_limit"() TO "anon";
GRANT ALL ON FUNCTION "public"."enforce_promo_limit"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."enforce_promo_limit"() TO "service_role";



GRANT ALL ON FUNCTION "public"."enforce_room_limit"() TO "anon";
GRANT ALL ON FUNCTION "public"."enforce_room_limit"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."enforce_room_limit"() TO "service_role";



GRANT ALL ON FUNCTION "public"."enforce_staff_limit"() TO "anon";
GRANT ALL ON FUNCTION "public"."enforce_staff_limit"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."enforce_staff_limit"() TO "service_role";



GRANT ALL ON FUNCTION "public"."enforce_table_limit"() TO "anon";
GRANT ALL ON FUNCTION "public"."enforce_table_limit"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."enforce_table_limit"() TO "service_role";



GRANT ALL ON FUNCTION "public"."get_my_business_id"() TO "anon";
GRANT ALL ON FUNCTION "public"."get_my_business_id"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."get_my_business_id"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."increment_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."increment_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."increment_credit_owed"("p_customer_id" "uuid", "p_amount" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."increment_shift_expenses"("p_shift_id" "uuid", "p_amount" numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."increment_shift_expenses"("p_shift_id" "uuid", "p_amount" numeric) TO "authenticated";
GRANT ALL ON FUNCTION "public"."increment_shift_expenses"("p_shift_id" "uuid", "p_amount" numeric) TO "service_role";



REVOKE ALL ON FUNCTION "public"."is_business_live"("p_business_id" "uuid") FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."is_business_live"("p_business_id" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."is_platform_admin"("required_role" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."is_platform_admin"("required_role" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."is_platform_admin"("required_role" "text") TO "service_role";



REVOKE ALL ON FUNCTION "public"."list_admin_users"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."list_admin_users"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."list_admin_users"() TO "service_role";



GRANT ALL ON FUNCTION "public"."lock_dining_mode"() TO "service_role";



GRANT ALL ON FUNCTION "public"."next_order_number"("p_business_id" "uuid", "p_tz" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."orders_set_order_date"() TO "service_role";



GRANT ALL ON FUNCTION "public"."plan_limits"("p_plan" "text") TO "anon";
GRANT ALL ON FUNCTION "public"."plan_limits"("p_plan" "text") TO "authenticated";
GRANT ALL ON FUNCTION "public"."plan_limits"("p_plan" "text") TO "service_role";



GRANT ALL ON FUNCTION "public"."samgyup_assert_owned"("p_table" "text", "p_id" "uuid", "p_business" "uuid") TO "service_role";



GRANT ALL ON FUNCTION "public"."samgyup_clock_events_check_refs"() TO "service_role";



GRANT ALL ON FUNCTION "public"."samgyup_package_items_check_refs"() TO "service_role";



GRANT ALL ON FUNCTION "public"."samgyup_refills_check_refs"() TO "service_role";



GRANT ALL ON FUNCTION "public"."samgyup_sessions_check_refs"() TO "service_role";



GRANT ALL ON FUNCTION "public"."samgyup_touch_row"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."server_now"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."server_now"() TO "anon";
GRANT ALL ON FUNCTION "public"."server_now"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."server_now"() TO "service_role";



GRANT ALL ON FUNCTION "public"."set_business_trial_defaults"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_business_trial_defaults"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_business_trial_defaults"() TO "service_role";



GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."set_updated_at"() TO "service_role";



REVOKE ALL ON FUNCTION "public"."summarize_and_cleanup"() FROM PUBLIC;
GRANT ALL ON FUNCTION "public"."summarize_and_cleanup"() TO "service_role";



GRANT ALL ON FUNCTION "public"."sync_product_availability"() TO "anon";
GRANT ALL ON FUNCTION "public"."sync_product_availability"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."sync_product_availability"() TO "service_role";



GRANT ALL ON FUNCTION "public"."touch_parent_product"() TO "anon";
GRANT ALL ON FUNCTION "public"."touch_parent_product"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."touch_parent_product"() TO "service_role";



GRANT ALL ON FUNCTION "public"."update_updated_at"() TO "anon";
GRANT ALL ON FUNCTION "public"."update_updated_at"() TO "authenticated";
GRANT ALL ON FUNCTION "public"."update_updated_at"() TO "service_role";
























GRANT ALL ON TABLE "public"."admin_activity_logs" TO "anon";
GRANT ALL ON TABLE "public"."admin_activity_logs" TO "authenticated";
GRANT ALL ON TABLE "public"."admin_activity_logs" TO "service_role";



GRANT ALL ON TABLE "public"."admin_users" TO "anon";
GRANT ALL ON TABLE "public"."admin_users" TO "authenticated";
GRANT ALL ON TABLE "public"."admin_users" TO "service_role";



GRANT ALL ON TABLE "public"."audit_logs" TO "anon";
GRANT ALL ON TABLE "public"."audit_logs" TO "authenticated";
GRANT ALL ON TABLE "public"."audit_logs" TO "service_role";



GRANT ALL ON TABLE "public"."business_configs" TO "anon";
GRANT ALL ON TABLE "public"."business_configs" TO "authenticated";
GRANT ALL ON TABLE "public"."business_configs" TO "service_role";



GRANT ALL ON TABLE "public"."business_order_counters" TO "service_role";



GRANT SELECT,MAINTAIN ON TABLE "public"."businesses" TO "anon";
GRANT SELECT,MAINTAIN ON TABLE "public"."businesses" TO "authenticated";
GRANT ALL ON TABLE "public"."businesses" TO "service_role";



GRANT INSERT("id") ON TABLE "public"."businesses" TO "authenticated";



GRANT INSERT("name"),UPDATE("name") ON TABLE "public"."businesses" TO "authenticated";



GRANT INSERT("business_type"),UPDATE("business_type") ON TABLE "public"."businesses" TO "authenticated";



GRANT INSERT("subscription_plan") ON TABLE "public"."businesses" TO "authenticated";



GRANT UPDATE("logo_url") ON TABLE "public"."businesses" TO "authenticated";



GRANT UPDATE("address") ON TABLE "public"."businesses" TO "authenticated";



GRANT UPDATE("phone") ON TABLE "public"."businesses" TO "authenticated";



GRANT UPDATE("email") ON TABLE "public"."businesses" TO "authenticated";



GRANT UPDATE("currency") ON TABLE "public"."businesses" TO "authenticated";



GRANT UPDATE("timezone") ON TABLE "public"."businesses" TO "authenticated";



GRANT ALL ON TABLE "public"."cashier_shifts" TO "anon";
GRANT ALL ON TABLE "public"."cashier_shifts" TO "authenticated";
GRANT ALL ON TABLE "public"."cashier_shifts" TO "service_role";



GRANT ALL ON TABLE "public"."cashier_shifts_backup_20261104" TO "anon";
GRANT ALL ON TABLE "public"."cashier_shifts_backup_20261104" TO "authenticated";
GRANT ALL ON TABLE "public"."cashier_shifts_backup_20261104" TO "service_role";



GRANT ALL ON TABLE "public"."categories" TO "anon";
GRANT ALL ON TABLE "public"."categories" TO "authenticated";
GRANT ALL ON TABLE "public"."categories" TO "service_role";



GRANT ALL ON TABLE "public"."credit_customers" TO "anon";
GRANT ALL ON TABLE "public"."credit_customers" TO "authenticated";
GRANT ALL ON TABLE "public"."credit_customers" TO "service_role";



GRANT ALL ON TABLE "public"."credit_settlements" TO "anon";
GRANT ALL ON TABLE "public"."credit_settlements" TO "authenticated";
GRANT ALL ON TABLE "public"."credit_settlements" TO "service_role";



GRANT ALL ON TABLE "public"."credit_transactions" TO "anon";
GRANT ALL ON TABLE "public"."credit_transactions" TO "authenticated";
GRANT ALL ON TABLE "public"."credit_transactions" TO "service_role";



GRANT ALL ON TABLE "public"."daily_business_stats" TO "anon";
GRANT ALL ON TABLE "public"."daily_business_stats" TO "authenticated";
GRANT ALL ON TABLE "public"."daily_business_stats" TO "service_role";



GRANT ALL ON TABLE "public"."daily_product_stats" TO "anon";
GRANT ALL ON TABLE "public"."daily_product_stats" TO "authenticated";
GRANT ALL ON TABLE "public"."daily_product_stats" TO "service_role";



GRANT ALL ON TABLE "public"."inventory_logs" TO "anon";
GRANT ALL ON TABLE "public"."inventory_logs" TO "authenticated";
GRANT ALL ON TABLE "public"."inventory_logs" TO "service_role";



GRANT ALL ON TABLE "public"."kitchen_tickets" TO "anon";
GRANT ALL ON TABLE "public"."kitchen_tickets" TO "authenticated";
GRANT ALL ON TABLE "public"."kitchen_tickets" TO "service_role";



GRANT ALL ON TABLE "public"."order_items" TO "anon";
GRANT ALL ON TABLE "public"."order_items" TO "authenticated";
GRANT ALL ON TABLE "public"."order_items" TO "service_role";



GRANT ALL ON TABLE "public"."order_payments" TO "anon";
GRANT ALL ON TABLE "public"."order_payments" TO "authenticated";
GRANT ALL ON TABLE "public"."order_payments" TO "service_role";



GRANT ALL ON TABLE "public"."orders" TO "anon";
GRANT ALL ON TABLE "public"."orders" TO "authenticated";
GRANT ALL ON TABLE "public"."orders" TO "service_role";



GRANT ALL ON SEQUENCE "public"."orders_order_number_seq" TO "anon";
GRANT ALL ON SEQUENCE "public"."orders_order_number_seq" TO "authenticated";
GRANT ALL ON SEQUENCE "public"."orders_order_number_seq" TO "service_role";



GRANT ALL ON TABLE "public"."payments" TO "anon";
GRANT ALL ON TABLE "public"."payments" TO "authenticated";
GRANT ALL ON TABLE "public"."payments" TO "service_role";



GRANT ALL ON TABLE "public"."product_components" TO "anon";
GRANT ALL ON TABLE "public"."product_components" TO "authenticated";
GRANT ALL ON TABLE "public"."product_components" TO "service_role";



GRANT ALL ON TABLE "public"."product_variants" TO "anon";
GRANT ALL ON TABLE "public"."product_variants" TO "authenticated";
GRANT ALL ON TABLE "public"."product_variants" TO "service_role";



GRANT ALL ON TABLE "public"."products" TO "anon";
GRANT ALL ON TABLE "public"."products" TO "authenticated";
GRANT ALL ON TABLE "public"."products" TO "service_role";



GRANT SELECT,MAINTAIN ON TABLE "public"."profiles" TO "anon";
GRANT SELECT,INSERT,MAINTAIN ON TABLE "public"."profiles" TO "authenticated";
GRANT ALL ON TABLE "public"."profiles" TO "service_role";



GRANT UPDATE("full_name") ON TABLE "public"."profiles" TO "authenticated";



GRANT UPDATE("avatar_url") ON TABLE "public"."profiles" TO "authenticated";



GRANT UPDATE("updated_at") ON TABLE "public"."profiles" TO "authenticated";



GRANT ALL ON TABLE "public"."promo_items" TO "anon";
GRANT ALL ON TABLE "public"."promo_items" TO "authenticated";
GRANT ALL ON TABLE "public"."promo_items" TO "service_role";



GRANT ALL ON TABLE "public"."promos" TO "anon";
GRANT ALL ON TABLE "public"."promos" TO "authenticated";
GRANT ALL ON TABLE "public"."promos" TO "service_role";



GRANT ALL ON TABLE "public"."public_sites" TO "service_role";



GRANT ALL ON TABLE "public"."receipts" TO "anon";
GRANT ALL ON TABLE "public"."receipts" TO "authenticated";
GRANT ALL ON TABLE "public"."receipts" TO "service_role";



GRANT ALL ON TABLE "public"."refill_requests" TO "service_role";
GRANT SELECT,UPDATE ON TABLE "public"."refill_requests" TO "authenticated";



GRANT ALL ON TABLE "public"."reservations" TO "service_role";



GRANT ALL ON TABLE "public"."restaurant_rooms" TO "anon";
GRANT ALL ON TABLE "public"."restaurant_rooms" TO "authenticated";
GRANT ALL ON TABLE "public"."restaurant_rooms" TO "service_role";



GRANT ALL ON TABLE "public"."restaurant_tables" TO "anon";
GRANT ALL ON TABLE "public"."restaurant_tables" TO "authenticated";
GRANT ALL ON TABLE "public"."restaurant_tables" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."samgyup_clock_events" TO "authenticated";
GRANT ALL ON TABLE "public"."samgyup_clock_events" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,TRIGGER,MAINTAIN,UPDATE ON TABLE "public"."samgyup_guest_packages" TO "authenticated";
GRANT ALL ON TABLE "public"."samgyup_guest_packages" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,TRIGGER,MAINTAIN,UPDATE ON TABLE "public"."samgyup_package_items" TO "authenticated";
GRANT ALL ON TABLE "public"."samgyup_package_items" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,TRIGGER,MAINTAIN,UPDATE ON TABLE "public"."samgyup_packages" TO "authenticated";
GRANT ALL ON TABLE "public"."samgyup_packages" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,TRIGGER,MAINTAIN ON TABLE "public"."samgyup_refills" TO "authenticated";
GRANT ALL ON TABLE "public"."samgyup_refills" TO "service_role";



GRANT SELECT,INSERT,REFERENCES,TRIGGER,MAINTAIN,UPDATE ON TABLE "public"."samgyup_sessions" TO "authenticated";
GRANT ALL ON TABLE "public"."samgyup_sessions" TO "service_role";



GRANT ALL ON TABLE "public"."staff_members" TO "authenticated";
GRANT ALL ON TABLE "public"."staff_members" TO "service_role";



GRANT ALL ON TABLE "public"."staff_sessions" TO "anon";
GRANT ALL ON TABLE "public"."staff_sessions" TO "authenticated";
GRANT ALL ON TABLE "public"."staff_sessions" TO "service_role";



GRANT ALL ON TABLE "public"."subscription_plans" TO "anon";
GRANT ALL ON TABLE "public"."subscription_plans" TO "authenticated";
GRANT ALL ON TABLE "public"."subscription_plans" TO "service_role";



GRANT ALL ON TABLE "public"."table_qr_tokens" TO "service_role";
GRANT SELECT,INSERT,UPDATE ON TABLE "public"."table_qr_tokens" TO "authenticated";



GRANT ALL ON TABLE "public"."void_order_items" TO "anon";
GRANT ALL ON TABLE "public"."void_order_items" TO "authenticated";
GRANT ALL ON TABLE "public"."void_order_items" TO "service_role";



GRANT ALL ON TABLE "public"."web_categories" TO "anon";
GRANT ALL ON TABLE "public"."web_categories" TO "authenticated";
GRANT ALL ON TABLE "public"."web_categories" TO "service_role";



GRANT ALL ON TABLE "public"."web_product_flags" TO "service_role";



GRANT ALL ON TABLE "public"."web_menu_items" TO "anon";
GRANT ALL ON TABLE "public"."web_menu_items" TO "authenticated";
GRANT ALL ON TABLE "public"."web_menu_items" TO "service_role";



GRANT ALL ON TABLE "public"."web_orders" TO "service_role";



GRANT ALL ON TABLE "public"."web_package_items" TO "anon";
GRANT ALL ON TABLE "public"."web_package_items" TO "authenticated";
GRANT ALL ON TABLE "public"."web_package_items" TO "service_role";



GRANT ALL ON TABLE "public"."web_packages" TO "anon";
GRANT ALL ON TABLE "public"."web_packages" TO "authenticated";
GRANT ALL ON TABLE "public"."web_packages" TO "service_role";









ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON SEQUENCES TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON FUNCTIONS TO "service_role";






ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "postgres";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "anon";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "authenticated";
ALTER DEFAULT PRIVILEGES FOR ROLE "postgres" IN SCHEMA "public" GRANT ALL ON TABLES TO "service_role";































