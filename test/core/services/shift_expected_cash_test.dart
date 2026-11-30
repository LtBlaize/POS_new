import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/shift.dart';
import 'package:fluxpoint/core/services/shift_rules.dart';

void main() {
  test('opening + cash sales + credits paid - expenses', () {
    expect(
      expectedCashFrom(
        openingCash: 500,
        cashSales: 1200,
        creditsPaid: 100,
        expenses: 300,
      ),
      1500,
    );
  });

  test('same formula as CashierShift.expectedCash (not changed)', () {
    final s = CashierShift(
      id: 's',
      businessId: 'b',
      staffId: 'st',
      staffName: 'Ana',
      openingCash: 500,
      openedAt: DateTime.utc(2026, 12, 1),
      status: ShiftStatus.open,
      cashSales: 1200,
      creditsPaid: 100,
      expenses: 300,
    );
    expect(
      expectedCashFrom(
        openingCash: s.openingCash,
        cashSales: s.cashSales,
        creditsPaid: s.creditsPaid,
        expenses: s.expenses,
      ),
      s.expectedCash,
    );
  });

  test('can be negative when expenses exceed the cash taken', () {
    expect(
      expectedCashFrom(
        openingCash: 0,
        cashSales: 100,
        creditsPaid: 0,
        expenses: 250,
      ),
      -150,
    );
  });
}