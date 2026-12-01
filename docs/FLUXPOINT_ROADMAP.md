# FluxPoint POS - Fix and Improvement Roadmap

**Built from:** `FLUXPOINT_FULL_AUDIT.md` (Sections 0-39, evidence as of 2026-11-25, code read at HEAD `05c0583` plus the uncommitted patch)
**Stack:** Flutter / Dart, Riverpod, Supabase (Postgres + Edge Functions), local SQLite, Shelf LAN server, offline-first, Android + Windows
**Scale today:** about 5 businesses with orders, 339 orders in the last 30 days. This is a good window to fix foundations before volume grows.


---

## PROGRESS LOG (update after every fix)

**Last updated:** 2026-12-01 (Device test: 2.C1 force close and 2.C2 normal close on Bl..., PARTIAL)

**Next up:** Device test for 2.C3 (offline shift adoption) on Blair's Eatery, then push and roll out the build

| Task | Status | Date | Result / evidence |
|---|---|---|---|
| 0.1 Restore baseline migration (FP-087) | **DONE** | 2026-11-25 | Hosted `public` schema dumped and committed as `20261118080000_baseline.sql` (156,522 bytes). Replay into a fresh Postgres 17 container exited 0; counts match hosted: 45 tables, 45 functions, 76 policies, 27 triggers. Also confirmed FP-005 on the live DB: `access_enforced()` is `select false` |
| Check: `cron.job` (FP-057) | **DONE** | 2026-11-25 | Query returned no rows: no pg_cron job calls `summarize_and_cleanup()`. FP-057 is not running through cron. Still do not schedule it before Task 3.8 |
| Supabase migration history repair | **DONE** | 2026-11-25 | Production history had no rows. Baseline `20261118080000` marked applied with `migration repair` (history row only, no SQL run). Dry run then listed only the new migration, so `db push` is now safe to use |
| 0.2 Version and device stamping (FP-072) | **DONE** | 2026-11-25 | Migration `20261125090000_stamp_app_version_device.sql` applied (nullable `orders.app_version`, `orders.device_id`, `cashier_shifts.app_version`). `AppInfo` stamps orders on the online insert and the offline queue payload; the replay passes the payload through whole. Shifts are stamped in `_pushShift` (server copy only, no local column), so the column holds the build that last pushed the shift. Settings > General shows the version. `pubspec.yaml` is `1.0.1+2`. Verified on the test business: online order 1 and offline-test orders 2 and 3 all show `1.0.1+2` with the same `device_id`; the new shift (Maylet) shows `1.0.1+2`. Rows from before the patch stay null |
| 0.6 Backups and restore drill (FP-057) | **PARTIAL** | 2026-11-25 | **Done:** `supabase db dump` (data only) taken from production and restored into a throwaway local Postgres 17 on top of the committed baseline plus the 0.2 migration. Counts match production: orders 1653, order_items 7120, cashier_shifts 208, void_order_items 96, businesses 13, 49 public tables; `sum(total_amount)` x100 = 71590904 on both. **Not done:** the Supabase project is on the free plan with NO provider backups (confirmed 2026-11-25), so a stopgap daily dump was added: `scripts/backup_dump.ps1` (checks size, 40+ public tables and order rows before keeping a file, keeps 14, logs to `backup.log`). First manual run 2026-11-25 10:50 OK (45 tables, orders=1655, order_items=7131); scheduled daily 23:30 as Task Scheduler task "FluxPoint daily dump". Still open: first scheduled run not yet seen in the log, dumps sit on one disk, and they contain auth data (hashes, tokens) so they must stay out of the repo and synced folders; the `auth` restore is untested (the drill loaded the public-only dump). Dump files are kept outside the repo in `%USERPROFILE%\fp_backups` |
| 1.2 Risky functions, part 1 (FP-052) | **PARTIAL** | 2026-11-25 | `next_order_number` was SECURITY DEFINER with no fixed search_path and executable by anon and authenticated; no caller in the repo or in `C:\Code`, and the `assign_order_number` trigger keeps its own counter. Migration `20261125100000_revoke_next_order_number_public.sql` was applied through `db push` and recorded in history, but it had NO effect (privilege check still true/true/true). The same revoke run directly in the SQL editor as `postgres` worked: `has_function_privilege` now anon false, authenticated false, service_role true. Cause of the `db push` no-op not determined; confirm every permission migration with `has_function_privilege`. `add_credit`, `apply_credit_payment`, `apply_stock_change` are SECURITY INVOKER, not anon-callable, RLS on for all touched tables; setting `search_path = public` on them is pending as a separate migration. Numbering check after the revoke: a new test order (7) got the next number after 6 |
| 1.2 Risky functions, part 2 (FP-082) | **DONE (this part)** | 2026-11-25 | Migration `20261125110000_set_search_path_credit_stock_functions.sql` pins `search_path = public` on `add_credit`, `apply_credit_payment` and `apply_stock_change` (SECURITY INVOKER, not anon-callable, bodies reference only public objects). Dry run listed only this migration; history shows it applied. Verified in the catalog, not the history table: `pg_proc.proconfig` shows `{search_path=public}` on all three. No test residue: `inventory_logs` has no search_path-test row, and the one stock change seen on the test product (7 to 6) is the sale of order 7. If `ALTER FUNCTION` went through `db push` as the CLI role, that weakens the guess that the earlier no-op `REVOKE` was a role problem; its cause is still undetermined. Open in 1.2: functions after row 20 of the S9 output not reviewed; ownership checks depend on the RLS policy review in 1.6 |
| 1.2 Risky functions, part 3 (FP-052, FP-051) | **DONE** | 2026-11-25 | Reviewed all 45 functions in `public` (`pg_proc` with `has_function_privilege` and `proconfig`). FP-051 closed: the five `admin_*` functions and `check_downgrade` are not executable by anon or authenticated. `list_admin_users` checks `is_platform_admin('platform_admin')` inside. `increment_shift_expenses` already had `search_path=public`. `decrement_stock` (SECURITY INVOKER, no search_path, no ownership check) had no callers in the repo, `C:\Code`, other functions, policies or cron: revoked from public, anon, authenticated by `20261125120000_revoke_decrement_stock.sql` through `db push` (dry run: up to date). Verified with `has_function_privilege`: anon false, authenticated false, service_role true. The revoke took effect through `db push` this time, so the earlier `next_order_number` no-op is still unexplained. Left as is on purpose until the policy review (1.6): `get_my_business_id`, `is_platform_admin`, `effective_plan_limits`, `can_create_order`, `business_is_unclaimed` (probably used by policies; a revoke could make queries error). Carried forward: `is_platform_admin(NULL)` passes for any active admin (FP-039, fixed in 1.4 by passing an explicit role); about 15 SECURITY INVOKER functions have no `search_path` (read bodies before pinning); ownership checks depend on 1.6 |
| Check: tax rate and receipts (FP-221/222) | **VERIFIED** | 2026-11-28 | Read-only SQL plus code read. All 14 businesses have tax_rate 0.00; 0 of 1,689 orders ever stored tax_amount > 0; 128 of 1,217 receipts carry tax_rate 0.12 (3 businesses, 2026-04-22 to 04-28) with tax_amount 0, in the first week of development (commit 3b151fa 'Broken Payments', 04-27); cause not proven. April orders: total equals subtotal on all 143 rows, so no stored total was wrong. Code today: tax = subtotal * taxRate added on top (tax-exclusive); settings label says '%' but the raw value is used as a fraction (typing 12 would charge 12x). Latent: no live effect while every rate is 0. Fix waits for D1 (Task 2.A1) |
| Check: summarize_and_cleanup callers (FP-057) | **PARTIAL** | 2026-11-28 | No caller found. cron.job empty (11-25); no public function body references it (pg_proc search, no rows); no repo file references it except the baseline definition (granted to service_role only, revoked from PUBLIC); production has 3 Edge Functions, all admin-* (admin-subscription-action, admin-record-payment, admin-manage-admins, version 1, 2026-09-10). Not done: the deployed code of those three and any external scheduler holding the service-role key. Still do not schedule before Task 3.8 |
| 1.1 Registration RPC (FP-047, FP-049, FP-131) | **PARTIAL** | 2026-11-28 | Migration 20261125130000_register_business.sql is live: register_business exists, SECURITY DEFINER, anon cannot execute (catalog query 2026-11-28); validates input, one business per user, search_path pinned; the app calls it since commit 8953bd6 (2026-11-25). Client code only selects or updates businesses and business_configs (no insert or upsert found in lib). NOT done: businesses_insert and configs_insert are still WITH CHECK true (pg_policies 2026-11-28), so the open insert path remains; hosted Auth settings (email confirmation, password length) unchecked; the plan is still chosen by the client (trigger sets only trial dates, 7 days); no rate limit. Unknown: uncommitted changes in auth_provider.dart and the contents of supabase/functions (two pasted commands were joined) |
| Check: orders without shift and stale shifts (FP-058, FP-084, FP-128) | **PARTIAL** | 2026-11-28 | 114 of 380 orders in 30 days have shift_id null (468803ce 93 of 220, 9387d6fc 12 of 60, fa374e15 9 of 58; last such order 2026-11-21). In 17 of them (468803ce 10-31 and 11-01, 9387d6fc 11-01 to 11-05) a shift that was later closed was open for the business, so this is a stamping gap, not just selling with no shift; the other 97 are unproven because a never-closed shift was open. 25 shifts open over 24h (audit said 23): 15 from April to September, 1 from October, 9 from November; 6 in afeeea74. app_version is null on all except two test-business shifts, so real devices are probably not on build 1.0.1+2. Root cause not read yet. D10 decides the clean-up |
| Check: rollout of build 1.0.1+2 (affects 0.2, 1.1) | **VERIFIED** | 2026-11-28 | Orders since 2026-11-25 by app_version: only test business c8bb6321 has 1.0.1+2 (7 orders). Real businesses 468803ce (22 orders, last 11-26), 9387d6fc (6, last 11-27) and fa374e15 (6, last 11-26) still show app_version null, so real devices have not received the build that stamps versions and calls register_business. Task 0.2 is verified only on the test business; 1.1 cannot drop the open insert policies until real devices update (old builds insert businesses and configs directly). Checkout shift lookup (checkout_service.dart lines 147-151) swallows errors with debugPrint only, so a failed lookup leaves the order without a shift |
| Check: why orders have no shift (FP-084, FP-128), cause open | **PARTIAL** | 2026-11-28 | Refuted: several open shifts for one cashier (every unstamped order had exactly 1 own open shift, same as stamped); order path alone (walk-in is stamped about half the time at 468803ce); cashier without own shift (113 of 114 unstamped orders had a cashier whose own shift was open). Unproven: old build, because the code has written shift device_id since commit 2694551 (2026-05-08) yet most shifts including recent real ones have device_id null, so null device_id says nothing about the build. Unstamped orders appear on 11-11 to 11-21 mixed with stamped ones on the same days and none after 11-21; no commit between 11-10 and 11-25 looks like a fix (diffs not read) and volume dropped after 11-22. Code facts: checkout swallows a failed shift lookup (checkout_service.dart 147-151) and getOpenShift has a silent catch (shift_service.dart line 229). Open: pay-later paths and other order creators may never stamp a shift; why server shifts lack device_id. Counts from the overlap queries double count overlapping shifts |
| Check + fix: orders without shift_id (FP-084, FP-128), server trigger | **PARTIAL** | 2026-11-28 | App cause not found. Refuted: random per-order failures (none of 113 unstamped orders within 15 min of a stamped order from the same cashier), pay-later path (pay-now orders unstamped 58%), old build, several open shifts, cashier without own shift. Pattern: long runs per cashier or shift (one cashier 47 orders over 4 days), and 10 orders at 468803ce on 11-26 stamped with a shift closed 11-22; a stale cached currentShiftProvider is suspected but unproven. Scope over all time: 1422 orders with a cashier have null shift_id, 1309 matchable, 113 unmatchable (April, before the first shifts); mostly April to June, recent problem is 468803ce (94). Rule check on 259 stamped orders from the last 90 days: 249 agree, 0 differ, 10 no match (those were stamped with a shift closed 4 days earlier). DONE 2026-11-28: migration 20261128090000_stamp_order_shift.sql applied to production via db push. BEFORE INSERT trigger trg_orders_stamp_shift fills a null shift_id with the cashier's shift open at created_at (same business, latest opened_at wins), never overwrites, never blocks a sale (error becomes a warning). Verified in the catalog: trigger enabled O, anon and authenticated execute false/false, SECURITY DEFINER, search_path=public. Rollback test on Blair's Eatery (afeeea74) passed 4 of 4: fills null, no overwrite, no cashier stays null, backfill rule restores the original. NOT done: backfill of existing orders (shift_stamp_backfill.sql with biz, since, max_age_hours; updating orders bumps updated_at through trg_orders); app fix (retry once, check the shift is still open, show a warning); device_id loss (code read, not run: getOpenShift writes the server row with _shiftToRow which has no device_id, then _pushShift uploads null; 84 of 86 closed shifts have null). Orders 7+ days into a stale shift are not backfilled until the stale-shift cleanup (FP-058). Real businesses are Annamart, Liriko, House of Maki, IH!, Luxowash and Luxx Carrus; the rest are test data |
| Backfill orders.shift_id: Blair's Eatery (FP-084, FP-128) | **PARTIAL** | 2026-11-28 | DONE 2026-11-28: shift_stamp_backfill.sql run on Blair's Eatery (afeeea74), since 2026-10-01, max_age_hours null: 46 orders stamped in one statement. Checks: [N] still null with a cashier, [N] without a cashier, 0 stamped orders outside their shift window, second run stamped 0. Side effect as expected: updated_at set to now() on the 46 rows via trg_orders. Trigger check on real new sales still PENDING: as of 2026-11-28 the newest orders (afeeea74 05:40 UTC, 9387d6fc 11-27 17:50 UTC) were stamped but may predate the push; trigger enabled O. NOT done: House of Maki (468803ce), other real businesses, app fix, device_id fix |
| Backfill orders.shift_id: Blair's Eatery (FP-084, FP-128) | **PARTIAL** | 2026-11-28 | DONE 2026-11-28: shift_stamp_backfill.sql run on Blair's Eatery (afeeea74), since 2026-10-01, max_age_hours null: 46 orders stamped in one statement. Checks on 67 orders since 2026-10-01: 0 null with a cashier, 0 without a cashier, 0 stamped outside their shift window (business, staff, opened_at, closed_at). Side effect as expected: updated_at set to now() on the 46 rows via trg_orders. Second run (idempotence) result: PENDING. Trigger check on real new sales still PENDING: newest orders seen (afeeea74 05:40 UTC, 9387d6fc 11-27 17:50 UTC) were stamped but may predate the push; trigger enabled O. NOT done: House of Maki (468803ce), other real businesses, app fix, device_id fix |
| Backfill orders.shift_id: House of Maki (FP-084, FP-128) | **PARTIAL** | 2026-11-28 | DONE 2026-11-28: shift_stamp_backfill.sql run on House of Maki (468803ce), since 2026-10-15, max_age_hours 72. Preview: 94 candidates, 0 without matching shift, 84 to stamp, 10 skipped as too old. Run: 84 orders stamped in one statement. Checks: 0 stamped orders outside their shift window, 10 left null with a cashier, 211 stamped since 2026-10-15, second run stamped 0. The 10 skipped orders all belong to cashier ae8fb5fc in two shifts left open for days: 2f120ffd (opened 10-21, closed 11-01, 5 orders) and 4e75ffb9 (opened 11-01, closed 11-17, 5 orders); left null on purpose, for the stale-shift cleanup (FP-058, 2.C1). Side effect as expected: updated_at set to now() on the 84 rows via trg_orders. Trigger check on real new sales still PENDING. NOT done: other real businesses, app fix, device_id fix |
| Backfill orders.shift_id: Annamart, Liriko and Luxowash checked (FP-084, FP-128, FP-058) | **PARTIAL** | 2026-11-28 | DONE 2026-11-28: shift_stamp_backfill.sql run on Annamart (9387d6fc), since 2026-10-01, max_age_hours 72: preview 20 candidates, 10 to stamp, 10 too old; run stamped 10. Checks: 0 stamped orders outside their shift window, 10 left null with a cashier, 58 stamped since 2026-10-01. Second run: PENDING. Preview across the real businesses since 2026-10-01 (Annamart, Liriko, IH!, Luxowash, Luxx Carrus; House of Maki done earlier): IH! 0029337b and Luxx Carrus 6d0e4897 have nothing to backfill. Liriko (fa374e15): 27 candidates, 0 stampable, all in two shifts still OPEN since 2026-08-31 (about 61 days): a678aeed-9e46-4e54-9f60-60f13ff535ba (15 orders) and a5bb3df4-ebd4-438e-83fd-90699c7d8fc8 (12 orders). New Liriko sales from those two staff keep going into these stale shifts, so Liriko shift and cash reports are wrong until a manager closes them with a count (D10). Annamart skipped 10 in stale shifts 06d6146d-7830-4766-b342-93e31e7fe2d4 (5), 5c4aabce-3e54-4bbb-993e-26a45abcf42d (3), 0e971b76-7234-473b-8bd3-92cb8c97362a (2). Luxowash (c8bb6321): 6 candidates, 1 stampable and not run, 5 skipped in 0a940790-0fa7-446e-a15d-177f356f66a7 (2), 74cb3784-8c41-467d-a46f-e372c0e12de9 (2), 7efeddd4-e06c-45b7-a67e-98d4a1903cd9 (1). Skipped orders left null on purpose for the stale-shift cleanup. Side effect as expected: updated_at set to now() on the 10 stamped rows via trg_orders. Trigger check on real new sales still PENDING. Open question: c8bb6321 is on the real list but an earlier entry calls it the test business on build 1.0.1+2. NOT done: Luxowash 1-order backfill, stale-shift cleanup, app fix, device_id fix |
| Backfill orders.shift_id: Liriko stale shifts (FP-084, FP-128, FP-058) | **PARTIAL** | 2026-11-28 | DONE 2026-11-28: shift_stamp_backfill.sql run on Liriko Karaoke Lounge (fa374e15), since 2026-08-31, max_age_hours null (both shifts are stale on purpose): preview a678aeed 15, a5bb3df4 13; run stamped 28. Checks: 0 stamped orders outside their shift window, 0 null with a cashier, 77 stamped since 2026-08-31 (a5bb3df4 6+13, a678aeed 43+15). Second run: PENDING. Annamart second run: PENDING. Findings: both Liriko shifts are still OPEN since 2026-08-31, summary fields (cash_sales, total_sales, actual_cash_count) are all 0 and filled only at close; a5bb3df4 is Raquel Nobleza (opening_cash 500, last order 2026-11-21, device 37113741), a678aeed is the generic Cashier account (opening_cash 0, last order 2026-11-26, device 24019010); sales totals 145580.40 and 108404.34 are total_amount, not expected cash. Close order: stamp first, then close, so the close screen sees all orders (assumed from the zero summary fields, close_shift_screen not read). Side effect as expected: updated_at set to now() on the 28 rows via trg_orders. Trigger check on real new sales still PENDING. NOT done: closing both Liriko shifts (manager count, who owns the shared drawer, whether Raquel still works there), other stale shifts, Luxowash 1-order backfill and c8bb6321 real/test question, app fix, device_id fix |
| App fix: shift stamping at the sale and device_id (FP-084, FP-128, FP-072) | **PARTIAL** | 2026-11-28 | DONE 2026-11-28: three commits. 7e90949 shift_service.dart: _pushShift drops a null device_id, _shiftToRow takes deviceId, getOpenShift keeps the server device_id (else this device's id) when rebuilding the local row. 77e4b2c shift_provider.dart: resolveShiftIdForSale() looks the shift up again with one retry (300 ms pause), never throws, invalidates the cached provider when it disagrees. 8dc0be8 checkout_service.dart (the sale) and 04d1c93 samgyup_service.dart (the samgyup session) call resolveShiftIdForSale instead of reading the cached currentShiftProvider; a failed lookup still allows the sale (unstamped, trigger fills it online). flutter analyze clean, 225 tests pass (none cover these paths). Code read: every checkout_dialog.dart call goes through CheckoutService.placeOrder, which is the single place that picks the shift; OrderService.placeOrder takes an optional shiftId, only checkout and samgyup pass it. CORRECTION: the offline-lookup theory is mostly refuted, getOpenShift has a fallback query without the device_id filter (lines 249 to 259). Leading suspect for FP-084 is the cached currentShiftProvider (a cached error or null rethrown on every checkout and swallowed at checkout_service line 149, or a shift closed elsewhere that stays cached); still unproven. NOT done: cashier warning when no shift is found (pos_screen.dart), server check that a closed shift keeps device_id from a real device on the new build (c8bb6321 manual test skipped), build rollout (real businesses still on older builds), re-stamping local orders after adoptServerShift (2.C3), extra getOpenShift query per sale not measured on a device |
| Plan: fast-track order and web portal placement | **PLAN (no code change)** | 2026-12-01 | Owner asked to finish quickly and asked whether a customer website (analytics, update, remove, enable, disable) can be built now. Decision recorded in Section 5.1: tasks are grouped into Must do first, Should do next and Can wait; the portal is split into read-only analytics (after the report tasks) and write actions (after the server-side checks). Nothing is dropped from Phases 0-9, only reordered. Time figures in 5.1 are estimates, not measured. Status at this date: nothing in the Must-do group is DONE yet; 1.1, 2.C0, 2.C3 are PARTIAL |
| Check: build 1.0.2+3 on the test business (FP-072, FP-084, FP-128) | **PARTIAL** | 2026-12-01 | Builds: APK (90.8 MB) built from HEAD 4dd6dd7 with the uncommitted lib and windows edits stashed (analyze: 1 warning, unused `_generateUuidV4`; 225 tests pass); version 1.0.2+3 (commit a99fe52). Windows: the first build failed with 'No target FluxPoint' (committed CMake said flutter_application_1, an earlier uncommitted rename to FluxPoint was parked); after restoring that one file the build produced FluxPoint.exe, and the rename is committed as 40fdd21. Test on a test device, business prefix not recorded: 6 orders created 2026-11-30 21:34 to 21:38 UTC all show app_version 1.0.2+3, the same device_id and the same non-null shift_id 0f38b81c. That shift was closed at 21:39 UTC with device_id and app_version 1.0.2+3 filled, so a closed shift keeps device_id from a device on the new build (the check left open in the 2026-11-28 app-fix row passes on the test business). NOT proven: whether the app or the trigger stamped these sales (both give the same result); whether one of the six was an offline sale (not recorded); any real device (none updated yet); the null-with-cashier check on real sales (pending). Finding: a second shift on the same test device, 4b3b3fd3 (opened 2026-11-23 00:03 UTC, app_version null), is still open, and the app attached today's sales to the older shift 0f38b81c, not the newer one (input for 2.C1 and 2.C3). Not in these builds: the uncommitted Samgyup edits (late-guest limit rule, `_serial` wrappers, `reconcilePaidSessions`), `skipSubscriptionCheck` in checkout, the two report files and the unused-function cleanup in `auth_provider.dart`. The late-guest rule changes overtime billing and has no test |
| Decisions D2, D3, D4, D10 (owner) | **DECIDED** | 2026-12-01 | All four take the suggested default in Section 3: D2 one shared sales function with gross, tax, tips and net as separate rows; D3 per-business timezone and cutoff hour (Liriko 5:00 AM, others unchanged); D4 manager PIN plus reason with full reversal of stock, credit and shift totals and an audit row; D10 warn at 16 h, manager force-close with count and reason, never a silent auto-close. Unblocks 3.1, 3.3, 2.B3, 2.B4, 2.C1 and 2.C2. Still open: D1 (tax model), D5 to D9, D11 (needed before 3.8), D12, D13 |
| 2.C1 verified, 2.C2 started (FP-058, FP-032, FP-073, FP-083) | **PARTIAL** | 2026-12-01 | 2.C1 is already built and committed: bc323fe (migration), 87b64a8 (age and stale rules, model fields, local DB v27), bd0d520 and 6d3f3c6 (banner, manager force close with PIN, count and reason, audit row, refresh on resume, kitchen shifts excluded). Migration 20261201100000_shift_force_close.sql is on production (migration list --remote: Local and Remote match). configs_select lets any authenticated user of the business read stale_shift_hours and count_variance_threshold. flutter test: 269 passed. 2.C2 functions parseCashInput, classifyCount, countVariance, varianceNeedsReason written test-first, 17 tests pass. Unused import removed from stale_shift_banner (2fb611c). Found: closeShift does not stamp orders first, it sums orders by shift_id plus null-shift_id orders by cashier and time window; with two open shifts for one cashier the older shift window can tally the newer shift's unstamped orders (input for 2.C3, not fixed here). Credits paid are not filtered by shift or cashier, so expected cash on a long-open shift is inflated (Task 3.1, D2). AuditService.log swallows every error and returns silently if the actor is null. shiftSettingsProvider reads the threshold only when online and uses the defaults (16 h, 5.00) offline. _getShiftById reads local first, then the server, so a manager device can force-close a shift it never stored; its server catch is silent and a failure surfaces only as Shift not found. NOT done: close screen (0.00 default at lines 31 and 52, disabled button, zero confirmation, reason above threshold, currency from business.currency instead of the peso sign, silent catch), force-close dialog zero confirmation and parseCashInput, variance audit row for normal closes, manual device test list. |
| 2.C2 cash count control, 2.C1 verified (FP-073, FP-083, FP-058, FP-032) | **PARTIAL** | 2026-12-01 | 2.C2 committed as f7580f2 (FP-073, FP-083), on top of 2.C1 (6d3f3c6) and the rules in ffd2a73. closeShift now judges the count against the expected cash it stores, before writing: a zero count needs an explicit confirmation, and a variance above count_variance_threshold (default 5.00, per business, own currency) needs a reason; otherwise it throws CountNeedsConfirmation and writes nothing. Close screen: field starts empty, Close stays disabled until parseCashInput returns a number, zero checkbox and reason field appear on demand, preview uses whole-cent math, currency symbol comes from business.currency, silent catch now logged, audit row (shift_close) written for every normal close with expected, counted, variance, reason and zero_confirmed, including variances at or below the threshold. Force-close dialog: parseCashInput, same zero and reason prompts, manager PIN asked once, audit row has variance_reason and zero_confirmed. _getShiftById server catch now logged. flutter analyze: only the known _generateUuidV4 warning. flutter test: 269 passed. NOT verified: no widget or device test run yet. Still open: five hardcoded peso signs in close_shift_screen (receipt view, expenses card, two row widgets); shiftSettingsProvider uses defaults 16 h and 5.00 when offline; AuditService.log still swallows errors; two open shifts for one cashier still tally by time window (2.C3); credits paid not filtered by shift (Task 3.1, D2); 25 stale shifts and the two Liriko shifts (a678aeed, a5bb3df4) still to be closed by a manager through the new dialog. |
| Correction: two shifts on the test device were two cashiers; 2.C3 read (FP-084, FP-128, FP-001) | **PARTIAL** | 2026-12-01 | Correction to the 2026-12-01 build-check row (FP-084, FP-128, 2.C3). Read-only query on the test business: the two shifts seen open on one device are different cashiers, 0f38b81c is Owner (staff 1588f6e5, opened 2026-11-22 23:59 UTC) and 4b3b3fd3 is Raven (staff 93a5c39d, opened 2026-11-23 00:03 UTC), same device_id bf390c47. getOpenShift filters by staff_id, so the app used the right shift for each cashier. The earlier finding that the app attached sales to the older of two shifts for one cashier is withdrawn. Both shifts are now closed (0f38b81c 2026-11-30 21:39 UTC, 4b3b3fd3 2026-11-30 22:28 UTC), both app_version 1.0.2+3. The server has a unique index idx_one_open_shift_per_staff (staff_id, status open), so two open shifts for one cashier cannot exist on the server; the time-window overlap in closeShift is only possible offline before sync. 2.C3 code read: adoptServerShift does not re-stamp orders, samgyup sessions or queued payloads, so sales made on an adopted offline shift keep a deleted shift id; orders.shift_id has no foreign key, so they upload with the orphan id and the trigger does not repair it; order_payments has no shift_id (FP-001). Not done: orphan count in production, queue state names for the getOpenShift item, any 2.C3 code. |
| 2.C3 re-stamp on shift adoption, failed queue row (FP-084, FP-128, FP-062) | **PARTIAL** | 2026-12-01 | 2.C3 items 1 and 2 committed as 3bffe17 (FP-084, FP-128, FP-062). Item 1: _pendingLocalOpenShift now matches sync_queue status pending and failed, so an offline-opened shift whose upsert_shift row failed is still found online. Item 2: adoptServerShift now moves everything stamped with the local shift id to the server shift id inside its existing transaction: orders.shift_id, samgyup_sessions.shift_id, and shift_id inside pending and failed sync_queue payloads (not upsert_shift rows, not payloads with another shift id; a payload that is not JSON is logged and kept). No-op when the ids are equal. New test file shift_adopt_test.dart, 2 tests. Evidence: with local_db_service.dart stashed the re-stamp test fails (expected server-shift, got local-shift), with the fix it passes; full suite 271 passed; analyze only the known _generateUuidV4 warning. Tests were written after the code (my edit order), so item 2 was proven red by stash; item 1 was NOT proven red. Item 3 payments: option (a) by owner decision, no schema change, payment shift derived through order_id; FP-001 settlement after close stays open. Production check: no orders with a shift_id that has no cashier_shifts row. Remaining risks: orders already uploaded with an old local shift id cannot be fixed from the device (none found); _hasPendingSync and getOrderIdsWithPendingQueue still count only pending; rewrite covers top-level shift_id only; not run on a device; nothing pushed. |
| Correction: Liriko shifts a678aeed and a5bb3df4 already closed 2026-11-28 (FP-058, FP-073) | **PARTIAL** | 2026-12-01 | Correction to the 2026-11-28 Liriko rows and the 2026-12-01 Next up (FP-058, FP-073). Read-only queries on 2026-12-01: both Liriko shifts are already CLOSED. a5bb3df4 (Raquel Nobleza, opening cash 500) closed 2026-11-28 05:56 UTC, actual_cash_count 120848.00, cash_sales 120348.00, total_sales 132963.20; a678aeed (Cashier, opening cash 0) closed 2026-11-28 05:57 UTC, actual_cash_count 79086.00, cash_sales 79086.00, total_sales 96188.34. Both app_version 1.0.1+2, so closed through the OLD close screen, not the force-close dialog (nothing pushed, no real device on the new build). force_closed false, closed_by_staff_id null, expected_cash null, no audit_logs rows (old build writes none). Both counts equal opening cash plus cash sales to the cent, which is consistent with the 0.00 default or typed-from-screen pattern of FP-073; whether the drawers were physically counted is unverified. Orders: 58 in a678aeed and 19 in a5bb3df4, last order 2026-11-26 17:14 UTC, matching the 77 stamped by the backfill. No Liriko credit payments since 2026-08-31, so the D2 inflated-expected-cash concern did not apply. The Liriko close step is removed from Next up. Not done: device test, push, rollout. |
| S5b re-run: 18 shifts open over 24 h (FP-058, 2.C1) | **VERIFIED** | 2026-12-01 | Re-run of the S5b query on 2026-12-01 (read-only). 18 shifts are open for more than 24 h (25 on 2026-11-28, 23 in the audit). Per business: wodahs 45ab47eb 3 (c16b7525 2026-04-28, af9a55fe and 9d137fb3 2026-06-07), House of Maki 468803ce 3 (d91d1499 2026-11-11, 0939f959 2026-11-26, 921bc11c 2026-11-28), Luxx Carrus 6d0e4897 2 (ec4211ac 2026-05-05, 5a47cddb 2026-06-16), Luxowash c8bb6321 2 (0601feae 2026-11-25, 010b1ad2 2026-11-28, both app_version 1.0.1+2), Liriko fa374e15 2 (f2051946 2026-08-31, d220be47 2026-11-28 06:16 UTC, 1.0.1+2), and one each: IH! 0029337b fc1dddde 2026-05-31, BZ 15eeb21d 0a8f0050 2026-09-14, ffasfasf 1ee479b6 c2ed4d1a 2026-11-25 (1.0.1+2), LuxeSamG 41b8f2b5 097cde41 2026-11-28, Sofia's Eatery e9640f3b 81acc4e7 2026-06-20, Hikayat Cafe fa68263d 49b9b8e0 2026-10-20. By age: 9 opened April to September, 1 in October, 8 in November; the oldest is c16b7525 at about 5217 h (217 days). The two Liriko shifts closed on 2026-11-28 (a678aeed, a5bb3df4) are not in the list. Liriko still has two other open shifts that the earlier Liriko rows do not mention: f2051946 (staff 590e6f06, open since 2026-08-31, about 92 days, order count not checked) and d220be47 (opened 38 s before Luxowash 010b1ad2 on 2026-11-28, both 1.0.1+2, purpose unknown). Only 4 of the 18 have app_version 1.0.1+2 and none has 1.0.2+3, so no real device is on the new build. Not done: which businesses are real and which are test (wodahs, BZ and ffasfasf look like test names, unconfirmed), order counts per shift, closing anything. |
| Device test: 2.C1 force close and 2.C2 normal close on Blair's Eatery (FP-058, FP-073, FP-083) | **PARTIAL** | 2026-12-01 | Device test on Blair's Eatery (afeeea74), Windows debug run (flutter run) from HEAD dc21180; f7580f2 (2.C2), 6d3f3c6 (2.C1) and 3bffe17 (2.C3 items 1 and 2) are ancestors of HEAD and git status showed no modified files under lib. pubspec still 1.0.2+3, so rows carry the old version and are told apart by audit metadata and timestamps. Test 1, force close (2.C1, 2.C2): stale_shift_hours set to 1, shift 301267df (open since 05:56 UTC, no orders, opening 0) force closed by manager Raven Blair Nobleza (d653b3a6) at 10:30:51 UTC with a count of 20.00 against expected 0.00. Shift row: closed, force_closed true, closed_by_staff_id filled, expected_cash 0.0, actual_cash_count 20.0. Audit: manager_override row plus shift_close row with forced true, variance 20, reason and variance_reason both filled, zero_confirmed false; the 2026-11-30 force-close rows lacked variance_reason and zero_confirmed, so this shows the 2.C2 code ran. The dialog asked for two reasons (general and variance). Test 2, normal close (2.C2): new shift 0069120e (Raven), one cash sale 0fea215f of 100.00 stamped to that shift at 10:34:33 UTC, closed at 10:35:50 UTC with a count of 103.00. Shift row: closed, force_closed false, expected_cash 100.0, actual_cash_count 103.0, cash_sales 100.0. Audit: one shift_close row, forced false, variance 3, zero_confirmed false, variance_reason null, currency PHP, written although the variance is under the 5.00 threshold. The normal close of 4679468f at 05:56 UTC on 2026-12-01 left no audit row, probably an older build (unproven). stale_shift_hours restored to 16, count_variance_threshold 5.00 (checked). Orphan shift_id check returned no rows. NOT confirmed: whether the stale banner appeared on resume or needed a hot restart; close screen prompts at 0 (zero checkbox) and above the threshold (reason field) were not reported, only the final close; offline threshold fallback (16 h, 5.00); 2.C3 offline adoption not run; Android release APK not tested; nothing pushed, no real device on the new build. |

**Known limits of 0.1:** the dump covers the `public` schema only (no `auth` / `storage` schemas, Edge Function code, data, or `cron` rows). Edge Functions or an external scheduler could still call the retention function with the service role; check before closing FP-057.

**Findings from the 0.6 restore drill:** (1) The committed baseline cannot replay on stock Postgres. It needs `pg_cron`, `supabase_vault`, a `supabase_realtime` publication, the `auth` schema and the `anon` / `authenticated` / `service_role` roles. Task 0.5 (staging) must use the Supabase local stack or the `supabase/postgres` image. (2) `supabase db dump --data-only` includes `auth` and `storage` data, so those dump files hold password hashes and tokens and must never be committed. (3) The CLI is project-local: run it as `npx --no-install supabase ...`, and use `--remote` (`--linked` is deprecated).

**Migration notes:** `supabase migration new` stamps the current UTC time, which can sort before a migration that was named by hand. Check the file order and run `npx --no-install supabase db push --dry-run --remote` before every push (without `--remote` the CLI targets the local stack). After any permission migration, confirm the result with `has_function_privilege`: the 1.2 revoke was recorded as applied but changed nothing until it was run directly as `postgres`.

**Working notes:** the repo has other uncommitted edits (checkout, samgyup and reports files). Commit or park them before a task touches the same files, so each fix stays in its own commit. On Windows PowerShell use `Get-ChildItem -Recurse` (not `Select-String -Recurse`) and absolute paths in .NET file calls (`Join-Path (Get-Location).Path ...`), because .NET resolves relative paths against the user profile, not the repo. Paste only the command into PowerShell, never a result table, and one code block at a time: pasting a table gives parse errors, and two blocks pasted together join the last line of one with the first line of the next (both happened on 2026-11-28).

**How we work:** one task at a time. I give a command, you paste the result, I verify, then this file is updated (status, date, evidence) and committed with the fix.

**Auto-log rule:** after every major code or database change, Claude ends the reply with a ready-to-run `scripts\log_progress.ps1` command that carries the evidence. Run it from the repo root: it appends a row to the log above, refreshes *Last updated* and (with `-Next`) *Next up*. `-DryRun` previews the row, `-Commit` commits only this file; without `-Commit`, include this file in the fix commit. Keep this file at `docs\FLUXPOINT_ROADMAP.md` and the script in `scripts\`. If Windows blocks the script as unsigned, run it as `powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\log_progress.ps1 ...`.

---

## 0. How to read this roadmap

### 0.1 Honest limits of the audit (read first)

- Almost every finding is **"Confirmed (code)"**: it was read in source, **not run**. Treat all of them as *partially verified* until a test, query or device check backs them. Items that need a check before you fix them are tagged **VERIFY FIRST**.
- **Section 21 (FP-001 to FP-056, the baseline) is missing** from the audit file. Only the parts mentioned in later sections are tracked here (Appendix B). Restore it from `%TEMP%\fpaudit\*.bak` and re-run the gap check.
- `supabase/migrations/20261118080000_baseline.sql` is **0 bytes** (FP-087). Database objects (RLS, functions, triggers) are known only from the client code and the SQL output you pasted. Fix this first, because every database task below depends on it.
- Hosted Supabase settings (signup, confirmations, `max_rows`, cron jobs) were not verified. Only the local `config.toml` was read.
- Several areas still have **NOT read** ranges (list in Section 18).

### 0.2 Legends

| Tag | Meaning |
|---|---|
| **P-level** | P0 = do first / blocks everything, P1 = money or security risk, P2 = reliability, P3 = quality and polish |
| **Effort** | S = under 1 day, M = 1-3 days, L = 3-7 days, XL = over a week (one developer, rough) |
| **VERIFY FIRST** | Run the listed check before writing code. The finding may have no effect today |
| **FP-nnn** | Finding id in the audit file |
| **OWNER DECISION** | A business decision is needed (Section 3) |

---

## 1. Executive snapshot

### 1.1 Seven themes behind the ~185 findings

1. **The numbers disagree.** Checkout asks for an amount without tax while the stored total includes it (FP-221), the tax rate is labelled percent but used as a fraction (FP-222), and shifts, reports and exports each define "sales" differently (FP-096). Nobody can reconcile a day.
2. **Failures are silent.** A failed report fetch shows zero sales (FP-097), a failed print is invisible (FP-156), a zero-row sync update counts as success (FP-061), a failed admin load looks like "0 businesses" (FP-184), and 90+ `catch (_)` blocks hide the rest (FP-210).
3. **Access control is off everywhere.** The app flag `kEnforceCoreAccess` is `false` (FP-130) and the database function `access_enforced()` is `select false` (FP-005). Suspension and expiry do nothing, while the admin console says they block the business (FP-182).
4. **Offline and sync edge cases can lose or revert work.** Failed queue entries are not protected from refresh (FP-236), stale data cleanup ignores the queue (FP-238), RLS denial stalls the queue forever (FP-140), split payments lose a flag offline (FP-235).
5. **Security is UI-deep.** Open `businesses_insert` (FP-047), platform admins can read staff PIN hashes (FP-012), roles checked in screens but not services or database (FP-121, 125, 126, 133), legacy unsalted PIN hashes (FP-037).
6. **Restaurant operations are fragile.** The kitchen screen never learns the POS link dropped (FP-214), reconnect loops (FP-213), alerts can be lost (FP-153, 242), "Free table" does not free the table (FP-145), no kitchen printer (FP-166).
7. **No safety net.** No crash reporting or logging (FP-210), tests miss every core service (FP-069), two of the tests exercise private copies of the code, the baseline migration is empty (FP-087), and the version never changed from `1.0.0+1` (FP-072).

### 1.2 The ten findings to fix before anything else

| # | Finding | Why it is first | Phase |
|---|---|---|---|
| 1 | FP-087 Empty baseline migration | **DONE 2026-11-25** | 0 |
| 2 | FP-221 / FP-222 Tax missing from amount due, rate percent vs fraction | **VERIFIED 2026-11-28: latent, no live effect today** (all 14 businesses have tax_rate 0; 0 of 1,689 orders ever stored tax). Must be fixed before any business turns tax on; waits for D1 | 2 |
| 3 | FP-057 Retention function deletes 30-day-old orders for every business | Permanent data loss if it is ever run. `cron.job` is empty (checked 2026-11-25), so it is not scheduled through cron; no DB function, repo file or deployed Edge Function name calls it (checked 2026-11-28); the deployed code of the three admin-* functions and any external scheduler are still unread | 3 |
| 4 | FP-097 Failed report fetch shows zero sales | Owner makes decisions on false data | 3 |
| 5 | FP-096 Shift vs report "sales" definitions differ | Daily totals can never reconcile | 3 |
| 6 | FP-058 / FP-073 / FP-083 Stale open shifts and ineffective cash count | 25 shifts open over 24h (2026-11-28 check), zero-count closes with no warning | 2 |
| 7 | FP-114 CSV re-import overwrites stock and cost with defaults | Silent inventory corruption | 2 |
| 8 | FP-047 / FP-049 / FP-052 / FP-012 Open business insert, owner-claim path, anon-callable function, PIN hashes readable by admins | Cheap to close, high risk to leave. **1.2 done (FP-052); 1.1 partial 2026-11-28** (register_business live, open insert policies still true) | 1 |
| 9 | FP-130 / FP-005 / FP-182 Subscription enforcement off and admin console claims otherwise | Revenue leak plus misleading UI. Needs staged rollout, not a flag flip | 6 |
| 10 | FP-106 / FP-107 / FP-108 Tax sheet double-subtracts, export truncates, payroll uses invented numbers | Wrong financial exports leave the building | 3 |

---

## 2. Working rules for every phase

1. **One concern per pull request.** Put the FP ids in the commit message.
2. **Test before fix for money code.** Extract the formula into a pure function, write a failing golden test from a real example, then fix.
3. **Database changes only through migrations** committed to the repo (after Task 0.1). Back up before every production migration. Run on a staging project first.
4. **Never flip enforcement or delete data without a dry run** (Phase 6 and FP-057).
5. **Test business and test devices only** for device tests. No real customer orders.
6. **Server is the authority.** Where an operation spans several tables (void, pay, session start, promo save), move it into one database function / transaction instead of several client calls.
7. **No new silent catch.** Every catch either rethrows, returns an error state the UI shows, or logs through the central logger.
8. **Feature flags for risky behaviour**, remotely switchable so a rollback does not need an app rebuild.
9. **Re-run the reconciliation test** (Task 3.6) after any change to money math.

---

## 3. Decisions needed from you (OWNER DECISION)

Several fixes cannot start until these are decided. Suggested defaults are included so you can answer quickly.

| ID | Decision | Blocks | Suggested default |
|---|---|---|---|
| D1 | **Tax model:** are menu prices tax-inclusive or tax-exclusive? Is the stored rate a percent (12) or fraction (0.12)? | FP-221, 222, 096, 106 | Store as percent in settings, convert in exactly one `TaxCalculator`. Amount due always equals the stored order total. **Still open. Findings 2026-11-28:** the code is tax-exclusive (total = subtotal + tax); the settings field says "%" but the code multiplies by the raw value as a fraction, so typing 12 would charge 12 times the subtotal. If prices are tax-inclusive, tax = total - total / (1 + rate) and the total must not change |
| D2 | **Definition of "sales"** | FP-096, 101, 103, 111 | Shift summary and reports use one shared function. Show gross, tax, tips and net as separate rows so both views can be reconciled. **DECIDED 2026-12-01: this default** |
| D3 | **Business day:** per-business timezone and cutoff hour, used by order numbers, shifts, reports and exports | FP-078, 100, 112 | Configurable per business, not hardcoded. Keep your existing decision: Liriko runs 5:00 AM to 4:59 AM next day, other businesses unchanged. **DECIDED 2026-12-01: this default** |
| D4 | **Refund / correction policy** for paid sales | FP-229, 094, 225-227 | Manager PIN + reason; reverses stock, credit balance and shift totals; leaves an audit row. **DECIDED 2026-12-01: this default** (manager PIN, not owner-only) |
| D5 | **Subscription go-live:** date, grace period, who gets backfilled, manual vs automatic billing | FP-130, 131, 132, 137 | Dry run for 1-2 weeks with warnings, then staged enforcement (Phase 6) |
| D6 | **Payroll, Performance and Cash Flow sheets:** remove or build properly | FP-108, 109 | Remove from the export until real data (rates, positions, hours) exists |
| D7 | **Kitchen alert and printer behaviour** | FP-153, 166, 213, 214, 242 | Keep your current alert rules (POS sounds only when a kitchen device is linked; kitchen device silent when neither device is dedicated; both alert when the kitchen receives an order). Decide whether to add a kitchen ticket printer |
| D8 | **Credit (utang) policy:** limits, write-off, edit/merge, allowed for restaurants? | FP-046, 095 | Per-customer limit setting, manager-only write-off with reason, no credit for restaurant type unless you say so |
| D9 | **Receipt legal format:** "Official Receipt" wording, tax registration data, receipt number on paper | FP-163 | Confirm with your accountant what local rules require before changing wording |
| D10 | **Stale shift policy:** auto-close after N hours? who can force-close another cashier's shift? | FP-058 | Warn at 16h, manager force-close with count and reason, never silent auto-close. **DECIDED 2026-12-01: this default** |
| D11 | **Server retention:** how long to keep orders, what to archive | FP-057 | Never delete without a monthly summary stored first; keep at least 6 months of orders |
| D12 | **Plan catalog source of truth:** code constants or the `subscription_plans` table | FP-189, 142, 133 | One source (the table), read by both the admin console and the POS |
| D13 | **Customer web portal scope** (added 2026-12-01): which analytics a customer may see, and what "update, remove, enable, disable" means (products, promos, staff, orders, or the business itself) | Portal (Phase 9, see Section 5.1) | Read-only analytics first. Writes only for items with server-side role checks (after Task 1.6). Enabling or disabling a business or plan is never a customer action: it stays in the admin console (Phase 6). **Still open:** the owner has not yet said what "enable/disable" refers to |

---

## 4. Evidence to collect first (VERIFY FIRST)

Run these read-only checks (adjust names if a column differs). They decide whether a finding needs urgent work or none at all.

| Check | Settles | If the result is... |
|---|---|---|
| `select jobname, schedule, command from cron.job;` | FP-057 | **Checked 2026-11-25: no rows, not scheduled via cron.** Stays P1; still check Edge Functions and external schedulers |
| Look up the stored tax rate for each business and compare with a real printed receipt | FP-221, 222 | Rates stored as 12 (percent) or tax shown on receipts but not charged: confirms a live money error. **Checked 2026-11-28:** all 14 businesses have rate 0.00; 0 of 1,689 orders stored tax; 128 of 1,217 receipts carry rate 0.12 (3 businesses, 2026-04-22 to 04-28, all with tax_amount 0), from the first week of development (commit `3b151fa` "Broken Payments", 04-27); cause not proven. Latent bug, no stored total was wrong |
| `select left(business_id::text,8), count(*) from orders where is_split_payment and paid_at >= now() - interval '30 days' group by 1;` | FP-235 | Zero: no effect today, lower priority |
| Count orders with `shift_id is null` in the last 30 days, grouped by business and cashier | Shift stamping root cause (FP-084, FP-128, S22/S23) | Root cause is still **not determined** in the audit. Do this before changing shift code |
| List shifts open over 24 hours (S5b query) | FP-058 | Gives the clean-up list for Task 2.C1 |
| Paid orders whose status is cancelled (S25) | FP-079 | Identifies voids/refunds that left money out of shift totals |
| Orders paid on credit that were later voided or cancelled | FP-094 | Gives the list of customers whose debt needs correcting |
| Count businesses with zero profiles (S27) | FP-049 | Zero: owner-claim path is not exploitable today, still close it |
| `select order_id, count(*) from receipts where is_voided = false group by 1 having count(*) > 1;` | FP-241d | Duplicates: add a unique index and fix replay |
| Receipt coverage: paid orders in 30 days with no receipt row | FP-239 | Gap size for reprint design |
| Check hosted Supabase Auth settings (signup, email confirmation, password length), `max_rows`, and list functions after row 20 of the S9 output | FP-064, 107, 116, 052 | Decides how urgent Task 1.1 and export paging are |

**Device tests (test business only):** (1) pay a split order, refresh online, go offline, open the shift summary (FP-235); (2) force a permanent sync failure, then refresh the orders list (FP-236); (3) offline reprint (FP-239); (4) start a Samgyup session on device A and pay on device B before B refreshes (FP-240).

---

## 5. Phase overview

| Phase | Goal | Rough effort | Depends on | Exit criteria |
|---|---|---|---|---|
| 0 | Foundations: schema in git, logging, tests, versioning | 1-2 weeks | none | Fresh `supabase db reset` equals hosted schema; crashes and errors are visible; money tests run in CI |
| 1 | Security hardening (database first) | 1-2 weeks | Phase 0 (task 0.1) | No anonymous/open write paths; admins cannot read PIN hashes; role checks server-side |
| 2 | Money correctness: checkout, split, void, shifts, credits | 3-4 weeks | D1, D4, D10 | Amount due = stored total; one void/refund path; no stale shifts; credit overpayment rejected |
| 3 | Reports, exports and retention you can trust | 2-3 weeks | D2, D3, D6, D11 | Shift, daily report and export reconcile on a fixture; errors never look like zero |
| 4 | Sync and offline reliability, local database health | 2-3 weeks | Phase 0 logging | Failed queue entries visible and protected; indexes in place; no refresh overwrites pending work |
| 5 | Restaurant operations: kitchen, LAN, tables, Samgyup, printing | 3-4 weeks | D7, Phase 4 | Kitchen shows link state truthfully; no lost alerts; print failures visible |
| 6 | Subscription, access and admin console | 2-3 weeks (plus rollout) | D5, D12, Phase 1 | Staged enforcement live with remote flag; payments tied to access |
| 7 | Promos and inventory | 1-2 weeks | Phase 2 | Promo save atomic and validated; imports safe |
| 8 | Performance and code quality | ongoing | Phase 0 tests | Off-main-thread heavy work; large files split; coverage targets met |
| 9 | Product improvements | after stabilisation | all above | Refund module, kitchen printer, real expenses etc. |

Phases 0 and 1 can overlap. Phases 2, 3 and 4 share code (shift tally, order mirror) so run them in order. A single developer should expect roughly **4-5 months** for Phases 0-7; two developers can overlap 2/3 and 4/5.

### 5.1 Fast-track order (adopted 2026-12-01)

**Goal:** finish as quickly as is safe by doing what protects money and data first. This section reorders work; it does not remove any task. Every task not named below stays in its phase table, unscheduled, and the Phase 0-9 exit criteria are unchanged. The old 4-5 month figure above stays as the full-scope estimate. **The week figures below are estimates, not measurements**, and assume one developer handing whole tasks (code, tests and migration together) to a coding session, releasing builds weekly, and the owner decisions made early.

**Do not rush (unchanged from Section 17):** anything that deletes data (FP-057, stale-shift cleanup), anything that turns on enforcement (Phase 6), tax math before D1, and permission migrations (verify each with `has_function_privilege`).

#### Tier 1 - Must do first (estimate 3-4 weeks)

| Task | Why it is in this tier | Status 2026-12-01 | Depends on |
|---|---|---|---|
| 2.C0 / 2.C3 finish | Shift stamping: the database trigger and backfills are live, the app fix is committed but real devices are not on the new build | PARTIAL | Build rollout |
| 1.1 finish | Drop the open `businesses_insert` and `configs_insert` policies | PARTIAL | Real devices on a build that calls `register_business` (checked 2026-11-28: they were not) |
| 2.C1 | 25 shifts open over 24 h; Liriko reports wrong until its two shifts are closed | code committed (6d3f3c6, f7580f2), device test pending | D10 |
| 2.C2 | Cash count has a default of 0.00 and no variance control | code committed (ffd2a73, f7580f2), device test pending | D10 helps |
| 1.4 | Platform admins can read staff PIN hashes | not started | none |
| 1.6 | Role checks are mostly UI-only | not started | none; large (L) |
| 2.B3 | One server-side void that fixes stock, credit, receipt and shift together | not started | D4 for the refund side only |
| 3.1 | One `SalesMath` so shift, report and export agree | not started | D2 |
| 3.2 | A failed report fetch must not show zero | not started | none |
| 3.8 | Make the retention function safe before anything schedules it | not started | D11 |
| 4.1, 4.3 | Failed or lost sync work must be visible and protected from refresh | not started | none |

#### Tier 2 - Should do next (estimate 3-4 weeks)

0.3 observability, 0.4 tests for money code, 2.A1 tax (only after D1; latent today, all rates are 0), 2.D1 to 2.D5 credits, 3.3 business day (after D3), 3.5 export fixes, 2.E1 CSV import safety, and 3.9 the reconciliation test (built together with 3.1, because rule 9 in Section 2 depends on it).

#### Tier 3 - Can wait

Phase 5 (restaurant, kitchen, printing), Phase 8 (performance and file splitting), Phase 9, and most of Phase 7. Phase 6 is scheduled by the subscription go-live decision (D5), not by this order, because it is a revenue and rollout decision rather than a bug fix. The remaining tasks of Phases 0-4 that are not named in Tier 1 or 2 (for example 0.5 beyond what is needed below, 1.3, 1.5, 1.7-1.10, 2.A2, 2.B1, 2.B2, 2.B4-2.B6, 2.C4, 2.C5, 2.D6, 3.4, 3.6, 3.7, 4.2, 4.4-4.10) stay unscheduled and are picked up after Tier 2; move one earlier only if a check shows it is hurting a real business.

#### Owner decisions to make first

D2, D3, D4 and D10 were decided on 2026-12-01 and all four take the suggested default in Section 3. D1 is different: it needs a fact from you (are menu prices tax-inclusive or tax-exclusive), but because every business has tax rate 0 today it blocks only 2.A1, the tax rows of 3.1 and the tax sheet in 3.5, not the rest. D11 is needed before 3.8. D13 is needed before any portal work.

#### First 7 days (in this order)

1. Release the build that has the shift fix (commits 7e90949, 77e4b2c, 8dc0be8, 04d1c93), then re-run the check for orders with `shift_id` null and a cashier on sales after the rollout (expect 0).
2. Line up a manager to give a count for each remaining stale shift (18 open, see the S5b re-run row) so they are ready when the new build is on a real device (D10). The two Liriko shifts (a678aeed, a5bb3df4) were already closed 2026-11-28 and need nothing.
3. D2, D3, D4 and D10 are answered (2026-12-01, suggested defaults). Answer D1 when you can, and D11 before 3.8.
4. Set up staging (Task 0.5), because Tier 1 changes should run there first. Remember the finding from 0.6: staging needs the Supabase local stack or the `supabase/postgres` image, not stock Postgres.
5. Device test 2.C1, 2.C2 and 2.C3 on the test business, then push, roll out the build and close the remaining stale shifts of the real businesses through the force-close dialog (see the S5b re-run row).

#### Customer web portal (analytics plus update, remove, enable, disable)

Not before Tier 1. The portal reads and writes the same database, so it would show the numbers this roadmap says do not yet reconcile (FP-096, 097, 106, 107) and would widen the open security gaps (open insert policies, UI-only roles: FP-121, 133, Task 1.6). Build it in two steps:

| Portal part | Start after | Notes |
|---|---|---|
| Read-only analytics | 1.6, 3.1, 3.2, 3.3 and decisions D2, D3 | The portal must use the same `SalesMath` as the app so both show the same numbers |
| Enable / disable products, promos, staff | 1.6 and, for promos, 7.1 | Writes must be enforced in the database, not by hidden buttons |
| Update / remove orders | 2.B3 and 2.B4 with decision D4 | Voids and refunds must correct stock, credit and shifts together |
| Enable / disable a business or plan | not a customer action | Stays in the admin console (Phase 6) |

What can start now without risk: write down which roles see and change what (D13), build against the staging project (0.5), and make a throwaway read-only prototype on fake staging data to test the layout.

---

## 6. Phase 0 - Foundations (do first)

| Task | What to do | FP | Effort | Done when |
|---|---|---|---|---|
| 0.1 | **DONE 2026-11-25.** **Restore the baseline migration.** Dump the hosted schema (`supabase db dump`, schema `public` plus RLS, functions, triggers, grants), commit it as the baseline, and replay it on a fresh local project. Diff against hosted | 087 | M | Local reset reproduces hosted; policies and functions are in git |
| 0.2 | **DONE 2026-11-25.** **Version and device stamping.** Bump `pubspec.yaml`, add `app_version` and `device_id` to orders and shifts at creation. Show version in Settings | 072 | S | Any order can be traced to a build and a device |
| 0.3 | **Observability.** Add `FlutterError.onError`, `PlatformDispatcher.onError`, `runZonedGuarded`, a central `AppLogger`, a `kDebugMode` guard on `debugPrint` (253 calls), and a crash-reporting service. Replace the 90 `catch (_)` blocks over time, starting with money, sync and print paths | 210 | L | A deliberate test crash and a failed sync both appear in a dashboard |
| 0.4 | **Make the tests test the app.** Rewrite `shift_tally_test` and `credit_fifo_test` to import production code (2 of 14 test files only test private copies). Extract pure functions for tax, totals, shift tally, FIFO credit and add tests for ShiftService, CheckoutService, OrderService, SyncQueueService, LanServerService. Add CI running `flutter analyze` and `flutter test` | 069, 143 | L | Money-math coverage exists and runs on every push |
| 0.5 | **Staging.** A separate Supabase project with the restored schema, a test business and test devices, plus a seed script | - | M | Migrations and enforcement experiments run on staging first |
| 0.6 | **PARTIAL 2026-11-25 (restore drill passed; free plan has no provider backups; stopgap daily dump scheduled, first scheduled run still to be confirmed).** **Backups.** Confirm database backups and a restore drill before any destructive migration | 057 | S | A restore was done at least once |

---

## 7. Phase 1 - Security hardening (database first, low UI risk)

| Task | What to do | FP | Effort |
|---|---|---|---|
| 1.1 | **PARTIAL 2026-11-28 (register_business live and called by the app since commit `8953bd6`; `businesses_insert` and `configs_insert` still WITH CHECK true; hosted Auth settings unchecked; plan still client-chosen; no rate limit).** **Close open registration paths.** Replace `businesses_insert` and `configs_insert` `WITH CHECK (true)` with a registration RPC that forces the default plan/trial server-side (no client-chosen `pro`), validates input and is rate limited. Check hosted Auth settings: turn on email confirmation, raise minimum password length above 6, review `verify_jwt` on Edge Functions | 047, 064, 131 | M |
| 1.2 | **DONE 2026-11-25 (next_order_number and decrement_stock revoked; search_path pinned on add_credit, apply_credit_payment, apply_stock_change; all 45 functions reviewed. Carried forward: is_platform_admin(NULL) to 1.4, ownership checks to 1.6, about 15 invoker functions without search_path).** **Revoke or fix risky functions.** `next_order_number` is unused: revoke `EXECUTE` from `anon` and `authenticated` or drop it. Set `search_path` on `add_credit`, `apply_credit_payment`, `apply_stock_change`, `increment_shift_expenses`. Add an internal business ownership check to each. Review functions after row 20 of the S9 output | 052, 082 | M |
| 1.3 | **Owner-claim path.** Tighten the `profiles_insert` policy so a logged-in user cannot claim owner on any unclaimed business by UUID (require an invite token or move into a registration RPC) | 049 | M |
| 1.4 | **Admin read scope.** Platform-admin policies must not expose `pin_hash` and `pin_salt` (column grants or a view without them). Pass an explicit `required_role` from every admin Edge Function. Define viewer / support / superadmin and use them | 012, 077, 039, 138 | M |
| 1.5 | **PIN hardening.** Upgrade the 5 legacy SHA-256 hashes (rehash on next successful login or force reset), trim consistently, use constant-time compare, correct the misleading PBKDF2 comment. Enforce PIN uniqueness per business or require selecting the staff member first | 037, 059, 068 | M |
| 1.6 | **Server-side role enforcement** for stock adjustments, product writes, plan limits (staff, promos, tables, rooms) via RLS or RPC checks, not only hidden buttons | 121, 133 | L |
| 1.7 | **Config and secrets.** Inspect `assets/.env` (shipped inside every APK/Windows bundle). Only the public URL and anon key belong there. Rotate the LAN key per pairing and review its bind address | 206, 066 | S |
| 1.8 | **Business type and settings lock.** Prevent changing `business_type` after setup (trigger). Move credit restriction for restaurants from UI-only to database or route check. Decide currency/timezone edit rules | 063, 046 | S |
| 1.9 | **Edge function hygiene.** Remove or retire the old `admin-change-plan` proof of concept, bound `trial_ends_at`, make `reason` required for access-changing actions | 144, 139, 191 | S |
| 1.10 | **Session handling.** Make `claimSession` retry and surface errors so a device is not kicked by an older claim | 060 | S |

---

## 8. Phase 2 - Money correctness

### Track A - Tax and totals

| Task | What to do | FP | Effort |
|---|---|---|---|
| 2.A1 | **Latent, VERIFIED 2026-11-28 (all tax_rate 0, no order ever stored tax); waits for D1.** Create one `TaxCalculator` (decided in D1). Make the amount due shown at checkout equal the stored order total. Correct the percent/fraction mismatch and migrate stored rates safely. Add a pre-payment assertion `amountDue == order.total_amount` and golden tests from real receipts. Also validate the settings field (its label says % but the code uses the raw value as a fraction) | 221, 222, 029 | M |
| 2.A2 | **Stock and discount rules.** Block first add of zero-stock tracked items and show a message when capped; apply the role discount cap to fixed amounts as well as percentages; honour the "Allow discounts" setting at checkout | 065, 228 | S |

### Track B - Split bills, void and refund

| Task | What to do | FP | Effort |
|---|---|---|---|
| 2.B1 | **One split-bill implementation.** Delete the private `SplitsNotifier` copy in `split_bill_dialog.dart` or switch to the tested one. After paying one split, restore only the remaining cart (not the full original with discount and tip) | 223, 224 | M |
| 2.B2 | **Persist `is_split_payment` locally** in `upsertOrders` and `_orderFromRow`. Define one meaning of `amount_tendered` for single and split payments and document it | 235, 233 | S |
| 2.B3 | **Server-authoritative void.** One database function that, in a single transaction, checks the real paid/cancelled status, writes void rows with the correct amount, restores stock only for rows actually removed, reverses any credit, marks the receipt voided and updates shift totals. Make a repeat void a no-op. Keep original order notes (store the void reason in its own column) | 225, 226, 227, 232, 094 | L |
| 2.B4 | **Refund / correction flow** for paid sales (decision D4): manager PIN, reason, audit entry, effects on stock, credit, shift and receipt | 229 | L |
| 2.B5 | **Atomic place-and-pay.** Create-then-pay is two steps with no recovery. Move to one RPC, or add a recovery marker and a "resume payment" path. Remove the duplicate completed-status write | 230, 234 | M |
| 2.B6 | **Stock check on unknown stock.** Treat unknown stock as a warning, not a pass; record clamped deductions visibly | 231, 081 | S |

### Track C - Shifts and cash

| Task | What to do | FP | Effort |
|---|---|---|---|
| 2.C0 | **VERIFY FIRST.** Run the S22/S23 queries to determine why orders get `shift_id = null` (the audit marks this root cause as undetermined). Do not rewrite shift stamping until this is known | 084, 128, 086 | S |
| 2.C1 | **Stale shifts.** Clean up the 25 shifts open over 24 hours. Add a warning at a configurable age, and let a manager close another staff member's shift with a count and reason (D10) | 058, 032 | M |
| 2.C2 | **Cash count control.** Require an explicit count (no default `0.00`), confirm when the count is zero or far from expected, require a reason above a variance threshold | 073, 083 | S |
| 2.C3 | **Shift stamping.** Fix `getOpenShift` so an offline-opened shift with a non-`pending` queue state is still found; after `adoptServerShift` re-stamp local orders; stamp sessions and payments consistently | 084, 062, 128, 001 | M |
| 2.C4 | **Shift totals from one place.** Compute totals server-side with an RPC; the local tally becomes a labelled fallback. Include paid-but-cancelled orders explicitly (FP-079) | 085, 079 | L |
| 2.C5 | **Expenses.** Make `increment_shift_expenses` idempotent (request id), reject negative values and closed shifts, and surface client failure | 013, 014 | S |

### Track D - Credits (utang)

| Task | What to do | FP | Effort |
|---|---|---|---|
| 2.D1 | **Server rejects overpayment.** `apply_credit_payment` raises when the amount exceeds what is owed; the dialog checks fresh data | 074, 091 | S |
| 2.D2 | **Local credit payments atomic and FIFO.** One transaction for the payment row and balance; local settlement of older credits | 090 | M |
| 2.D3 | **One source of truth** for customer balance and transactions while items are pending or failed (count `failed` entries too) | 088, 089 | M |
| 2.D4 | **Customer identity.** Normalise phone numbers (+63 / 09 / spaces), add a unique key, stop swallowing lookup errors | 092 | M |
| 2.D5 | **Order and debt written together** (same transaction/RPC) so debt equals the order's credit leg including tax and discount | 093 | M |
| 2.D6 | **Write-off, edit and merge** with manager role and audit; optional credit limit (D8) | 095 | M |

### Track E - Stop silent data overwrite (inventory import)

| Task | What to do | FP | Effort |
|---|---|---|---|
| 2.E1 | **CSV import safety.** A missing column must mean "leave unchanged", not 0 / true. Add a preview showing counts of new vs overwritten products and require confirmation | 114 | M |

---

## 9. Phase 3 - Reports, exports and retention

| Task | What to do | FP | Effort |
|---|---|---|---|
| 3.1 | **One `SalesMath` module** (decision D2) used by the shift summary, daily report, shift report, product report and export. Define gross, net, tax, tips, credit given and credit collected once. Decide cash vs accrual for credit and use the same basis for revenue and cost | 096, 101, 103, 104, 111 | L |
| 3.2 | **Errors never look like zero.** Reports expose an error / stale state with a banner and a retry; offline reports state which days are missing; online totals warn when local pending or failed sales exist | 097, 098, 099 | M |
| 3.3 | **Business day boundaries.** Use per-business timezone and cutoff hour (D3, including the configurable 5:00 AM cutoff for Liriko) in order numbering, reports, exports and hour charts. Use the same exclusive-end convention everywhere | 078, 100, 112 | L |
| 3.4 | **Cost data gaps.** Flag items without cost instead of treating cost as zero; reconcile product vs report gross profit | 102, 103 | S |
| 3.5 | **Excel export fixes.** Correct the Tax Report formulas (do not subtract tax twice or mislabel net revenue); page the export query so more than 1000 orders are never cut; give every sheet the same period; show real payment structure (split, credit) per order; show plan-blocked vs failed export messages | 106, 107, 109, 111, 113 | L |
| 3.6 | **Payroll / Performance / Cash Flow.** Remove these sheets until real rates, positions and hours exist (D6). If kept, add a settings-driven rate and real clock-in hours | 108 | M |
| 3.7 | **Expenses and suppliers.** The tables `expenses` and `supplier_purchases` do not exist. Either create them with a migration and finish the feature, or remove the code paths and sheets. Also resolve `refill_requests` vs `samgyup_refills` and the unused `web_orders` | 075, 110, 070, 076 | M |
| 3.8 | **Retention.** The `cron.job` check is done (empty, 2026-11-25) and the caller search is done (none found, 2026-11-28). Fix `summarize_and_cleanup()`: respect `is_business_live()`, upsert (not `DO NOTHING`) daily stats, store the summary before deleting, align the horizon with `cleanup_old_data`, and make reports warn when a range goes beyond retained data | 057 | M |
| 3.9 | **Reconciliation test.** Build a fixture day (cash, split, credit, tax, discount, void) and assert: shift totals = daily report = export = receipts, with the known differences explained explicitly | all above | M |

---

## 10. Phase 4 - Sync, offline and local database health

| Task | What to do | FP | Effort |
|---|---|---|---|
| 4.1 | **Queue correctness.** A guarded update matching zero rows must record an outcome, not "success". Separate error codes: `42501` is not always "subscription lapsed". Classify permanent vs transient errors, back off, and give up with a visible status instead of retrying forever | 061, 140 | M |
| 4.2 | **Queue visibility.** A "Sync center" showing pending and failed entries per order with retry / resolve actions, visible to the cashier and manager. Show failed payments on the order | 236, 055 | L |
| 4.3 | **Protect local work from refresh.** `upsertOrders`, `upsertProducts` and `deactivateMissingProducts` must treat both `pending` and `failed` queue entries as protected | 236, 117, 122, 089 | M |
| 4.4 | **Guard local writes.** Add `paid_at IS NULL` and cancelled checks to the low-level payment writes. `clearStaleData` must skip orders that still have queue entries and also clean payments and receipts | 237, 238, 080 | M |
| 4.5 | **Stock edits.** Send absolute targets or server-side compare-and-set for "set stock to N"; surface clamps; record the PIN-selected staff member (not the shared login) in `performed_by` | 118, 119, 120 | M |
| 4.6 | **Time.** Use `server_now` for `paid_at`, receipt numbers and trial checks when online; keep the device clock as a labelled offline fallback | 141, 241, 169 | M |
| 4.7 | **Order and receipt numbering.** Decide how the temporary offline number maps to the final one (a receipt printed offline should not change). Make the receipt queue key independent of print-time date; add a unique index on live receipts per order | 071, 169, 241 | M |
| 4.8 | **Local database performance.** Add indexes (the audit found only five), replace the N+1 order reads with a join and a date/limit, enable WAL and `busy_timeout` on Android, fix `reports_cache` primary key (date + business) | 195, 196, 207, 209 | L |
| 4.9 | **Local pruning cadence.** Run pruning on resume and daily, not only at app start; cap concurrency on `flushQueue` after long outages | 197, 208 | S |
| 4.10 | **Offline reprint.** Build the reprint from the local order when the receipt row or network is missing; show the correct reason instead of "No receipt found" | 158, 239 | M |

---

## 11. Phase 5 - Restaurant operations

### Kitchen and LAN

| Task | What to do | FP | Effort |
|---|---|---|---|
| 5.1 | **Truthful connection state.** Add heartbeat/ping on the LAN WebSocket and a real `disconnected` state shown on the kitchen screen. Fix the reconnect loop in normal use, store the old subscription handle, cancel EventBus subscriptions on stop | 213, 214, 198, 199, 200 | L |
| 5.2 | **Efficient updates.** Debounce full re-fetches and add an ordering guard; surface parse failures instead of freezing the list | 201, 217 | M |
| 5.3 | **Status queue.** Restore pending entries on startup, tag each update with a sequence so a stale update cannot overwrite a newer one, classify HTTP results, stop retrying forever, refuse to connect with an empty business id | 215, 216, 218, 219 | L |
| 5.4 | **Endpoint hardening.** Allow-list the statuses the LAN `PATCH /orders/<id>/status` endpoint accepts and apply the same checks as the round endpoint; consider per-device keys | 152, 066 | M |
| 5.5 | **Alert engine.** Mark a round "seen" only after the sound plays or a visible unacknowledged indicator is raised; add a banner for tickets older than a threshold; keep the existing alert rules from D7. Use per-round (not per-order) ticket age; start `resetSession` on resume | 153, 242, 154 | M |
| 5.6 | **Kitchen smaller items.** Round status ordering guard; snapshot `send_to_kitchen` at order time; review the 10-second poll join | 150, 151, 155 | S |

### Tables and Samgyup

| Task | What to do | FP | Effort |
|---|---|---|---|
| 5.7 | **Tables.** "Free table" must work with occupancy computed from open orders (or clearly refuse and explain); online views must overlay orders that exist only on this device; handle more than one open order; enforce table/room limits in the live UI and database; report failed layout saves. Keep your decisions: only owners/managers can hide or delete a table, the action reads "Hide Table", failures are visible, prefer soft delete (`is_active = false`) | 145-149 | L |
| 5.8 | **Samgyup sessions.** Make start-session + order one transaction with a recoverable rollback; enforce refill limits server-side; add role checks for pause/resume/extend and verify the approver for waived overtime server-side; run `reconcilePaidSessions` on resume; base the payment gate on synced state | 123, 124, 125, 126, 129, 240 | L |
| 5.9 | **Samgyup time.** Document and bound the offline clock fallback | 127 | S |

### Printing and hardware

| Task | What to do | FP | Effort |
|---|---|---|---|
| 5.10 | **Print status.** Return a print result from checkout and show a retry banner when the receipt or drawer kick fails. Show the real discovery/permission error instead of "no printers" | 156, 165 | M |
| 5.11 | **Paper width.** Make the 58/80 mm setting actually change layout and fix the contradictory label/default | 157 | S |
| 5.12 | **Printer selection.** Compare the connected Bluetooth address with the selected printer before sending; verify "sent" vs printed where the plugin allows; run the Windows RAW path off the UI isolate | 164, 170 | M |
| 5.13 | **Receipt content.** Print variant names, receipt number, table and the business name (not the signed-in person's name); guard long reference numbers (`RangeError`); handle non-ASCII characters through a code page or transliteration; confirm legal wording (D9) | 159, 160, 161, 162, 163 | M |
| 5.14 | **Shift report printing.** Print once, not on every rebuild | 167 | S |
| 5.15 | **Cleanup.** Remove dead printer keys and unused status code; add tests for receipt layout | 168 | S |

---

## 12. Phase 6 - Subscription, access and admin console

Because enforcement is off at both app and database level, switching it on is the most dangerous change in this roadmap. Do it in stages.

### 6.A Staged enforcement plan

1. **Prerequisites** (the flag's own comment lists four): migration applied, no client-side trial dates, every business backfilled via the admin Change Plan dialog, `hasCoreAccess` spot-checked on real rows. Also fix the support screen placeholder (`YOUR_PAGE_NAME`, and the Call button hidden by the wrong condition), unify the two lockout paths and the dead records button, and fix the `server_now` fallback to the device clock. (FP-132, 135, 136, 141)
2. **Tests first.** Cover the compile-time flag, router, all five lockout sites, offline grace and boundary timer, which the current tests skip. (FP-143)
3. **Dry-run mode.** Compute "would be locked" per business and show it in the admin console. Warn affected businesses in-app for 1-2 weeks. (D5)
4. **Make the switch remote.** Replace the compile-time constant with a server-driven flag (and the matching `access_enforced()` value) so rollback needs no rebuild. (FP-130, 005)
5. **Staged go-live.** Test business, then one willing business, then all. Keep a documented manual override.
6. **Offline grace.** Review the 7-day grace and its dependence on clock data. (FP-134)

### 6.B Admin console and billing

| Task | What to do | FP | Effort |
|---|---|---|---|
| 6.1 | **Tie payments to access.** `admin-record-payment` and plan change should be one atomic action with an idempotency key; amount and duration come from the plan catalog; allow correcting or cancelling a payment | 137, 186, 187 | L |
| 6.2 | **Plan catalog.** One source of truth (D12): either the POS reads `subscription_plans`, or the Plans screen becomes read-only. Remove hard-coded prices from two screens and respect the store-build switch | 189, 142, 131 | M |
| 6.3 | **Admin RBAC in the UI.** Load the admin's role, hide or disable write actions the role cannot perform, and show the real role | 183, 138 | M |
| 6.4 | **Errors are not zeros.** Admin read providers return an error state (and show it) instead of `DashboardKpis.empty`; fix the false "restricted" message and remove the decoy action | 184, 190 | M |
| 6.5 | **Dashboard accuracy.** Correct "Active Subscriptions" and other mislabelled counts; add filters for expired/overdue subscriptions; fix trial Extend date picker for already-ended trials | 185, 192, 188 | M |
| 6.6 | **Truthful admin copy.** Suspend/Reactivate wording must match what is enforced. Require a reason for every access-changing action | 182, 191 | S |
| 6.7 | **Logs and system checks.** Distinct activity-log filters, show admin names, add Edge Function, scheduled job and backup checks to the System page | 193, 194 | M |

---

## 13. Phase 7 - Promos and inventory

| Task | What to do | FP | Effort |
|---|---|---|---|
| 7.1 | **Atomic promo save** via one RPC (header + items) so a half-saved promo cannot be sold | 172 | M |
| 7.2 | **Promo validation.** Inclusive end date (end of day), range-check the "get" percent (no silent 100), re-validate promo state at checkout | 171, 173, 174 | M |
| 7.3 | **Promo lifecycle.** Block removing a product used by any promo (active or inactive); show offline/failed states; add promo changes to the audit log; remove the `checkPromoStock` stub; settle stacking rules for discounts | 175, 176, 177, 180, 181 | M |
| 7.4 | **Promo and recipe reporting.** Verify reports against the promo row layout (header + component rows); decide behaviour when a recipe cannot be loaded | 178, 179 | M |
| 7.5 | **Import hardening.** Make the import transactional or return per-row results; page the existing-product read so large catalogues do not create duplicates; match inactive products deliberately | 115, 116 | M |

---

## 14. Phase 8 - Performance and code quality

| Task | What to do | FP | Effort |
|---|---|---|---|
| 8.1 | **Move heavy work off the UI isolate** (image decode/resize/encode, large JSON, report building) using `compute` / `Isolate.run` | 203 | M |
| 8.2 | **Reduce polling.** Staff session check every 5 s, connectivity every 15 s, kitchen poll every 10 s: consolidate or switch to realtime where possible | 202, 155 | M |
| 8.3 | **Scoped rebuilds.** Stop rebuilding the 1247-line Samgyup sheet every second; scope timers to small widgets | 204 | S |
| 8.4 | **Startup.** Parallelise independent init steps, show a splash/error screen instead of exceptions on missing config | 205 | M |
| 8.5 | **Report queries.** Select only needed columns and page; avoid re-fetching all orders every minute for "today" | 105 | S |
| 8.6 | **Resume workaround.** Replace the forced-frame hack with the documented fix for the black surface | 212 | S |
| 8.7 | **Split the 8 files over 1,400 lines** (`local_db_service`, `checkout_dialog`, `daily_tab`, `order_provider`, `orders_screen`, `add_product_dialog`, `close_shift_screen`, `pos_screen`); tighten lints; delete dead code | 211, 168 | XL (incremental) |
| 8.8 | **Test targets.** Coverage goals for money, sync and access code; add integration tests on the offline queue | 069, 211 | ongoing |

---

## 15. Phase 9 - Product improvements (after stabilisation)

- **Refund and exchange module** with manager approval and audit (if not already done in Task 2.B4).
- **Kitchen ticket printer** and a second printer profile (FP-166).
- **Real expenses and supplier purchases** feature (FP-075), replacing the removed sheets.
- **Payroll and staff performance** built on real data (FP-108), if you want it.
- **Sync center and device status** screens: pending/failed work, last successful sync, kitchen link health (FP-214).
- **Staff attribution everywhere:** payments, stock changes and voids tagged with the PIN-selected staff member, not the shared login (FP-001, 120).
- **Plan catalog admin tooling** driving both console and POS (FP-189).
- **Audit trail coverage** for promos, prices, discounts and settings changes (FP-180).
- **Per-business timezone and business-day settings screen** (D3).
- **Credit management:** limits, write-offs, merge, statements (FP-095).
- **Customer web portal** (added 2026-12-01): read-only analytics first, then limited write actions. Prerequisites and order are in Section 5.1; scope is open decision D13.

---

## 16. Rollout and regression checklist

### 16.1 Rollout pattern

1. Branch, tests green in CI.
2. Staging project and test devices, run the regression checklist.
3. One real business (volunteer, with a rollback path), watch crash and sync dashboards for a few days.
4. Everyone else. Keep the previous APK and Windows build available.
5. Database migrations: backup, apply on staging, apply on production in a quiet window, verify with queries.

### 16.2 Scenarios to re-test after every phase

1. Cash sale online, with and without tax and discount: amount due = total = receipt = report.
2. Split payment (cash + e-wallet), refresh, go offline, close shift.
3. Credit (utang) sale, partial payment, overpayment attempt, void of a credit order.
4. Offline sale on two devices, reconnect, confirm no duplicates and correct numbers.
5. Open a shift offline, reconnect, confirm orders keep the right `shift_id`.
6. Close a shift with a zero and with a large variance count.
7. Void an unpaid order (twice), void an item, confirm stock restored once.
8. Dine-in order to kitchen: alert sound rules, ticket age, status change, link drop and recovery.
9. Free / hide a table, table with multiple open orders.
10. Samgyup session: start, pause, extend, overtime, pay on a second device.
11. Print receipt with printer off, wrong printer selected, long reference number, accented product name.
12. Promo: create, edit while in cart, expire at end date.
13. CSV import of a partial file.
14. Report and Excel export over a range with more than 1,000 orders and across midnight / the Liriko cutoff.
15. Expired and suspended business: dry-run list, banner, then enforcement on staging.

---

## 17. Risks and "do not do" list

- **Do not flip `kEnforceCoreAccess` or `access_enforced()` early.** It can lock out paying customers. Follow Section 12.A.
- **Do not change tax math without checking stored rates and real receipts** (decision D1). A "fix" applied to data that is already right would double-tax.
- **Do not run `summarize_and_cleanup()` or schedule it** until Task 3.8 is done.
- **Do not delete or rewrite old shifts, orders or credit rows by hand** without a backup and a list reviewed by the owner.
- **Do not mark a finding "fixed" without a test or a device check.** Most are still code-read leads.
- **Do not trust audit line numbers** if the code has moved since commit `05c0583`.

---

## 18. Open audit gaps (finish when convenient)

These are not blockers for Phases 0-2 but they limit confidence:

- Restore Section 21 (FP-001 to FP-056), then check duplicates against this roadmap.
- NOT-read ranges named in the audit: `samgyup_service.dart` ~1-835 and the Samgyup repository and sync; `checkout_dialog.dart` ~430-1660 and ~1840-2461; `split_bill_dialog.dart` ~420-950; `kitchen_screen.dart` ~135-255 and ~420-625; the receipt views; `kitchen_alert_service.dart` ~1-255; `sync_queue_service.dart` ~200-1066 beyond what was read; the rest of `main.dart`.
- Hosted settings: Auth, `max_rows`, cron jobs, remaining database functions after row 20.
- The final report (`docs/FLUXPOINT_FULL_AUDIT_REPORT.md`) has not been written yet; this roadmap can feed its Remediation Roadmap section.

---

## Appendix A - Traceability: every itemised finding to a roadmap phase

Severity and evidence are copied from the audit. *Verify first* marks leads, hypotheses and items whose effect depends on data or hosted settings that were not seen. Titles are the first sentence of each audit entry; read the audit for the full text.

| FP | Severity | Evidence | Finding (short) | Phase | Verify first |
|---|---|---|---|---|---|
| FP-057 | High if scheduled | Confirmed (code) | summarize_and_cleanup() deletes ALL completed and cancelled orders and their order_items older than 30 days for every business, with no... | 3 Reports | yes |
| FP-058 | High | Confirmed (query) | 23 shifts are open for more than 24 hours across 12 businesses (S5b) | 2 Money |  |
| FP-059 | Medium | Confirmed (code) | PIN-only identification | 1 Security |  |
| FP-060 | Medium | Confirmed (code), runtime unverified | Staff session self-kick | 1 Security | yes |
| FP-061 | Medium | Confirmed (code) | _updateOrderExpectingRow treats a guarded update that matched zero rows as success and only prints a debug line (sync_queue_service.dart:903-923) | 4 Sync/DB |  |
| FP-062 | Medium | Confirmed (code), not observed | adoptServerShift deletes the local open shift and inserts the server row but never re-stamps orders.shift_id from the local id... | 2 Money | yes |
| FP-063 | Medium | Risk | businesses.business_type is writable by any business session (S8a) and the '/business-type' route is always accessible (app_router.dart:117) | 1 Security | yes |
| FP-064 | Medium | Confirmed (config), hosted settings unveri... | supabase/config.toml has enable_signup = true, enable_confirmations = false (lines 232 and 271), minimum_password_length = 6, jwt_expiry = 3600 | 1 Security | yes |
| FP-065 | Low | Confirmed (code) | cart_provider.addProduct checks the stock cap only when the item is already in the cart; a first add of a tracked item with zero stock is not... | 2 Money |  |
| FP-066 | Low-Medium | Risk | The LAN server starts on every POS device at boot, whatever the plan or business type (main.dart:163-170) | 1 Security | yes |
| FP-067 | Low | Confirmed | Test hygiene (see FP-069) | 0 Foundations |  |
| FP-068 | Low | Confirmed | Misleading and inconsistent code comments: staff.dart:146 says PBKDF2; main.dart comment "FIX 1" describes behaviour that is now absent (no... | 0 Foundations |  |
| FP-069 | Medium | Confirmed (grep) | Test coverage: no test file references ShiftService, CheckoutService, OrderService, SyncQueueService or LanServerService | 0 Foundations |  |
| FP-070 | Low | To verify | The client queries refill_requests, payments and expenses, while the server triggers reference samgyup_refills; cash expenses also live in... | 3 Reports | yes |
| FP-071 | Medium | Risk | The local order number is replaced by the server number after sync (_replayInsertOrder calls updateOrderNumber) | 4 Sync/DB | yes |
| FP-072 | Medium | Confirmed | pubspec.yaml:5 `version: 1.0.0+1` has not been bumped, and orders carry no app-version or device column, so an order cannot be tied to the build... | 0 Foundations |  |
| FP-073 | Medium-High | Confirmed (data), cause unverified | Cash-count control looks ineffective: 12 of 12 closed shifts at 9387d6fc have zero variance, and two shifts at 468803ce closed with a count of 0.0... | 2 Money | yes |
| FP-074 | Medium | Confirmed (code) | apply_credit_payment stores the payment row with the full p_amount but applies only what open credits can absorb (v_total) and silently ignores... | 2 Money |  |
| FP-075 | Medium | Confirmed (query) | The client calls tables that do not exist in public: `expenses` and `supplier_purchases` (S17 shows exists_in_public = false) | 3 Reports |  |
| FP-076 | Low | Confirmed (query) | Duplicate or obsolete server objects: refill_requests (used by the client) and samgyup_refills (has triggers and an FK to orders) both exist;... | 8 Perf/Quality |  |
| FP-077 | - | - | Same as FP-012: admins can read other tenants' staff rows incl. PIN hashes | 1 Security |  |
| FP-078 | Low-Medium | Confirmed (code) | assign_order_number hardcodes 'Asia/Manila' for the order date and counter (S16b) and ignores businesses.timezone and business_day_cutoff_hour | 3 Reports |  |
| FP-079 | Medium | Confirmed (data) | 2 orders in 468803ce are paid_at set AND status cancelled in the last 30 days (S21) | 2 Money |  |
| FP-080 | Low-Medium | Confirmed (code) | clearStaleData deletes local orders and order_items older than 30 days where is_offline = 0 at every POS boot, compares created_at as ISO strings... | 4 Sync/DB |  |
| FP-081 | Low-Medium | Confirmed (code) | apply_stock_change clamps stock at zero (greatest(0, before + delta)) and logs the clamped delta, so an oversell is hidden, and it does not verify... | 4 Sync/DB |  |
| FP-082 | Low | Confirmed (code) | The invoker RPCs add_credit, apply_credit_payment, apply_stock_change and increment_shift_expenses are executable by authenticated and carry... | 1 Security |  |
| FP-083 | Medium | Confirmed (code) | A shift can be closed with a zero count and no confirmation | 2 Money |  |
| FP-085 | Medium | Confirmed (code) | Shift totals depend on which device computes them | 2 Money |  |
| FP-086 | Low-Medium | Hypothesis | The owner shifts ab73afaf and e4558e70 (468803ce) show total_sales 0 while the owner's 17 orders are unstamped (23.1) | 2 Money | yes |
| FP-087 | Medium-High | Confirmed (file), impact unverified | supabase/migrations/20261118080000_baseline.sql is 0 bytes in the zip (its size in the zip listing is 0) | 0 Foundations | yes |
| FP-088 | Medium | Confirmed (code) | Inconsistent source of truth in the credit UI. getCustomers returns the local balances when the queue has pending items (credit_service.dart... | 2 Money |  |
| FP-089 | Medium | Confirmed (code), runtime unverified | getCustomers decides "unsynced work exists" with _db.pendingQueueCount(), which counts only status 'pending' (see 23.1,... | 2 Money | yes |
| FP-090 | Medium | Confirmed (code) | recordPayment local path is not atomic and not FIFO. It inserts the payment row and then lowers the balance with two separate _write calls... | 2 Money |  |
| FP-091 | Medium | Confirmed (code) | The overpayment check uses only the cached balance | 2 Money |  |
| FP-092 | Medium | Confirmed (code) | Customer identity is the raw phone string | 2 Money |  |
| FP-093 | Medium | Confirmed (code), amounts unverified | The utang amount is taken from the dialog's subtotal and recorded in a second step after the order is already stored as paid with method credit... | 2 Money | yes |
| FP-094 | Medium-High | Confirmed (grep) | Voiding or cancelling an order that was paid on credit does not reduce the customer's debt | 2 Money |  |
| FP-095 | Low | Confirmed (code) | There is no credit limit, no customer edit or merge, and no write-off in the service | 2 Money |  |
| FP-096 | High | Confirmed (code) | Reports and shifts define "sales" differently, so they cannot be reconciled | 3 Reports |  |
| FP-097 | High | Confirmed (code) | A failed fetch looks like a day with no sales | 3 Reports |  |
| FP-098 | Medium-High | Confirmed (code) | Offline reports are partial and unlabelled by completeness | 3 Reports |  |
| FP-099 | Medium | Confirmed (code) | Online reports read only Supabase | 3 Reports |  |
| FP-100 | Medium | Confirmed (code) | Report day boundary is the device's local midnight | 3 Reports |  |
| FP-101 | Medium | Confirmed (code) | Revenue mixes cash and accrual | 3 Reports |  |
| FP-102 | Medium | Confirmed (code) | Missing cost shows as free | 3 Reports |  |
| FP-103 | Medium | Lead | Product gross profit and report gross profit use different bases | 3 Reports | yes |
| FP-104 | Medium | Confirmed (code) | Shift report counts orders by cashier and creation time, not by shift | 3 Reports |  |
| FP-105 | Low | Confirmed (code) | _fetchPaidOrdersPaged fetches ALL columns with nested items and payments in pages of 500 for every refresh, and the daily report refreshes itself... | 8 Perf/Quality |  |
| FP-106 | High | Confirmed (code) | The Tax Report sheet mislabels and double-subtracts tax | 3 Reports |  |
| FP-107 | High | Confirmed (code) | The export is truncated silently on large ranges | 3 Reports |  |
| FP-108 | High | Confirmed (code) | Payroll, Performance and Cash Flow sheets contain invented or assumed data | 3 Reports |  |
| FP-109 | Medium-High | Confirmed (code) | Export sheets cover different periods in one workbook | 3 Reports |  |
| FP-110 | Medium | Confirmed (code), cause known | The Expenses and Suppliers sheets read tables that do not exist in public (expenses and supplier_purchases, FP-075) | 3 Reports |  |
| FP-111 | Medium | Confirmed (code) | Sales detail ignores payment structure and order-level adjustments | 3 Reports |  |
| FP-112 | Low-Medium | Confirmed (code) | Range end is 23:59:59 inclusive (~309-317), whereas the reports use next-midnight exclusive | 3 Reports |  |
| FP-113 | Low | Confirmed (code) | Gate and failure handling are good but incomplete | 3 Reports |  |
| FP-114 | High | Confirmed (code) | Re-importing a CSV overwrites stock and cost on existing products with defaults | 2 Money |  |
| FP-115 | Medium | Confirmed (code) | The import is not atomic and loses its own result on failure | 7 Promos/Inventory |  |
| FP-116 | Medium | Confirmed (code), limit unverified | Import matching reads the existing products without paging and only active ones (~160-175) | 7 Promos/Inventory | yes |
| FP-117 | Medium | Confirmed (code) | A refresh overwrites local stock with the server value even when stock changes are still queued | 4 Sync/DB |  |
| FP-118 | Medium | Confirmed (code) | Stock edits send a delta computed from a possibly stale local number | 4 Sync/DB |  |
| FP-119 | Low-Medium | Confirmed (code) | Silent limits on stock | 4 Sync/DB |  |
| FP-120 | Medium | Confirmed (code) | Stock adjustments are attributed to the shared business login, not to the staff member | 4 Sync/DB |  |
| FP-121 | Low-Medium | Confirmed (code) | Inventory permissions are UI-only | 1 Security |  |
| FP-122 | Medium | Lead, not verified | An unsynced new product may be deactivated by the next refresh | 4 Sync/DB | yes |
| FP-123 | Medium | Confirmed (code) | Starting a session is not atomic with its order | 5 Restaurant |  |
| FP-124 | Medium | Confirmed (code) | The refill limit is enforced per device view, not globally | 5 Restaurant |  |
| FP-125 | Medium | Confirmed (code) | Timer controls have no role check | 5 Restaurant |  |
| FP-126 | Low-Medium | Confirmed (code) | Waiving overtime is authorised in the UI only | 5 Restaurant |  |
| FP-127 | Low | Confirmed (code) | The timer clock is server-anchored but falls back to the device clock | 5 Restaurant |  |
| FP-128 | Medium | Confirmed (code) | Sessions use the same fragile shift lookup as sales | 2 Money |  |
| FP-129 | Medium | Confirmed (code), call sites not traced | closeAfterPayment, cancelForVoidedOrder and cancelIfOrderCancelled are documented "never throws" and swallow errors (~887-950) | 5 Restaurant |  |
| FP-130 | High | Confirmed (code) | Subscription expiry, trial end and business suspension are not enforced in the app | 6 Subscription/Admin |  |
| FP-131 | Medium-High | Confirmed (code) | The plan is chosen by the client at registration | 1 Security |  |
| FP-132 | Medium | Confirmed (code), data not received | Turning enforcement on is an app rebuild with real lock-out risk | 6 Subscription/Admin | yes |
| FP-133 | Low-Medium | Confirmed (code), server side unverified | Plan limits are enforced by the calling screen, not by the service or the database | 1 Security | yes |
| FP-134 | Low | Confirmed (code) | Offline grace depends on cached and clock data | 6 Subscription/Admin |  |
| FP-135 | Medium | Confirmed (code) | The wrong button is hidden on the support screen | 6 Subscription/Admin |  |
| FP-136 | Medium | Confirmed (code), runtime order not tested | The two lockout paths differ, and the records button can be dead | 6 Subscription/Admin |  |
| FP-137 | Medium | Confirmed (code), RPC bodies unverified | Payments and access are two unconnected manual steps | 6 Subscription/Admin | yes |
| FP-138 | Medium-High | Confirmed (code), effect depends on the SQ... | Write actions do not require the admin role that admin-manage-admins requires | 1 Security |  |
| FP-139 | Low-Medium | Confirmed (code) | Admin inputs have weak bounds | 1 Security |  |
| FP-140 | Medium | Confirmed (code) | Any RLS denial is treated as a lapsed subscription in the sync queue | 4 Sync/DB |  |
| FP-141 | Low-Medium | Confirmed (code), server_now unverified | If the server_now RPC is missing or slow, trial checks fall back to the device clock | 4 Sync/DB | yes |
| FP-142 | Low | Confirmed (code) | Plan prices are hard-coded in two screens and one of them ignores the store-build switch | 6 Subscription/Admin |  |
| FP-143 | Low-Medium | Confirmed (code) | The access tests do not cover the risky parts | 6 Subscription/Admin |  |
| FP-144 | Low | Confirmed (code) | Smaller items | 1 Security |  |
| FP-145 | Medium | Confirmed (code) | "Free table" does not free the table | 5 Restaurant |  |
| FP-146 | Medium-High | Confirmed (code), runtime not seen | Online table views ignore orders that exist only on this device | 5 Restaurant | yes |
| FP-147 | Low-Medium | Confirmed (code) | Tables with more than one open order, and hidden tables with an open order, are only half handled | 5 Restaurant |  |
| FP-148 | Medium | Confirmed (code), server triggers unverified | Plan limits for tables and rooms are not enforced by the live UI. TableSettingsSection._addTable inserts straight into restaurant_tables with no... | 5 Restaurant | yes |
| FP-149 | Low-Medium | Confirmed (code) | Floor plan saving can fail without telling anyone | 5 Restaurant |  |
| FP-150 | Low-Medium | Confirmed (code), not observed | A pending kitchen status change can flip back for a moment | 5 Restaurant | yes |
| FP-151 | Low-Medium | Confirmed (code) | Round status has no ordering guard | 5 Restaurant |  |
| FP-152 | Medium-High | Confirmed (code), runtime not seen | The LAN order-status endpoint can cancel or reopen orders with no controls | 5 Restaurant | yes |
| FP-153 | Medium | Confirmed (code), real kitchen impact not ... | New-order alerts can be lost with no sign | 5 Restaurant |  |
| FP-154 | Low-Medium | Confirmed (code) | Ticket age is order age, on the device clock | 5 Restaurant |  |
| FP-155 | Low | Confirmed (code) | Smaller items | 5 Restaurant |  |
| FP-156 | Medium | Confirmed (code), runtime not seen | A failed receipt print or drawer kick at checkout is invisible to the cashier | 5 Restaurant | yes |
| FP-157 | Medium | Confirmed (code) | The paper-width setting does nothing, and its label contradicts its default | 5 Restaurant |  |
| FP-158 | Medium | Confirmed (code) | Reprint is a different code path from the original receipt and can fail for orders that exist | 5 Restaurant |  |
| FP-159 | Low-Medium | Confirmed (code) | The restaurant bill printed from the Orders screen uses the signed-in person's name as the business name and omits the table | 5 Restaurant |  |
| FP-160 | Low-Medium | Confirmed (code) | A long reference number stops the receipt from printing | 5 Restaurant |  |
| FP-161 | Low-Medium | Confirmed (code), plugin encoding unverified | Non-ASCII text prints as '?' or may break the job | 5 Restaurant | yes |
| FP-162 | Low-Medium | Confirmed (code) | The thermal receipt omits things the screen receipt and the database show | 5 Restaurant |  |
| FP-163 | Low-Medium | Lead (legal), text Confirmed (code) | Every thermal receipt is headed "Official Receipt" (escpos_receipts.dart ~176) with no tax registration number or permit data, only the business... | 5 Restaurant | yes |
| FP-164 | Medium | Confirmed (code), plugin behaviour unverif... | "Sent" does not mean printed, and the connection can point at the wrong printer | 5 Restaurant | yes |
| FP-165 | Low-Medium | Confirmed (code) | Discovery and permission failures look like "no printers" | 5 Restaurant |  |
| FP-166 | Low-Medium | Confirmed (code, absence by grep) | No kitchen printer exists | 5 Restaurant |  |
| FP-167 | Low-Medium | Confirmed (code), re-entry not tested | The shift report can print more than once | 5 Restaurant |  |
| FP-168 | Low | Confirmed (code) | Dead and duplicate printing code, no tests | 8 Perf/Quality |  |
| FP-169 | Low-Medium | Confirmed (code), constraint unverified | The receipt number and its queue key depend on the print-time date and order number | 4 Sync/DB | yes |
| FP-170 | Low | Confirmed (code) | Smaller items | 5 Restaurant |  |
| FP-171 | Medium | Confirmed (code), column type unverified | A promo's end date removes its last day | 7 Promos/Inventory | yes |
| FP-172 | Medium-High | Confirmed (code), runtime not seen | Saving a promo is two or three separate calls, and a half-saved promo can be sold | 7 Promos/Inventory | yes |
| FP-173 | Medium | Confirmed (code) | The "get" discount percent is not validated | 7 Promos/Inventory |  |
| FP-174 | Low-Medium | Confirmed (code) | Promo state is not re-checked after a promo is in the cart | 7 Promos/Inventory |  |
| FP-175 | Low-Medium | Confirmed (code), Riverpod behaviour not run | The promo list has weak offline and failure handling | 7 Promos/Inventory | yes |
| FP-176 | Low-Medium | Confirmed (code) | Promos can keep pointing at removed or changed products | 7 Promos/Inventory |  |
| FP-177 | Low | Confirmed (code) | checkPromoStock is a stub with a misleading name | 7 Promos/Inventory |  |
| FP-178 | Low-Medium | Lead | Reports were not checked against the promo row layout | 7 Promos/Inventory | yes |
| FP-179 | Low-Medium | Confirmed (code) | Recipe products behave differently when the recipe cannot be loaded | 7 Promos/Inventory |  |
| FP-180 | Low-Medium | Confirmed (code), server side unverified | Promo changes leave no audit trail and rely on a UI gate | 7 Promos/Inventory | yes |
| FP-181 | Low | Confirmed (code) | Smaller items | 7 Promos/Inventory |  |
| FP-182 | Medium-High | Confirmed (code), runtime effect follows F... | The admin console tells the admin that suspending or expiring a business blocks it, but nothing blocks it | 6 Subscription/Admin |  |
| FP-183 | Medium-High | Confirmed (code), server policies unverified | Admin write actions have no role gating in the UI, and the signed-in admin's role is never loaded for it | 1 Security | yes |
| FP-184 | Medium-High | Confirmed (code) | In the admin console a failed load looks like an empty or zero result | 6 Subscription/Admin |  |
| FP-185 | Medium | Confirmed (code), plan values unverified | Dashboard figures are mislabelled or derived loosely | 6 Subscription/Admin | yes |
| FP-186 | Medium | Confirmed (code) | The Record payment dialog fixes amount, duration and status, is two non-atomic calls, and can record the same payment twice | 6 Subscription/Admin |  |
| FP-187 | Medium | Confirmed (code, absence by grep) | No way to correct or cancel a payment from the console | 6 Subscription/Admin |  |
| FP-188 | Medium | Confirmed (code), Flutter behaviour not run | Trial Extend has three problems | 6 Subscription/Admin | yes |
| FP-189 | Medium | Confirmed (code, absence by grep) | The Plans screen edits a catalog that the rest of the app does not read | 6 Subscription/Admin |  |
| FP-190 | Medium | Confirmed (code) | Admin Settings reports a false "restricted" state, and has a decoy action | 6 Subscription/Admin |  |
| FP-191 | Low-Medium | Confirmed (code) | The console never records why an access-changing action was taken | 6 Subscription/Admin |  |
| FP-192 | Low-Medium | Confirmed (code) | The Subscriptions screen cannot list the businesses that matter most for manual billing | 6 Subscription/Admin |  |
| FP-193 | Low | Confirmed (code), server rows unverified | Activity log limits | 6 Subscription/Admin | yes |
| FP-194 | Low | Confirmed (code) | Smaller items | 6 Subscription/Admin |  |
| FP-195 | Medium-High | Confirmed (code) | The local database has almost no indexes | 4 Sync/DB |  |
| FP-196 | Medium-High | Confirmed (code), cost is an estimate | Order reads are N+1 and load the whole local history | 4 Sync/DB |  |
| FP-197 | Medium | Confirmed (code), orphan counts unverified | Local data pruning is partial and runs only at app start | 4 Sync/DB | yes |
| FP-198 | Medium | Confirmed (code), behaviour not run | The LAN server has no heartbeat, so half-open kitchen connections can occupy terminal slots | 5 Restaurant | yes |
| FP-199 | Low-Medium | Confirmed (code) | LAN server EventBus subscriptions are never cancelled | 5 Restaurant |  |
| FP-200 | Medium | Lead (code path read, callers not read) | Possible reconnect loop in the LAN client WebSocket | 5 Restaurant | yes |
| FP-201 | Medium | Confirmed (code) | Every order event triggers a full re-fetch, with no debounce and no ordering guard | 5 Restaurant |  |
| FP-202 | Medium | Confirmed (code), intervals of two timers ... | Polling adds up and does not scale | 8 Perf/Quality |  |
| FP-203 | Medium | Confirmed (code, absence by grep) | All heavy work runs on the UI isolate | 8 Perf/Quality |  |
| FP-204 | Low-Medium | Confirmed (code) | Per-second rebuilds in the Samgyup screens | 8 Perf/Quality |  |
| FP-205 | Low-Medium | Confirmed (code) | Startup is serial and can block the first frame for a long time | 8 Perf/Quality |  |
| FP-206 | Medium | Confirmed (code), file contents unverified | Configuration is bundled in the app and duplicated | 1 Security | yes |
| FP-207 | Low-Medium | Confirmed (code) | Database settings differ by platform and the write lock is partial | 4 Sync/DB |  |
| FP-208 | Low-Medium | Confirmed (code), flush body not read | The sync flush has no concurrency cap and a single-flight gap | 4 Sync/DB |  |
| FP-209 | Low-Medium | Confirmed (code) | reports_cache has a primary key on date alone (local_db_service.dart ~453-461) while each row carries a business_id and is written with... | 4 Sync/DB |  |
| FP-210 | Medium | Confirmed (code, counts by grep) | There is no way to see production errors | 0 Foundations |  |
| FP-211 | Low-Medium | Confirmed (code, counts by grep) | Maintainability and test base | 8 Perf/Quality |  |
| FP-212 | Low | Confirmed (code) | Smaller items | 8 Perf/Quality |  |
| FP-213 | Medium-High | Confirmed (code), behaviour not run | A kitchen device starts a reconnect loop in normal use | 5 Restaurant | yes |
| FP-214 | Medium-High | Confirmed (code) | The kitchen screen never learns that the POS link was lost | 5 Restaurant |  |
| FP-215 | Medium | Confirmed (code, absence by grep) | Pending status updates are not restored after a restart until the next failed tap | 5 Restaurant |  |
| FP-216 | Medium | Confirmed (code), behaviour not run | A stale queued update can overwrite a newer one | 5 Restaurant | yes |
| FP-217 | Medium | Confirmed (code) | A snapshot that cannot be parsed is swallowed, and the list silently freezes | 5 Restaurant |  |
| FP-218 | Medium | Confirmed (code) | The status queue treats every non-200 answer as a transient failure and never gives up | 5 Restaurant |  |
| FP-219 | Medium | Confirmed (code) | The kitchen can connect with an empty business id, then show and mirror an empty list | 5 Restaurant |  |
| FP-220 | Low-Medium | Confirmed (code) | Smaller items | 5 Restaurant |  |
| FP-221 | High | Confirmed (code), data not received | The amount the customer is asked to pay leaves out tax, while the stored order total includes it | 2 Money | yes |
| FP-222 | Medium-High | Confirmed (code), data not received | The tax rate setting is labelled as a percent but is used as a fraction | 2 Money | yes |
| FP-223 | Medium-High | Confirmed (code), behaviour not run | The split bill dialog runs its own untested copy of the split logic; the tested version is not used | 2 Money | yes |
| FP-224 | Medium-High | Confirmed (code), behaviour not run | After a split bill the full cart comes back and is never cleared | 2 Money | yes |
| FP-225 | Medium-High | Confirmed (code), window depends on how fa... | The online void paths skip the server check that the queued void replays make | 2 Money |  |
| FP-226 | Medium | Confirmed (code) | A repeat void passes the guard that was written to stop it | 2 Money |  |
| FP-227 | Medium | Confirmed (code), trigger of (b) not estab... | The item void records a different amount from the one it removes, and it undoes stock even when no row was removed | 2 Money |  |
| FP-228 | Medium | Confirmed (code), role defaults not read | A fixed-amount discount skips the role's percentage cap, and the checkout discount ignores the "Allow discounts" setting | 2 Money |  |
| FP-229 | Medium | Confirmed (code, absence by grep) | The app has no way to refund or correct a paid sale, although a refund permission exists | 2 Money |  |
| FP-230 | Low-Medium | Confirmed (code) | A new order that is paid in the same step is created first and paid second, with no recovery for a failure in between | 2 Money |  |
| FP-231 | Low-Medium | Confirmed (code) | Stock check and stock deduction are weak in three ways | 2 Money |  |
| FP-232 | Low-Medium | Confirmed (code) | Smaller void items | 2 Money |  |
| FP-233 | Low-Medium | Confirmed (code), readers not checked | amount_tendered means different things for single and split payments | 2 Money |  |
| FP-234 | Low | Confirmed (code) | Smaller items | 2 Money |  |
| FP-235 | Medium-High | Confirmed (code), behaviour not run | The local copy of an order loses its split-payment flag, and the offline shift tally trusts that flag | 2 Money | yes |
| FP-236 | Medium | Confirmed (code), behaviour not run | A server refresh can overwrite a local order whose queued change has failed | 4 Sync/DB | yes |
| FP-237 | Low-Medium | Confirmed (code) | The local payment writes have no guard of their own | 4 Sync/DB |  |
| FP-238 | Low-Medium | Confirmed (code), behaviour not run | clearStaleData deletes local orders older than 30 days without looking at the queue | 4 Sync/DB | yes |
| FP-239 | Low-Medium | Confirmed (code) | Receipt reprint works only online and gives the wrong reason when it does not | 4 Sync/DB |  |
| FP-240 | Low-Medium | Lead | The Samgyup payment gate depends on the local copy of the session | 4 Sync/DB | yes |
| FP-241 | Low | Confirmed (code) | Smaller receipt items | 4 Sync/DB |  |
| FP-242 | Low-Medium | Confirmed (code), behaviour not run | Alert engine edge cases | 5 Restaurant | yes |

### Findings per phase

| Phase | Itemised findings |
|---|---|
| 0 Foundations | 6 |
| 1 Security | 15 |
| 2 Money | 34 |
| 3 Reports | 21 |
| 4 Sync/DB | 24 |
| 5 Restaurant | 43 |
| 6 Subscription/Admin | 20 |
| 7 Promos/Inventory | 13 |
| 8 Perf/Quality | 9 |

## Appendix B - Baseline findings (FP-001 to FP-056) that later sections mention

Section 21 is missing, so only what later sections say is listed here. Status words are the audit's own.

| FP | What the later sections say | Status | Phase |
|---|---|---|---|
| FP-001 | Payments carry no actor or shift; settlement after close measured at 1 order | Reduced, still High as design defect | 2 (Task 2.C3) |
| FP-005 | Server-side enforcement is also off: `access_enforced()` is `select false`; RESTRICTIVE insert policies are inert | Confirmed | 6 |
| FP-012 / FP-077 | Platform-admin policies let any active admin (even viewer) read every tenant's staff rows including `pin_hash` and `pin_salt` | Confirmed by policy text | 1 (Task 1.4) |
| FP-013 / FP-014 | `increment_shift_expenses` has no sign check, shift status check or idempotency; client failure is swallowed | Confirmed | 2 (Task 2.C5) |
| FP-022 / FP-026 | Local `updateOrderAdjustments` has no clamp and does not recompute tax; checkout clamps on the normal path | Confirmed at local layer | 2 / 4 |
| FP-027 | Test coverage (extended in FP-069) | Extended | 0 |
| FP-028 | Silent stock drift (see FP-081, 117, 119) | Linked | 4 |
| FP-029 | Cart total excludes tax (see FP-221) | Confirmed | 2 (Task 2.A1) |
| FP-031 | Offline order replay mostly mitigated; order number is overwritten by the server number (FP-071) | Largely mitigated | 4 |
| FP-032 | A manager cannot close another staff member's shift | Referenced | 2 (Task 2.C1) |
| FP-036 | `currency` and `timezone` are writable by a business session | Referenced | 1 (Task 1.8) |
| FP-037 | 5 of 27 active staff still have an unsalted legacy SHA-256 PIN hash; non-constant-time compare | Confirmed | 1 (Task 1.5) |
| FP-038 | LAN cancel path | Referenced | 5 (Task 5.4) |
| FP-039 | `is_platform_admin(NULL)` returns true for any active admin | Confirmed by body | 1 (Task 1.4) |
| FP-046 | Credit allowed for restaurants at route and database level | Confirmed | 1 (Task 1.8) |
| FP-047 | `businesses_insert` and `configs_insert` have `WITH CHECK true` | Confirmed | 1 (Task 1.1) |
| FP-049 | UPDATE path refuted. INSERT path lets a logged-in user claim owner on an unclaimed business by UUID | Partly refuted | 1 (Task 1.3) |
| FP-050 | `businesses_update` subscription fields not updatable by authenticated | Refuted | none (close) |
| FP-051 | The five `admin_*` functions are not executable by authenticated or anon | Refuted for the 5 shown; list truncated | 1 (check the rest) |
| FP-052 | `next_order_number` is SECURITY DEFINER, anon-callable, appears unused | Confirmed | 1 (Task 1.2) |
| FP-053 | RESTRICTIVE order policies exist but are inert | Resolved / inert | 6 |
| FP-054 | Split replay concern | Refuted as written (replay adds missing legs) | none (close) |
| FP-055 | Offline conflict on a paid order needs manual resolution | Confirmed | 4 (Task 4.2) |
| FP-056 | Retention functions (see FP-057) | Bodies read | 3 (Task 3.8) |
