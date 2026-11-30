// lib/core/providers/stale_shifts_provider.dart
//
// Per-business shift settings and the list of stale open shifts (FP-058, FP-032).

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:fluxpoint/core/models/shift.dart';
import 'package:fluxpoint/core/models/staff.dart';
import 'package:fluxpoint/core/providers/staff_provider.dart';
import 'package:fluxpoint/core/providers/app_context_provider.dart';
import 'package:fluxpoint/core/providers/shift_provider.dart';
import 'package:fluxpoint/core/services/connectivity_service.dart';
import 'package:fluxpoint/core/services/shift_rules.dart';
import 'package:fluxpoint/core/services/shift_service.dart';
import 'package:fluxpoint/core/services/sync_queue_service.dart';

const double kDefaultCountVarianceThreshold = 5.0;

class ShiftSettings {
  final double staleHours;
  final double varianceThreshold;
  const ShiftSettings({
    this.staleHours = kDefaultStaleShiftHours,
    this.varianceThreshold = kDefaultCountVarianceThreshold,
  });
}

/// Reads the two shift settings from business_configs. Defaults (16 hours,
/// 5.00) apply when offline, when the row is missing, or when a value is invalid.
final shiftSettingsProvider = FutureProvider<ShiftSettings>((ref) async {
  final businessId = ref.watch(activeBusinessIdProvider);
  final online = ref.watch(isOnlineProvider);
  if (businessId == null || !online) return const ShiftSettings();
  try {
    final row = await Supabase.instance.client
        .from('business_configs')
        .select('stale_shift_hours, count_variance_threshold')
        .eq('business_id', businessId)
        .maybeSingle()
        .timeout(const Duration(seconds: 4));
    if (row == null) return const ShiftSettings();
    final hours = (row['stale_shift_hours'] as num?)?.toDouble();
    final threshold = (row['count_variance_threshold'] as num?)?.toDouble();
    return ShiftSettings(
      staleHours: effectiveStaleHours(hours),
      varianceThreshold:
          (threshold == null || threshold.isNaN || threshold < 0)
              ? kDefaultCountVarianceThreshold
              : threshold,
    );
  } catch (e) {
    debugPrint('[Shift] settings lookup failed, using defaults: $e');
    return const ShiftSettings();
  }
});

/// Open shifts of this business that are past the stale threshold, oldest first.
/// Reloads when the business, connectivity, a sync reconcile or this device's
/// own shift changes. App start/resume and force close invalidate it directly.
final staleShiftsProvider = FutureProvider<List<CashierShift>>((ref) async {
  final businessId = ref.watch(activeBusinessIdProvider);
  if (businessId == null) return const <CashierShift>[];
  ref.watch(shiftsReconciledProvider);
  ref.watch(currentShiftProvider.select((s) => s.valueOrNull?.id));
  final settings = await ref.watch(shiftSettingsProvider.future);
  final shifts = await ref
      .read(shiftServiceProvider)
      .getOpenShiftsForBusiness(businessId);
  // Kitchen staff handle no money: their shifts are not stale-warned.
  final staffList =
      ref.watch(staffListProvider).asData?.value ?? const <StaffMember>[];
  final kitchenIds = {
    for (final m in staffList)
      if (m.role == StaffRole.kitchen) m.id,
  };
  final now = DateTime.now();
  return withoutKitchenShifts(
    shifts,
    kitchenIds,
  ).where((s) => isStale(s, settings.staleHours, now: now)).toList();
});
