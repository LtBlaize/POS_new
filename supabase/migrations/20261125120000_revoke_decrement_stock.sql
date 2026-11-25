-- FP-052 follow-up: decrement_stock has no callers in the app, edge functions, tests,
-- other DB functions, policies or cron, and had no ownership check or search_path.
revoke execute on function public.decrement_stock(uuid, integer) from public, anon, authenticated;
