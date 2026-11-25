-- FP-082: pin search_path on the credit and stock functions (hygiene).
-- They are SECURITY INVOKER and reference only public objects and built-ins.
alter function public.add_credit(uuid, uuid, uuid, numeric, text, uuid, timestamp with time zone)
  set search_path = public;
alter function public.apply_credit_payment(uuid, uuid, uuid, numeric, text, timestamp with time zone)
  set search_path = public;
alter function public.apply_stock_change(uuid, uuid, uuid, integer, public.inventory_action, uuid, text, text)
  set search_path = public;