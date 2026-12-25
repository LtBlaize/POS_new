import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/features/tables/table_provider.dart';
import 'package:fluxpoint/features/tables/table_state.dart';

void main() {
  final at = DateTime.utc(2026, 12, 26, 12);

  test('a plain table is free', () {
    const t = TableEntry(name: '1');
    expect(t.visit, TableVisitState.available);
    expect(t.isBusy, isFalse);
  });

  test('a seated table with no order is not free', () {
    final t = TableEntry(name: '1', seatedAt: at);
    expect(t.visit, TableVisitState.seatedNoOrder);
    expect(t.isBusy, isTrue);
  });

  test('paid and still seated shows paid', () {
    final t = TableEntry(name: '1', seatedAt: at, paidSinceSeated: true);
    expect(t.visit, TableVisitState.paidSeated);
  });

  test('cleaning is not free', () {
    final t = TableEntry(name: '1', seatedAt: at, cleaningSince: at);
    expect(t.visit, TableVisitState.cleaning);
    expect(t.isBusy, isTrue);
  });

  test('clearVisit resets the whole visit', () {
    final t = TableEntry(
      name: '1',
      seatedAt: at,
      cleaningSince: at,
      paidSinceSeated: true,
    ).copyWith(clearVisit: true);
    expect(t.visit, TableVisitState.available);
    expect(t.paidSinceSeated, isFalse);
  });
}
