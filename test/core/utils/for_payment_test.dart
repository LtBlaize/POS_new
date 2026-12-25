import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/order.dart';
import 'package:fluxpoint/core/utils/for_payment.dart';

void main() {
  Order order(
    String id, {
    DateTime? billedOutAt,
    DateTime? paidAt,
    OrderStatus status = OrderStatus.pending,
  }) => Order(
    id: id,
    businessId: 'b1',
    orderNumber: 1,
    subtotal: 100,
    totalAmount: 100,
    status: status,
    billedOutAt: billedOutAt,
    paidAt: paidAt,
    createdAt: DateTime(2026, 12, 26, 12),
  );

  final early = DateTime(2026, 12, 26, 13);
  final late = DateTime(2026, 12, 26, 14);

  test('lists only unpaid billed-out bills, longest waiting first', () {
    final list = forPaymentBills([
      order('late', billedOutAt: late),
      order('open'),
      order('paid', billedOutAt: early, paidAt: late),
      order('void', billedOutAt: early, status: OrderStatus.cancelled),
      order('early', billedOutAt: early),
    ]);
    expect(list.map((o) => o.id), ['early', 'late']);
  });
}
