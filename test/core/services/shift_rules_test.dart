import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/shift.dart';
import 'package:fluxpoint/core/services/shift_rules.dart';

CashierShift _shift({
  required DateTime openedAt,
  ShiftStatus status = ShiftStatus.open,
}) => CashierShift(
  id: 's1',
  businessId: 'b1',
  staffId: 'st1',
  staffName: 'Ana',
  openingCash: 500,
  openedAt: openedAt,
  status: status,
);

void main() {
  final now = DateTime.utc(2026, 12, 1, 12);

  group('shiftAge', () {
    test('is the time between open and now', () {
      final opened = now.subtract(const Duration(hours: 5, minutes: 30));
      expect(shiftAge(opened, now), const Duration(hours: 5, minutes: 30));
    });
    test('is never negative when the clock is behind', () {
      expect(shiftAge(now.add(const Duration(minutes: 3)), now), Duration.zero);
    });
    test('compares instants, not UTC vs local', () {
      final opened = now.subtract(const Duration(hours: 2)).toLocal();
      expect(shiftAge(opened, now), const Duration(hours: 2));
    });
  });

  group('effectiveStaleHours', () {
    test('keeps a valid value', () => expect(effectiveStaleHours(12), 12));
    test('falls back to 16 for null, zero, negative, NaN', () {
      expect(effectiveStaleHours(null), 16);
      expect(effectiveStaleHours(0), 16);
      expect(effectiveStaleHours(-3), 16);
      expect(effectiveStaleHours(double.nan), 16);
    });
  });

  group('isStale', () {
    test('false just under the threshold', () {
      final s = _shift(
        openedAt: now.subtract(const Duration(hours: 15, minutes: 59)),
      );
      expect(isStale(s, 16, now: now), isFalse);
    });
    test('true exactly at the threshold', () {
      final s = _shift(openedAt: now.subtract(const Duration(hours: 16)));
      expect(isStale(s, 16, now: now), isTrue);
    });
    test('true well past the threshold', () {
      final s = _shift(openedAt: now.subtract(const Duration(days: 92)));
      expect(isStale(s, 16, now: now), isTrue);
    });
    test('a closed shift is never stale', () {
      final s = _shift(
        openedAt: now.subtract(const Duration(days: 92)),
        status: ShiftStatus.closed,
      );
      expect(isStale(s, 16, now: now), isFalse);
    });
    test('supports a fractional threshold', () {
      final s = _shift(openedAt: now.subtract(const Duration(minutes: 31)));
      expect(isStale(s, 0.5, now: now), isTrue);
    });
    test('an invalid threshold uses the 16 hour default', () {
      final old = _shift(openedAt: now.subtract(const Duration(hours: 17)));
      final fresh = _shift(openedAt: now.subtract(const Duration(hours: 15)));
      expect(isStale(old, 0, now: now), isTrue);
      expect(isStale(fresh, 0, now: now), isFalse);
      expect(isStale(fresh, double.nan, now: now), isFalse);
    });
  });

  group('formatShiftAge', () {
    test('minutes only', () {
      expect(formatShiftAge(Duration.zero), '0m');
      expect(formatShiftAge(const Duration(minutes: 45)), '45m');
    });
    test('hours and minutes', () {
      expect(formatShiftAge(const Duration(hours: 5, minutes: 30)), '5h 30m');
      expect(formatShiftAge(const Duration(hours: 16)), '16h');
    });
    test('days and hours', () {
      expect(formatShiftAge(const Duration(hours: 52)), '2d 4h');
      expect(formatShiftAge(const Duration(hours: 48)), '2d');
    });
    test('a negative age shows 0m', () {
      expect(formatShiftAge(const Duration(minutes: -5)), '0m');
    });
  });

  group('pickExpenses (a force close must not overwrite expenses with 0)', () {
    test('both missing is 0', () => expect(pickExpenses(), 0));
    test('server only (shift not stored on this device)', () {
      expect(pickExpenses(server: 250), 250);
    });
    test('local only (expense not synced yet)', () {
      expect(pickExpenses(local: 80), 80);
    });
    test('takes the larger, because expenses only grow', () {
      expect(pickExpenses(local: 0, server: 250), 250);
      expect(pickExpenses(local: 300, server: 250), 300);
    });
    test('never negative', () {
      expect(pickExpenses(local: -5, server: -1), 0);
    });
  });
}