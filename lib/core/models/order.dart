// lib/core/models/order.dart
import 'cart_item.dart';

enum OrderType { walkIn, takeOut, delivery }

enum OrderStatus { pending, preparing, ready, completed, cancelled }

enum PaymentMethod { cash, card, gcash, maya, credit }

extension OrderTypeX on OrderType {
  String get value => switch (this) {
    OrderType.walkIn => 'walk_in',
    OrderType.takeOut => 'takeout',
    OrderType.delivery => 'delivery',
  };
  static OrderType fromString(String v) => switch (v) {
    'takeout' || 'take_out' => OrderType.takeOut,
    'delivery' => OrderType.delivery,
    _ => OrderType.walkIn,
  };
}

extension OrderStatusX on OrderStatus {
  String get value => switch (this) {
    OrderStatus.pending => 'pending',
    OrderStatus.preparing => 'preparing',
    OrderStatus.ready => 'ready',
    OrderStatus.completed => 'completed',
    OrderStatus.cancelled => 'cancelled',
  };
  static OrderStatus fromString(String v) => switch (v) {
    'preparing' => OrderStatus.preparing,
    'ready' => OrderStatus.ready,
    'completed' => OrderStatus.completed,
    'cancelled' => OrderStatus.cancelled,
    _ => OrderStatus.pending,
  };
}

extension PaymentMethodX on PaymentMethod {
  String get value => switch (this) {
    PaymentMethod.cash => 'cash',
    PaymentMethod.card => 'card',
    PaymentMethod.gcash => 'gcash',
    PaymentMethod.maya => 'maya',
    PaymentMethod.credit => 'credit',
  };
  static PaymentMethod fromString(String v) => switch (v) {
    'card' => PaymentMethod.card,
    'gcash' => PaymentMethod.gcash,
    'maya' => PaymentMethod.maya,
    'credit' => PaymentMethod.credit,
    _ => PaymentMethod.cash,
  };
}

class Order {
  final String id;
  final String businessId;
  final String? tableId;
  final String? cashierId;
  final String? shiftId;
  final int orderNumber;
  final OrderType orderType;
  final OrderStatus status;
  final double subtotal;
  final double taxAmount;
  final double discountAmount;
  final double tipAmount;
  final double totalAmount;
  final PaymentMethod? paymentMethod;
  final double? amountTendered;
  final double? changeAmount;
  final String? referenceNumber;
  final bool isSplitPayment;
  final String? customerName;
  final String? notes;
  final DateTime? paidAt;
  final DateTime createdAt;

  /// Samgyup: the dining session this bill belongs to (null for other orders).
  final String? samgyupSessionId;

  /// When the bill was sent to the cashier. Null until Bill Out.
  final DateTime? billedOutAt;

  // Local-only: populated from order_items join
  final List<CartItem> items;

  const Order({
    required this.id,
    required this.businessId,
    this.tableId,
    this.cashierId,
    this.shiftId,
    required this.orderNumber,
    this.orderType = OrderType.walkIn,
    this.status = OrderStatus.pending,
    required this.subtotal,
    this.taxAmount = 0,
    this.discountAmount = 0,
    this.tipAmount = 0,
    required this.totalAmount,
    this.paymentMethod,
    this.amountTendered,
    this.changeAmount,
    this.referenceNumber,
    this.isSplitPayment = false,
    this.customerName,
    this.notes,
    this.paidAt,
    required this.createdAt,
    this.samgyupSessionId,
    this.billedOutAt,
    this.items = const [],
  });

  double get total => totalAmount;

  /// Formatted order number for display (e.g. "#0042").
  String get displayNumber => formatOrderNumber(orderNumber);

  /// Unpaid and not cancelled = an open ticket.
  bool get isOpenTicket => paidAt == null && status != OrderStatus.cancelled;

  /// An open ticket that still keeps its table busy. A billed-out bill is
  /// still owed, but it waits at the cashier and no longer holds the table.
  bool get holdsTable => isOpenTicket && billedOutAt == null;

  Order copyWith({
    String? id,
    String? businessId,
    String? tableId,
    String? cashierId,
    String? shiftId,
    int? orderNumber,
    OrderType? orderType,
    OrderStatus? status,
    double? subtotal,
    double? taxAmount,
    double? discountAmount,
    double? tipAmount,
    double? totalAmount,
    PaymentMethod? paymentMethod,
    double? amountTendered,
    double? changeAmount,
    String? referenceNumber,
    bool? isSplitPayment,
    String? customerName,
    String? notes,
    DateTime? paidAt,
    DateTime? createdAt,
    String? samgyupSessionId,
    DateTime? billedOutAt,
    List<CartItem>? items,
  }) {
    return Order(
      id: id ?? this.id,
      businessId: businessId ?? this.businessId,
      tableId: tableId ?? this.tableId,
      cashierId: cashierId ?? this.cashierId,
      shiftId: shiftId ?? this.shiftId,
      orderNumber: orderNumber ?? this.orderNumber,
      orderType: orderType ?? this.orderType,
      status: status ?? this.status,
      subtotal: subtotal ?? this.subtotal,
      taxAmount: taxAmount ?? this.taxAmount,
      discountAmount: discountAmount ?? this.discountAmount,
      tipAmount: tipAmount ?? this.tipAmount,
      totalAmount: totalAmount ?? this.totalAmount,
      paymentMethod: paymentMethod ?? this.paymentMethod,
      amountTendered: amountTendered ?? this.amountTendered,
      changeAmount: changeAmount ?? this.changeAmount,
      referenceNumber: referenceNumber ?? this.referenceNumber,
      isSplitPayment: isSplitPayment ?? this.isSplitPayment,
      customerName: customerName ?? this.customerName,
      notes: notes ?? this.notes,
      paidAt: paidAt ?? this.paidAt,
      createdAt: createdAt ?? this.createdAt,
      samgyupSessionId: samgyupSessionId ?? this.samgyupSessionId,
      billedOutAt: billedOutAt ?? this.billedOutAt,
      items: items ?? this.items,
    );
  }

  factory Order.fromMap(
    Map<String, dynamic> map, {
    List<CartItem> items = const [],
  }) {
    return Order(
      id: map['id'] as String,
      businessId: map['business_id'] as String,
      tableId: map['table_id'] as String?,
      cashierId: map['cashier_id'] as String?,
      shiftId: map['shift_id'] as String?,
      orderNumber: map['order_number'] as int,
      orderType: OrderTypeX.fromString(
        map['order_type'] as String? ?? 'walk_in',
      ),
      status: OrderStatusX.fromString(map['status'] as String? ?? 'pending'),
      subtotal: (map['subtotal'] as num).toDouble(),
      taxAmount: (map['tax_amount'] as num).toDouble(),
      discountAmount: (map['discount_amount'] as num).toDouble(),
      tipAmount: (map['tip_amount'] as num?)?.toDouble() ?? 0.0,
      totalAmount: (map['total_amount'] as num).toDouble(),
      paymentMethod:
          map['payment_method'] != null
              ? PaymentMethodX.fromString(map['payment_method'] as String)
              : null,
      amountTendered: (map['amount_tendered'] as num?)?.toDouble(),
      changeAmount: (map['change_amount'] as num?)?.toDouble(),
      referenceNumber: map['reference_number'] as String?,
      isSplitPayment: map['is_split_payment'] as bool? ?? false,
      customerName: map['customer_name'] as String?,
      notes: map['notes'] as String?,
      paidAt:
          map['paid_at'] != null
              ? DateTime.parse(map['paid_at'] as String).toLocal()
              : null,
      createdAt: DateTime.parse(map['created_at'] as String).toLocal(),
      samgyupSessionId: map['samgyup_session_id'] as String?,
      billedOutAt:
          map['billed_out_at'] != null
              ? DateTime.parse(map['billed_out_at'] as String).toLocal()
              : null,
      items: items,
    );
  }
}

/// Order status derived from its lines' kitchen statuses.
String deriveOrderStatus(Iterable<String> statuses) {
  final s = statuses.toList();
  if (s.isEmpty) return 'pending';
  if (s.every((x) => x == 'served')) return 'completed';
  final open = s.where((x) => x != 'served');
  if (open.any((x) => x == 'pending')) return 'pending';
  if (open.any((x) => x == 'preparing')) return 'preparing';
  return 'ready';
}
String formatOrderNumber(int n) =>
    n >= 1000000000 ? '$n' : n.toString().padLeft(3, '0');