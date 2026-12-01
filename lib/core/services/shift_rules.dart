// lib/core/services/shift_rules.dart
//
// Pure shift rules (FP-058, FP-032). No I/O, no Flutter, so they are easy to test.

import '../models/shift.dart';

const double kDefaultStaleShiftHours = 16;

/// How long a shift has been open. Never negative (clock skew between devices).
Duration shiftAge(DateTime openedAt, DateTime now) {
  final age = now.difference(openedAt);
  return age.isNegative ? Duration.zero : age;
}

/// The configured threshold, or the 16 hour default when it is missing or invalid.
double effectiveStaleHours(double? configured) {
  if (configured == null ||
      configured.isNaN ||
      configured.isInfinite ||
      configured <= 0) {
    return kDefaultStaleShiftHours;
  }
  return configured;
}

/// An open shift is stale once its age reaches the threshold. Closed shifts never are.
bool isStale(
  CashierShift shift,
  double? thresholdHours, {
  required DateTime now,
}) {
  if (shift.status != ShiftStatus.open) return false;
  final limit = Duration(
    microseconds:
        (effectiveStaleHours(thresholdHours) * Duration.microsecondsPerHour)
            .round(),
  );
  return shiftAge(shift.openedAt, now) >= limit;
}

/// Short age text for the banner: "45m", "5h 30m", "2d 4h".
String formatShiftAge(Duration age) {
  if (age.isNegative) return '0m';
  final days = age.inDays;
  final hours = age.inHours.remainder(24);
  final minutes = age.inMinutes.remainder(60);
  if (days >= 1) return hours == 0 ? '${days}d' : '${days}d ${hours}h';
  if (age.inHours >= 1) {
    return minutes == 0 ? '${age.inHours}h' : '${age.inHours}h ${minutes}m';
  }
  return '${age.inMinutes}m';
}

/// Expenses to write when closing a shift. Expenses only grow, so take the
/// larger of the local and server value. A device that never stored the shift
/// reads 0 locally and must not overwrite the server amount with 0.
double pickExpenses({double? local, double? server}) {
  final l = local ?? 0;
  final s = server ?? 0;
  final best = l > s ? l : s;
  return best < 0 ? 0 : best;
}

/// Expected cash in the drawer. This is the SAME formula as
/// CashierShift.expectedCash and the close screen (Task 3.1 owns any change).
/// One place for the shift row that stores it at close.
double expectedCashFrom({
  required double openingCash,
  required double cashSales,
  required double creditsPaid,
  required double expenses,
}) => openingCash + cashSales + creditsPaid - expenses;

/// Kitchen staff handle no money, so their open shifts are not part of the
/// stale-shift warning or the cash force close. Matches by staff id only
/// (names are not unique). A shift whose staff is unknown is kept, so a lookup
/// gap can never hide a cash shift.
List<CashierShift> withoutKitchenShifts(
  List<CashierShift> shifts,
  Set<String> kitchenStaffIds,
) => shifts.where((s) => !kitchenStaffIds.contains(s.staffId)).toList();

// ── Cash count control (FP-073, FP-083) ───────────────────────────────────────

/// Largest count the UI accepts; anything above is treated as a typing error.
const double kMaxCashInput = 1000000000;

/// Parses what the cashier typed. Null means "no valid number yet", so the
/// close button stays disabled. There is no default of 0.
double? parseCashInput(String? raw) {
  if (raw == null) return null;
  final cleaned = raw.replaceAll(',', '').trim();
  if (cleaned.isEmpty) return null;
  final v = double.tryParse(cleaned);
  if (v == null || v.isNaN || v.isInfinite || v < 0 || v >= kMaxCashInput) {
    return null;
  }
  return v;
}

enum CountClass { ok, zero, variance }

int _cents(double v) => (v * 100).round();

/// ok: equal to expected. zero: nothing counted (always confirmed, even when
/// expected is also 0). variance: any other difference. Whole cents, so
/// floating point noise never makes a correct count look different.
CountClass classifyCount(double expected, double counted) {
  final c = _cents(counted);
  if (c == 0) return CountClass.zero;
  return c == _cents(expected) ? CountClass.ok : CountClass.variance;
}

/// Counted minus expected, to the cent. Negative means short.
double countVariance(double expected, double counted) =>
    (_cents(counted) - _cents(expected)) / 100;

/// A reason is required when the absolute variance is strictly greater than
/// the threshold (exactly at the threshold needs none). A missing or invalid
/// threshold uses 5.00. The threshold is in the business's own currency.
bool varianceNeedsReason(double expected, double counted, double? threshold) {
  final t =
      (threshold == null ||
              threshold.isNaN ||
              threshold.isInfinite ||
              threshold < 0)
          ? 5.0
          : threshold;
  return (_cents(counted) - _cents(expected)).abs() > _cents(t);
}

/// Thrown by closeShift before anything is written, when the count needs an
/// explicit zero confirmation or a variance reason (FP-073, FP-083). The caller
/// asks the person, then closes again with the answer.
class CountNeedsConfirmation implements Exception {
  final double expected;
  final bool needsZeroConfirm;
  final bool needsReason;
  const CountNeedsConfirmation({
    required this.expected,
    required this.needsZeroConfirm,
    required this.needsReason,
  });
  @override
  String toString() =>
      'CountNeedsConfirmation(expected: $expected, zero: $needsZeroConfirm, reason: $needsReason)';
}
