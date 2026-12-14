import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/utils/session_bill_plan.dart';

SessionBill bill(
  String id, {
  bool paid = false,
  bool cancelled = false,
  int cents = 0,
  int minute = 0,
}) => SessionBill(
  id: id,
  paid: paid,
  cancelled: cancelled,
  totalCents: cents,
  createdAt: DateTime.utc(2026, 12, 14, 12, minute),
);

void main() {
  group('planAppendTarget', () {
    test('adds to the unpaid bill when there is one', () {
      final t = planAppendTarget([
        bill('a', paid: true, cents: 50000),
        bill('b', cents: 0, minute: 10),
      ]);
      expect(t.needsNewBill, isFalse);
      expect(t.existingOrderId, 'b');
    });

    test('makes a new bill when every bill is paid', () {
      final t = planAppendTarget([bill('a', paid: true, cents: 50000)]);
      expect(t.needsNewBill, isTrue);
      expect(t.existingOrderId, isNull);
    });

    test('a cancelled bill is not a target', () {
      final t = planAppendTarget([
        bill('a', paid: true, cents: 100),
        bill('b', cancelled: true, minute: 5),
      ]);
      expect(t.needsNewBill, isTrue);
    });
  });

  group('amounts', () {
    final bills = [
      bill('a', paid: true, cents: 50000),
      bill('b', paid: true, cents: 12000, minute: 5),
      bill('c', cents: 8000, minute: 9),
      bill('d', cancelled: true, cents: 99999, minute: 11),
    ];
    test('paid so far counts only paid bills', () {
      expect(paidSoFarCents(bills), 62000);
    });
    test('amount due counts only unpaid, non-cancelled bills', () {
      expect(amountDueCents(bills), 8000);
    });
  });

  group('planEndDining', () {
    test('blocked while the timer has not stopped', () {
      final p = planEndDining(
        timerStopped: false,
        bills: [bill('a', paid: true, cents: 100)],
      );
      expect(p.block, EndDiningBlock.timerNotStopped);
      expect(p.canEnd, isFalse);
    });

    test('blocked while an unpaid bill has money on it', () {
      final p = planEndDining(
        timerStopped: true,
        bills: [bill('a', paid: true, cents: 100), bill('b', cents: 2500)],
      );
      expect(p.block, EndDiningBlock.amountDue);
    });

    test('zero-total refill bills are settled at no charge', () {
      final p = planEndDining(
        timerStopped: true,
        bills: [bill('a', paid: true, cents: 100), bill('b', cents: 0)],
      );
      expect(p.canEnd, isTrue);
      expect(p.zeroBillsToSettle, ['b']);
    });

    test('nothing open: can end, nothing to settle', () {
      final p = planEndDining(
        timerStopped: true,
        bills: [bill('a', paid: true, cents: 100)],
      );
      expect(p.canEnd, isTrue);
      expect(p.zeroBillsToSettle, isEmpty);
    });
  });
}
