-- FP-052: next_order_number is SECURITY DEFINER, unused by the app and by the
-- assign_order_number trigger (which numbers orders), and was executable by anon.
revoke execute on function public.next_order_number(uuid, text) from public, anon, authenticated;