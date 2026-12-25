import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/features/tables/table_state.dart';

void main() {
  final seated = DateTime.utc(2026, 12, 26, 12, 0);
  final later = DateTime.utc(2026, 12, 26, 12, 30);

  group('deriveTableState', () {
    test('a table with nothing on it is available', () {
      expect(deriveTableState(const TableFacts()), TableVisitState.available);
    });

    test('an unbilled open order makes it occupied', () {
      expect(
        deriveTableState(const TableFacts(hasUnbilledOpenOrder: true)),
        TableVisitState.occupied,
      );
    });

    test('a billed-out bill alone leaves only cleaning', () {
      expect(
        deriveTableState(TableFacts(cleaningSince: later)),
        TableVisitState.cleaning,
      );
    });

    test('a new unbilled order beats cleaning', () {
      expect(
        deriveTableState(
          TableFacts(cleaningSince: later, hasUnbilledOpenOrder: true),
        ),
        TableVisitState.occupied,
      );
    });

    test('cleaning wins over the old seated time', () {
      expect(
        deriveTableState(TableFacts(seatedAt: seated, cleaningSince: later)),
        TableVisitState.cleaning,
      );
    });

    test('seated with nothing ordered yet', () {
      expect(
        deriveTableState(TableFacts(seatedAt: seated)),
        TableVisitState.seatedNoOrder,
      );
    });

    test('paid but still sitting shows paid', () {
      expect(
        deriveTableState(
          TableFacts(seatedAt: seated, hasPaidOrderSinceSeated: true),
        ),
        TableVisitState.paidSeated,
      );
    });

    test('one round paid and another open is occupied', () {
      expect(
        deriveTableState(
          TableFacts(
            seatedAt: seated,
            hasPaidOrderSinceSeated: true,
            hasUnbilledOpenOrder: true,
          ),
        ),
        TableVisitState.occupied,
      );
    });

    test('an open Samgyup session keeps the table occupied', () {
      expect(
        deriveTableState(
          TableFacts(
            seatedAt: seated,
            hasPaidOrderSinceSeated: true,
            hasOpenSamgyupSession: true,
          ),
        ),
        TableVisitState.occupied,
      );
    });

    test('a table never seated behaves as it does today', () {
      expect(
        deriveTableState(const TableFacts(hasPaidOrderSinceSeated: true)),
        TableVisitState.available,
      );
    });
  });

  group('isOpenTicket', () {
    test('unpaid, active and not billed out is open', () {
      expect(
        isOpenTicket(paidAt: null, cancelled: false, billedOutAt: null),
        isTrue,
      );
    });

    test('paid is not open', () {
      expect(
        isOpenTicket(paidAt: later, cancelled: false, billedOutAt: null),
        isFalse,
      );
    });

    test('cancelled is not open', () {
      expect(
        isOpenTicket(paidAt: null, cancelled: true, billedOutAt: null),
        isFalse,
      );
    });

    test('billed out is not open', () {
      expect(
        isOpenTicket(paidAt: null, cancelled: false, billedOutAt: later),
        isFalse,
      );
    });
  });

  group('isSeatedNoOrderOverdue', () {
    test('not overdue just under the limit', () {
      expect(
        isSeatedNoOrderOverdue(
          now: seated.add(const Duration(minutes: 2, seconds: 59)),
          seatedAt: seated,
        ),
        isFalse,
      );
    });

    test('overdue exactly at the limit', () {
      expect(
        isSeatedNoOrderOverdue(
          now: seated.add(const Duration(minutes: 3)),
          seatedAt: seated,
        ),
        isTrue,
      );
    });

    test('a clock that is behind never reports overdue', () {
      expect(
        isSeatedNoOrderOverdue(
          now: seated.subtract(const Duration(minutes: 5)),
          seatedAt: seated,
        ),
        isFalse,
      );
    });

    test('the limit can be changed', () {
      final now = seated.add(const Duration(minutes: 4));
      expect(
        isSeatedNoOrderOverdue(
          now: now,
          seatedAt: seated,
          limit: const Duration(minutes: 5),
        ),
        isFalse,
      );
      expect(
        isSeatedNoOrderOverdue(
          now: now,
          seatedAt: seated,
          limit: const Duration(minutes: 4),
        ),
        isTrue,
      );
    });
  });
}
