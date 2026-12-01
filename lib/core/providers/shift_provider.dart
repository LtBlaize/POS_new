// lib/core/providers/shift_provider.dart

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/shift.dart';
import '../models/staff.dart';
import '../services/shift_service.dart';
import '../providers/staff_provider.dart'; // ← activeStaffProvider lives here
import '../providers/app_context_provider.dart';
import '../services/sync_queue_service.dart';

// ── Current open shift for the active staff member ────────────────────────────

final currentShiftProvider =
    AsyncNotifierProvider<CurrentShiftNotifier, CashierShift?>(
      CurrentShiftNotifier.new,
    );

class CurrentShiftNotifier extends AsyncNotifier<CashierShift?> {
  @override
  Future<CashierShift?> build() async {
    ref.watch(shiftsReconciledProvider); // reload after a conflict is resolved
    final businessId = ref.watch(activeBusinessIdProvider);
    if (businessId == null) return null;

    final staff = ref.watch(activeStaffProvider);
    if (staff == null) return null;

    final shift = await ref
        .read(shiftServiceProvider)
        .getOpenShift(businessId: businessId, staffId: staff.id);
    if (shift == null) return null;
    return ref.read(shiftServiceProvider).withLiveTotals(shift);
  }

  Future<void> openShift({required double openingCash}) async {
    final businessId = ref.read(activeBusinessIdProvider);
    if (businessId == null) return;
    final staff = ref.read(activeStaffProvider);
    if (staff == null) return;

    ref.invalidateSelf();
    state = const AsyncLoading();
    state = await AsyncValue.guard(() async {
      return ref
          .read(shiftServiceProvider)
          .openShift(
            businessId: businessId,
            staffId: staff.id,
            staffName: staff.name,
            openingCash: openingCash,
          );
    });
  }

  Future<CashierShift?> closeShift({
    required double actualCashCount,
    String? notes,
    String? varianceReason,
    bool zeroConfirmed = false,
    double? varianceThreshold,
  }) async {
    final currentShift = state.value;
    if (currentShift == null) return null;
    final closer = ref.read(activeStaffProvider);
    final isManager =
        closer?.role == StaffRole.owner || closer?.role == StaffRole.manager;
    if (closer == null || (closer.id != currentShift.staffId && !isManager)) {
      throw Exception(
        'Only the shift owner or a manager can close this shift.',
      );
    }
    debugPrint('[ShiftClose] Closing shift: ${currentShift.id}');

    final closed = await ref
        .read(shiftServiceProvider)
        .closeShift(
          shiftId: currentShift.id,
          actualCashCount: actualCashCount,
          notes: notes,
          varianceReason: varianceReason,
          zeroConfirmed: zeroConfirmed,
          varianceThreshold: varianceThreshold,
        );

    state = const AsyncData(null);
    return closed;
  }

  /// Shift id to stamp on a sale or session (FP-084, FP-128).
  /// The cached state can hold an error, a null, or a shift that was closed
  /// elsewhere, so it is not trusted: the shift is looked up again, with one
  /// retry. Returns null only when no open shift was found. Never throws, so
  /// a failed lookup can never block a sale.
  Future<String?> resolveShiftIdForSale() async {
    final businessId = ref.read(activeBusinessIdProvider);
    final staff = ref.read(activeStaffProvider);
    if (businessId == null || staff == null) return null;
    final service = ref.read(shiftServiceProvider);

    CashierShift? fresh;
    for (var attempt = 1; attempt <= 2; attempt++) {
      try {
        fresh = await service.getOpenShift(
          businessId: businessId,
          staffId: staff.id,
        );
        if (fresh != null) break;
      } catch (e) {
        debugPrint('[Shift] sale lookup attempt $attempt failed: $e');
      }
      if (attempt == 1) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    }

    if (state.hasError || fresh?.id != state.value?.id) {
      // The cache disagrees with the lookup (stale, error or null): rebuild it
      // so the shift gate and the reports see the same shift.
      ref.invalidateSelf();
    }
    if (fresh == null) {
      debugPrint('[Shift] no open shift found for the sale, order unstamped');
    }
    return fresh?.id;
  }

  Future<void> refresh() async {
    ref.invalidateSelf();
  }
}

// ── Shift gate: does the current cashier have an open shift? ──────────────────

final hasOpenShiftProvider = Provider<bool>((ref) {
  return ref.watch(currentShiftProvider).value != null;
});
