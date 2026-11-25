-- FP-072: tie every order and shift to the build and device that created it
alter table public.orders add column if not exists app_version text;
alter table public.orders add column if not exists device_id text;
alter table public.cashier_shifts add column if not exists app_version text;