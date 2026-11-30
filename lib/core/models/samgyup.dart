// lib/core/models/samgyup.dart
//
// Samgyup models. Column names match the Supabase v2 tables and the local
// SQLite v25 tables 1:1, so toMap() is a sync payload as-is. Money is int
// centavos everywhere in this file; convert at the order_items boundary only.

enum SamgyupSessionStatus { open, closed, cancelled }

enum GuestType { adult, child, senior }

enum ClockEventType { start, pause, resume, extend, stop }

T _enumByName<T extends Enum>(List<T> values, Object? name, T fallback) {
  for (final v in values) {
    if (v.name == name) return v;
  }
  return fallback;
}

bool _bool(Object? v, {bool fallback = false}) =>
    v == null ? fallback : (v is bool ? v : v == 1);

DateTime _utc(Object? v) => DateTime.parse(v as String).toUtc();
DateTime? _utcOrNull(Object? v) => v == null ? null : _utc(v);

int pesosToCents(double pesos) => (pesos * 100).round();
double centsToPesos(int cents) => cents / 100;

/// SQLite has no bool: convert bools to 0/1 before a local insert.
Map<String, dynamic> toLocalRow(Map<String, dynamic> m) => {
  for (final e in m.entries) e.key: e.value is bool ? (e.value ? 1 : 0) : e.value,
};

class SamgyupPackage {
  final String id;
  final String businessId;
  final String name;
  final String? description;
  final int priceAdultCents;
  final int? priceChildCents;
  final int? priceSeniorCents;
  final int timeLimitMinutes;
  final int graceMinutes;
  final int overtimeFeeCents;
  final int overtimeBlockMinutes;
  final int sortOrder;
  final bool isActive;
  final int version;

  const SamgyupPackage({
    required this.id,
    required this.businessId,
    required this.name,
    this.description,
    required this.priceAdultCents,
    this.priceChildCents,
    this.priceSeniorCents,
    this.timeLimitMinutes = 90,
    this.graceMinutes = 0,
    this.overtimeFeeCents = 0,
    this.overtimeBlockMinutes = 30,
    this.sortOrder = 0,
    this.isActive = true,
    this.version = 1,
  });

  /// Null = this guest type is not offered on the package.
  int? priceFor(GuestType t) => switch (t) {
    GuestType.adult => priceAdultCents,
    GuestType.child => priceChildCents,
    GuestType.senior => priceSeniorCents,
  };

  factory SamgyupPackage.fromMap(Map<String, dynamic> m) => SamgyupPackage(
    id: m['id'] as String,
    businessId: m['business_id'] as String,
    name: m['name'] as String,
    description: m['description'] as String?,
    priceAdultCents: (m['price_adult_cents'] as num).toInt(),
    priceChildCents: (m['price_child_cents'] as num?)?.toInt(),
    priceSeniorCents: (m['price_senior_cents'] as num?)?.toInt(),
    timeLimitMinutes: (m['time_limit_minutes'] as num?)?.toInt() ?? 90,
    graceMinutes: (m['grace_minutes'] as num?)?.toInt() ?? 0,
    overtimeFeeCents: (m['overtime_fee_cents'] as num?)?.toInt() ?? 0,
    overtimeBlockMinutes: (m['overtime_block_minutes'] as num?)?.toInt() ?? 30,
    sortOrder: (m['sort_order'] as num?)?.toInt() ?? 0,
    isActive: _bool(m['is_active'], fallback: true),
    version: (m['version'] as num?)?.toInt() ?? 1,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'business_id': businessId,
    'name': name,
    'description': description,
    'price_adult_cents': priceAdultCents,
    'price_child_cents': priceChildCents,
    'price_senior_cents': priceSeniorCents,
    'time_limit_minutes': timeLimitMinutes,
    'grace_minutes': graceMinutes,
    'overtime_fee_cents': overtimeFeeCents,
    'overtime_block_minutes': overtimeBlockMinutes,
    'sort_order': sortOrder,
    'is_active': isActive,
  };
}

class SamgyupSession {
  final String id;
  final String businessId;
  final String? tableId;
  final String? orderId;
  final String? staffId;
  final String? staffName;
  final String? shiftId;
  final SamgyupSessionStatus status;
  final DateTime startedAt;
  final DateTime? endedAt;
  final String? notes;
  final int version;

  const SamgyupSession({
    required this.id,
    required this.businessId,
    this.tableId,
    this.orderId,
    this.staffId,
    this.staffName,
    this.shiftId,
    this.status = SamgyupSessionStatus.open,
    required this.startedAt,
    this.endedAt,
    this.notes,
    this.version = 1,
  });

  bool get isOpen => status == SamgyupSessionStatus.open;

  factory SamgyupSession.fromMap(Map<String, dynamic> m) => SamgyupSession(
    id: m['id'] as String,
    businessId: m['business_id'] as String,
    tableId: m['table_id'] as String?,
    orderId: m['order_id'] as String?,
    staffId: m['staff_id'] as String?,
    staffName: m['staff_name'] as String?,
    shiftId: m['shift_id'] as String?,
    status: _enumByName(
      SamgyupSessionStatus.values,
      m['status'],
      SamgyupSessionStatus.open,
    ),
    startedAt: _utc(m['started_at']),
    endedAt: _utcOrNull(m['ended_at']),
    notes: m['notes'] as String?,
    version: (m['version'] as num?)?.toInt() ?? 1,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'business_id': businessId,
    'table_id': tableId,
    'order_id': orderId,
    'staff_id': staffId,
    'staff_name': staffName,
    'shift_id': shiftId,
    'status': status.name,
    'started_at': startedAt.toUtc().toIso8601String(),
    'ended_at': endedAt?.toUtc().toIso8601String(),
    'notes': notes,
  };
}

/// One package assignment for a group of guests. Price and limits are
/// snapshots: editing the package later never changes an existing bill.
class GuestPackage {
  final String id;
  final String businessId;
  final String sessionId;
  final String packageId;
  final String packageName;
  final GuestType guestType;
  final int headCount;
  final int unitPriceCents;
  final int timeLimitMinutes;
  final int graceMinutes;
  final int overtimeFeeCents;
  final int overtimeBlockMinutes;
  final bool isActive;
  final int version;

  const GuestPackage({
    required this.id,
    required this.businessId,
    required this.sessionId,
    required this.packageId,
    required this.packageName,
    required this.guestType,
    required this.headCount,
    required this.unitPriceCents,
    required this.timeLimitMinutes,
    this.graceMinutes = 0,
    this.overtimeFeeCents = 0,
    this.overtimeBlockMinutes = 30,
    this.isActive = true,
    this.version = 1,
  });

  /// Builds an assignment from the package as it is right now.
  /// Throws if the package does not offer [type].
  factory GuestPackage.snapshot({
    required String id,
    required String sessionId,
    required SamgyupPackage package,
    required GuestType type,
    required int headCount,
    int extraLimitMinutes = 0,
  }) {
    final price = package.priceFor(type);
    if (price == null) {
      throw ArgumentError('${package.name} has no ${type.name} price');
    }
    if (headCount <= 0) throw ArgumentError('headCount must be > 0');
    return GuestPackage(
      id: id,
      businessId: package.businessId,
      sessionId: sessionId,
      packageId: package.id,
      packageName: package.name,
      guestType: type,
      headCount: headCount,
      unitPriceCents: price,
      timeLimitMinutes: package.timeLimitMinutes + extraLimitMinutes,
      graceMinutes: package.graceMinutes,
      overtimeFeeCents: package.overtimeFeeCents,
      overtimeBlockMinutes: package.overtimeBlockMinutes,
    );
  }

  int get lineCents => unitPriceCents * headCount;

  factory GuestPackage.fromMap(Map<String, dynamic> m) => GuestPackage(
    id: m['id'] as String,
    businessId: m['business_id'] as String,
    sessionId: m['session_id'] as String,
    packageId: m['package_id'] as String,
    packageName: m['package_name'] as String,
    guestType: _enumByName(GuestType.values, m['guest_type'], GuestType.adult),
    headCount: (m['head_count'] as num).toInt(),
    unitPriceCents: (m['unit_price_cents'] as num).toInt(),
    timeLimitMinutes: (m['time_limit_minutes'] as num).toInt(),
    graceMinutes: (m['grace_minutes'] as num?)?.toInt() ?? 0,
    overtimeFeeCents: (m['overtime_fee_cents'] as num?)?.toInt() ?? 0,
    overtimeBlockMinutes: (m['overtime_block_minutes'] as num?)?.toInt() ?? 30,
    isActive: _bool(m['is_active'], fallback: true),
    version: (m['version'] as num?)?.toInt() ?? 1,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'business_id': businessId,
    'session_id': sessionId,
    'package_id': packageId,
    'package_name': packageName,
    'guest_type': guestType.name,
    'head_count': headCount,
    'unit_price_cents': unitPriceCents,
    'time_limit_minutes': timeLimitMinutes,
    'grace_minutes': graceMinutes,
    'overtime_fee_cents': overtimeFeeCents,
    'overtime_block_minutes': overtimeBlockMinutes,
    'is_active': isActive,
  };
}

class ClockEvent {
  final String id;
  final String businessId;
  final String sessionId;
  final ClockEventType type;
  final int? minutes; // extend only
  final DateTime occurredAt;
  final String? staffId;
  final String? note;

  const ClockEvent({
    required this.id,
    required this.businessId,
    required this.sessionId,
    required this.type,
    this.minutes,
    required this.occurredAt,
    this.staffId,
    this.note,
  });

  factory ClockEvent.fromMap(Map<String, dynamic> m) => ClockEvent(
    id: m['id'] as String,
    businessId: m['business_id'] as String,
    sessionId: m['session_id'] as String,
    type: ClockEventType.values.firstWhere(
      (t) => t.name == m['event_type'],
      orElse: () => throw FormatException(
        'Unknown clock event_type: ${m['event_type']}',
      ),
    ),
    minutes: (m['minutes'] as num?)?.toInt(),
    occurredAt: _utc(m['occurred_at']),
    staffId: m['staff_id'] as String?,
    note: m['note'] as String?,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'business_id': businessId,
    'session_id': sessionId,
    'event_type': type.name,
    'minutes': minutes,
    'occurred_at': occurredAt.toUtc().toIso8601String(),
    'staff_id': staffId,
    'note': note,
  };
}

class Refill {
  final String id;
  final String businessId;
  final String sessionId;
  final String? orderId;
  final String? orderItemId;
  final String productId;
  final String? variantId;
  final String productName;
  final int quantity;
  final String? staffId;
  final DateTime createdAt;

  const Refill({
    required this.id,
    required this.businessId,
    required this.sessionId,
    this.orderId,
    this.orderItemId,
    required this.productId,
    this.variantId,
    required this.productName,
    required this.quantity,
    this.staffId,
    required this.createdAt,
  });

  factory Refill.fromMap(Map<String, dynamic> m) => Refill(
    id: m['id'] as String,
    businessId: m['business_id'] as String,
    sessionId: m['session_id'] as String,
    orderId: m['order_id'] as String?,
    orderItemId: m['order_item_id'] as String?,
    productId: m['product_id'] as String,
    variantId: m['variant_id'] as String?,
    productName: m['product_name'] as String,
    quantity: (m['quantity'] as num).toInt(),
    staffId: m['staff_id'] as String?,
    createdAt: _utc(m['created_at']),
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'business_id': businessId,
    'session_id': sessionId,
    'order_id': orderId,
    'order_item_id': orderItemId,
    'product_id': productId,
    'variant_id': variantId,
    'product_name': productName,
    'quantity': quantity,
    'staff_id': staffId,
    'created_at': createdAt.toUtc().toIso8601String(),
  };
}