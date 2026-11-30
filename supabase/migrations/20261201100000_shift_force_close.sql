-- FP-058, FP-032, FP-073, FP-083: force close of stale shifts and cash count control.
-- Additive only. No existing row is changed and no function is added.

alter table public.cashier_shifts
  add column if not exists closed_by_staff_id   uuid,
  add column if not exists closed_by_staff_name text,
  add column if not exists force_closed         boolean not null default false,
  add column if not exists force_close_reason   text,
  add column if not exists expected_cash        numeric,
  add column if not exists variance_reason      text;

comment on column public.cashier_shifts.closed_by_staff_id is
  'Who closed the shift. staff_id / staff_name stay the cashier who opened it.';
comment on column public.cashier_shifts.expected_cash is
  'Expected cash at close, stored so the variance can be audited later.';

alter table public.business_configs
  add column if not exists stale_shift_hours numeric not null default 16
    check (stale_shift_hours > 0),
  add column if not exists count_variance_threshold numeric(12,2) not null default 5.00
    check (count_variance_threshold >= 0);

comment on column public.business_configs.count_variance_threshold is
  'Variance (absolute, in the business own currency) above which a reason is required.';