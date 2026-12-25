import '../models/order.dart';

/// Bills sent to the cashier and still unpaid, longest waiting first.
List<Order> forPaymentBills(Iterable<Order> orders) =>
    orders.where((o) => o.isOpenTicket && o.billedOutAt != null).toList()
      ..sort((a, b) => a.billedOutAt!.compareTo(b.billedOutAt!));
