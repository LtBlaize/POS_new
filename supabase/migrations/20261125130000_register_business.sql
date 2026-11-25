-- FP-047 / FP-049 / FP-131: one server-side registration transaction.
-- Replaces the client's four inserts (businesses, profiles, staff_members,
-- business_configs). Additive: the old INSERT policies are dropped in a later
-- migration, after the app build that calls this function has shipped.
create or replace function public.register_business(
  p_business_name  text,
  p_business_type  text,
  p_full_name      text,
  p_owner_pin_hash text,
  p_owner_pin_salt text,
  p_plan           text default 'growth',
  p_dining_mode    text default 'standard'
) returns uuid
language plpgsql
security definer
set search_path = public
as $fn$
declare
  v_uid         uuid := auth.uid();
  v_business_id uuid := gen_random_uuid();
  v_name        text := btrim(coalesce(p_business_name, ''));
  v_full        text := btrim(coalesce(p_full_name, ''));
  v_restaurant  boolean := (p_business_type = 'restaurant');
  v_perms       jsonb;
begin
  if v_uid is null then raise exception 'not_authenticated'; end if;
  if exists (select 1 from public.profiles where id = v_uid) then
    raise exception 'already_registered';
  end if;
  if v_name = '' or length(v_name) > 120 then raise exception 'invalid_business_name'; end if;
  if v_full = '' or length(v_full) > 120 then raise exception 'invalid_full_name'; end if;
  if coalesce(p_business_type, '') not in ('restaurant', 'retail') then
    raise exception 'invalid_business_type';
  end if;
  if coalesce(p_plan, '') not in ('starter', 'growth', 'pro') then
    raise exception 'invalid_plan';
  end if;
  if coalesce(p_dining_mode, '') not in ('standard', 'samgyup') then
    raise exception 'invalid_dining_mode';
  end if;
  if p_dining_mode = 'samgyup' and (not v_restaurant or p_plan = 'starter') then
    raise exception 'samgyup_requires_restaurant_growth_or_pro';
  end if;
  if coalesce(p_owner_pin_hash, '') = '' or coalesce(p_owner_pin_salt, '') = '' then
    raise exception 'invalid_pin';
  end if;

  v_perms := case when v_restaurant then
      jsonb_build_object(
        'manager', jsonb_build_array('pos','orders','kitchen','inventory','reports','settings'),
        'cashier', jsonb_build_array('pos','orders','settings'),
        'kitchen', jsonb_build_array('kitchen'))
    else
      jsonb_build_object('cashier', jsonb_build_array('pos','orders','utang'))
    end;

  -- trial dates come from trg_set_business_trial_defaults (BEFORE INSERT)
  insert into public.businesses (id, name, business_type, subscription_plan)
  values (v_business_id, v_name, p_business_type::public.business_type,
          p_plan::public.subscription_plan);

  insert into public.profiles (id, business_id, full_name, role)
  values (v_uid, v_business_id, v_full, 'owner');

  insert into public.staff_members (business_id, name, role, pin_hash, pin_salt, is_active)
  values (v_business_id, v_full, 'owner', p_owner_pin_hash, p_owner_pin_salt, true);

  insert into public.business_configs
    (business_id, tax_rate, enable_kitchen_display, enable_table_management,
     enable_barcode_scanner, enable_inventory_alerts, role_permissions, dining_mode)
  values
    (v_business_id, 0.00, v_restaurant, v_restaurant,
     not v_restaurant, not v_restaurant, v_perms, p_dining_mode);

  return v_business_id;
end;
$fn$;

revoke execute on function public.register_business(text,text,text,text,text,text,text) from public, anon;
grant  execute on function public.register_business(text,text,text,text,text,text,text) to authenticated, service_role;