import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/models/order.dart';

void main() {
  Order order({
    DateTime? paidAt,
    DateTime? billedOutAt,
    OrderStatus status = OrderStatus.pending,
  }) => Order(
    id: 'o1',
    businessId: 'b1',
    orderNumber: 1,
    subtotal: 100,
    totalAmount: 100,
    status: status,
    paidAt: paidAt,
    billedOutAt: billedOutAt,
    createdAt: DateTime(2026, 12, 26, 12),
  );

  final later = DateTime(2026, 12, 26, 13);

  test('an unpaid order holds its table', () {
    expect(order().holdsTable, isTrue);
  });

  test('a billed-out order is still open but frees the table', () {
    final o = order(billedOutAt: later);
    expect(o.isOpenTicket, isTrue);
    expect(o.holdsTable, isFalse);
  });

  test('paid and cancelled orders do not hold a table', () {
    expect(order(paidAt: later).holdsTable, isFalse);
    expect(order(status: OrderStatus.cancelled).holdsTable, isFalse);
  });
}
