import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/shift.dart';
import 'package:fluxpoint/core/services/shift_rules.dart';

CashierShift _s(String id, String staffId) => CashierShift(
  id: id,
  businessId: 'b1',
  staffId: staffId,
  staffName: 'Same Name',
  openingCash: 0,
  openedAt: DateTime.utc(2026, 4, 1),
  status: ShiftStatus.open,
);

void main() {
  test('drops shifts of kitchen staff', () {
    final out = withoutKitchenShifts(
      [_s('1', 'cashier-a'), _s('2', 'kitchen-a')],
      {'kitchen-a'},
    );
    expect(out.map((s) => s.id), ['1']);
  });

  test('matches by staff id, not by name (two staff share a name)', () {
    final out = withoutKitchenShifts(
      [_s('1', 'cashier-juan'), _s('2', 'kitchen-juan')],
      {'kitchen-juan'},
    );
    expect(out.map((s) => s.id), ['1']);
  });

  test('keeps a shift whose staff is unknown (never hide cash shifts)', () {
    final out = withoutKitchenShifts([_s('1', 'unknown')], <String>{});
    expect(out.map((s) => s.id), ['1']);
  });

  test('empty kitchen set keeps everything, order preserved', () {
    final out = withoutKitchenShifts(
      [_s('1', 'a'), _s('2', 'b'), _s('3', 'c')],
      <String>{},
    );
    expect(out.map((s) => s.id), ['1', '2', '3']);
  });
}