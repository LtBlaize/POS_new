// lib/core/services/samgyup_service.dart
//
// Samgyup business logic on top of the existing order, checkout, inventory
// and sync machinery. No second POS: every bill line is a normal order_items
// row (line_kind package / overtime / refill).
//
// Lifecycle
//   startSession      order (package lines) + session + guests + start event
//                     in the local DB + ONE queued samgyup_start_session
//   pause/resume/extend   clock events (append-only)
//   refill            allowance check -> addToTab(100%-discount line) -> refill row
//   stopAndBill       stop event + one 'overtime' line per guest package
//   paymentBlockReason    gate used by CheckoutService before taking payment
//   closeAfterPayment     after a confirmed payment; NEVER closes the session
//   endDining             the only way a session completes (explicit, nothing owed)
//
// The session stays OPEN until dining is explicitly ended, so the
// one-open-session-per-table index keeps the table reserved.
//
// Prepaid dining
//   * Paying a bill never closes the session, whether the timer is running
//     or stopped. Only endDining (or a void/cancel) ends it.
//   * Stopping the timer does not stop included refills; they stay available
//     while the session is open.
//   * A paid bill is never edited. Anything added afterwards (refills, add-ons,
//     overtime) goes on a NEW bill linked by orders.samgyup_session_id; the
//     session keeps pointing at its first bill.
//   * endDining closes a stopped session once nothing is owed.
//
// NOTE: late arrivals (addGuestPackage) share the session clock, exactly as
// samgyup_clock.dart computes it (one clock, overtime per guest package).

import 'package:fluxpoint/shared/table_label.dart';
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../features/auth/auth_provider.dart';
import '../../features/settings/settings_provider.dart';
import '../../features/tables/table_provider.dart';
import '../models/cart_item.dart';
import '../models/order.dart';
import '../models/product.dart';
import '../models/product_variant.dart';
import '../models/samgyup.dart';
import '../models/staff.dart';
import '../providers/app_context_provider.dart';
import '../providers/order_provider.dart';
import '../providers/shift_provider.dart';
import '../providers/staff_provider.dart';
import '../utils/money.dart';
import '../utils/samgyup_clock.dart';
import '../utils/session_bill_plan.dart';
import '../utils/trusted_clock.dart';
import 'audit_service.dart';
import 'checkout_service.dart';
import 'connectivity_service.dart';
import 'event_bus.dart';
import 'local_db_service.dart';
import 'samgyup_repository.dart';
import 'sync_queue_service.dart';

/// One product + quantity in a refill basket.
class RefillLine {
  final Product product;
  final ProductVariant? variant;
  final int quantity;
  const RefillLine({
    required this.product,
    this.variant,
    required this.quantity,
  });
}

final samgyupServiceProvider = Provider<SamgyupService>(
  (ref) => SamgyupService(ref),
);

/// Message is safe to show to staff as-is.
class SamgyupException implements Exception {
  final String message;
  const SamgyupException(this.message);
  @override
  String toString() => message;
}

/// The refill reached the bill (and kitchen) but its allowance row could not
/// be saved. The food was sent: never report this to a guest as rejected.
class RefillUncountedException extends SamgyupException {
  const RefillUncountedException(super.message);
}

/// The add-to-bill failed AFTER the lines may already have landed, so we
/// cannot tell whether the kitchen got the order. Needs manual reconciliation.
class RefillOutcomeUnknownException extends SamgyupException {
  const RefillOutcomeUnknownException(super.message);
}

class GuestSelection {
  final SamgyupPackage package;
  final GuestType type;
  final int headCount;
  const GuestSelection({
    required this.package,
    required this.type,
    required this.headCount,
  });
}

class RefillAllowance {
  /// Some guest package in this session includes the product.
  final bool included;
  final bool unlimited;
  final int allowed; // meaningful only when !unlimited
  final int used;
  const RefillAllowance({
    required this.included,
    required this.unlimited,
    required this.allowed,
    required this.used,
  });

  /// null = unlimited.
  int? get remaining =>
      !included ? 0 : (unlimited ? null : (allowed - used).clamp(0, 1 << 30));
}

class RefillResult {
  final int round;
  final bool pendingSync;
  const RefillResult({required this.round, required this.pendingSync});
}

class StopAndBillResult {
  final int overtimeCents;
  final bool waived;
  const StopAndBillResult({required this.overtimeCents, required this.waived});
}

/// Where an add-to-bill must go when the bill it was aimed at is already paid.
class FollowUpTarget {
  final SamgyupSession session;

  /// The session's unpaid bill to add to, or null when a new bill is needed.
  final String? existingOrderId;
  const FollowUpTarget(this.session, this.existingOrderId);
}

/// What has been paid and what is still owed on a session.
class SessionBillSummary {
  final int paidCents;
  final int dueCents;
  final String? openBillId;
  const SessionBillSummary({
    required this.paidCents,
    required this.dueCents,
    required this.openBillId,
  });
}

class _OvertimeDue {
  final GuestPackage guest;
  final int blocks;
  const _OvertimeDue(this.guest, this.blocks);
}

class SamgyupService {
  final Ref _ref;
  SamgyupService(this._ref);

  SamgyupRepository get _repo => _ref.read(samgyupRepositoryProvider);

  // Check trusted_clock.dart: adjust this one helper if the API differs.
  DateTime _now() => TrustedClock.now().toUtc();

  String _businessId() {
    final id = _ref.read(activeBusinessIdProvider);
    if (id == null) throw const SamgyupException('No business profile found.');
    return id;
  }

  StaffMember _staff() {
    final s = _ref.read(activeStaffProvider);
    if (s == null) throw const SamgyupException('Unlock with your PIN first.');
    return s;
  }

  bool get _hasKitchen =>
      _ref.read(featureManagerProvider).hasFeature('kitchen');

  Future<SamgyupSession> _openSession(String sessionId) async {
    final s = await _repo.sessionById(sessionId);
    if (s == null) {
      throw const SamgyupException('Session not found on this device.');
    }
    if (!s.isOpen) throw const SamgyupException('This session is already closed.');
    return s;
  }

  String _orderIdOf(SamgyupSession s) =>
      s.orderId ?? (throw const SamgyupException('Session has no bill yet.'));

  static String _typeLabel(GuestType t) => switch (t) {
    GuestType.adult => 'Adult',
    GuestType.child => 'Child',
    GuestType.senior => 'Senior',
  };

  CartItem _packageLine(GuestPackage g) => CartItem.service(
    lineKind: 'package',
    guestPackageId: g.id,
    name: '${g.packageName} · ${_typeLabel(g.guestType)}',
    unitPrice: Money(g.unitPriceCents).toPesos(),
    quantity: g.headCount,
  );

  /// Writes are local-first; this refreshes the UI and nudges the queue.
  Future<void> _afterWrite(String sessionId) async {
    _ref.read(samgyupRevisionProvider.notifier).state++;
    EventBus.instance.emit(AppEvents.samgyupSessionChanged, {
      'session_id': sessionId,
    });
    try {
      _ref.read(pendingQueueCountProvider.notifier).state =
          await _ref.read(localDbServiceProvider).pendingQueueCount();
    } catch (_) {}
    if (_ref.read(isOnlineProvider)) {
      unawaited(_ref.read(syncQueueServiceProvider).flushQueue());
    }
  }

  void _audit(
    String type,
    String description,
    String sessionId, [
    Map<String, dynamic>? metadata,
    StaffMember? authorisedBy,
  ]) {
    unawaited(
      _ref
          .read(auditServiceProvider)
          .log(
            actionType: type,
            description: description,
            entityType: 'samgyup_session',
            entityId: sessionId,
            authorisedBy: authorisedBy,
            metadata: metadata,
          ),
    );
  }

  // ── Start ──────────────────────────────────────────────────────────────

  Future<SamgyupSession> startSession({
    required String tableName,
    required List<GuestSelection> guests,
    String? notes,
  }) async {
    if (guests.isEmpty) {
      throw const SamgyupException('Add at least one guest and package.');
    }
    final businessId = _businessId();
    final staff = _staff();
    if (!_ref.read(featureManagerProvider).isSamgyupMode) {
      throw const SamgyupException('Samgyup mode is not enabled.');
    }

    final tables = _ref.read(tableProvider);
    final tableId = tables.uuidForTable(tableName);
    if (tableId == null) throw SamgyupException('${tableLabel(tableName)} not found.');
    final entry = tables.tables.where((t) => t.name == tableName).firstOrNull;
    if (entry?.status == TableStatus.occupied ||
        await _repo.openSessionForTable(tableId) != null) {
      throw SamgyupException('${tableLabel(tableName)} is already in use.');
    }

    final sessionId = const Uuid().v4();
    final gps = <GuestPackage>[];
    for (final g in guests) {
      try {
        gps.add(
          GuestPackage.snapshot(
            id: const Uuid().v4(),
            sessionId: sessionId,
            package: g.package,
            type: g.type,
            headCount: g.headCount,
          ),
        );
      } on ArgumentError catch (e) {
        throw SamgyupException('${e.message}');
      }
    }

    String? shiftId;
    try {
      shiftId = await _ref.read(currentShiftProvider.notifier).resolveShiftIdForSale();
    } catch (e) {
      debugPrint('[Samgyup] shift lookup failed, session unstamped: $e');
    }

    final Order order;
    try {
      order = await _ref
          .read(orderServiceProvider)
          .placeOrder(
            businessId: businessId,
            items: [for (final g in gps) _packageLine(g)],
            tableId: tableId,
            taxRate: _ref.read(businessConfigProvider)?.taxRate ?? 0.0,
            cashierId: staff.id,
            shiftId: shiftId,
          );
    } catch (e) {
      if (e.toString().contains('orders_one_open_per_table_uidx')) {
        unawaited(_ref.read(tableProvider.notifier).refresh());
        throw SamgyupException(
          '${tableLabel(tableName)} was just opened on another device. '
          'Tap it again to see the running session.',
        );
      }
      rethrow;
    }

    final startedAt = _now();
    final session = SamgyupSession(
      id: sessionId,
      businessId: businessId,
      tableId: tableId,
      orderId: order.id,
      staffId: staff.id,
      staffName: staff.name,
      shiftId: shiftId,
      startedAt: startedAt,
      notes: notes,
    );
    final startEvent = ClockEvent(
      id: const Uuid().v4(),
      businessId: businessId,
      sessionId: sessionId,
      type: ClockEventType.start,
      occurredAt: startedAt,
      staffId: staff.id,
    );

    try {
      await _repo.startSession(
        session: session,
        guests: gps,
        startEvent: startEvent,
      );
    } catch (e) {
      // Don't leave a package-only order behind with no session.
      try {
        await _ref
            .read(orderServiceProvider)
            .updateStatus(order.id, OrderStatus.cancelled);
      } catch (_) {}
      rethrow;
    }

    _ref.read(tableProvider.notifier).occupyTable(tableName, order.id);
    await _afterWrite(sessionId);
    _audit(
      AuditAction.samgyupSession,
      'Started Samgyup session at ${tableLabel(tableName)} '
      '(${gps.fold<int>(0, (s, g) => s + g.headCount)} guests)',
      sessionId,
      {
        'table': tableName,
        'order_id': order.id,
        'guests': [for (final g in gps) g.toMap()],
      },
    );
    return session;
  }

  /// Late arrivals: new guest package + its bill line.
  Future<GuestPackage> addGuestPackage({
    required String sessionId,
    required SamgyupPackage package,
    required GuestType type,
    required int headCount,
  }) async {
    final session = await _openSession(sessionId);
    final orderId = _orderIdOf(session);
    final clock = computeClock(await _repo.clockEvents(sessionId), _now());
    if (clock.stopped) {
      throw const SamgyupException(
        'The timer has ended. Start a new session for new guests.',
      );
    }

    final GuestPackage g;
    try {
      g = GuestPackage.snapshot(
        id: const Uuid().v4(),
        sessionId: sessionId,
        package: package,
        type: type,
        headCount: headCount,
      );
    } on ArgumentError catch (e) {
      throw SamgyupException('${e.message}');
    }

    await _repo.addGuestPackage(g, orderId: orderId);
    final res = await _ref
        .read(checkoutServiceProvider)
        .addToTab(
          orderId: orderId,
          hasKitchen: _hasKitchen,
          items: [_packageLine(g)],
          clearCart: false,
        );
    if (res.status == CheckoutStatus.error) {
      // Undo: an inactive guest package never charges overtime.
      await _repo.deactivateGuestPackage(g.id, orderId: orderId);
      await _afterWrite(sessionId);
      throw SamgyupException(res.errorMessage ?? 'Could not add the package.');
    }
    await _afterWrite(sessionId);
    _audit(
      AuditAction.samgyupSession,
      'Added ${g.headCount} × ${g.packageName} (${_typeLabel(g.guestType)})',
      sessionId,
      g.toMap(),
    );
    return g;
  }

  // ── Clock ──────────────────────────────────────────────────────────────

  Future<void> pause(String sessionId, {String? note}) =>
      _clock(sessionId, ClockEventType.pause, note: note);

  Future<void> resume(String sessionId, {String? note}) =>
      _clock(sessionId, ClockEventType.resume, note: note);

  Future<void> extend(String sessionId, int minutes, {String? note}) =>
      _clock(sessionId, ClockEventType.extend, minutes: minutes, note: note);

  Future<void> _clock(
    String sessionId,
    ClockEventType type, {
    int? minutes,
    String? note,
  }) async {
    final session = await _openSession(sessionId);
    final staff = _staff();
    final now = _now();
    final state = computeClock(await _repo.clockEvents(sessionId), now);

    if (type == ClockEventType.pause && !state.running) {
      throw const SamgyupException('The timer is not running.');
    }
    if (type == ClockEventType.resume && !state.paused) {
      throw const SamgyupException('The timer is not paused.');
    }
    if (type == ClockEventType.extend) {
      if (state.startedAt == null || state.stopped) {
        throw const SamgyupException('The timer has already ended.');
      }
      if (minutes == null || minutes <= 0) {
        throw const SamgyupException('Enter the extra minutes.');
      }
    }
    if (type == ClockEventType.stop &&
        (state.startedAt == null || state.stopped)) {
      throw const SamgyupException('The timer is not active.');
    }
    if (type == ClockEventType.start) {
      throw const SamgyupException('The timer starts with the session.');
    }

    await _repo.addClockEvent(
      ClockEvent(
        id: const Uuid().v4(),
        businessId: session.businessId,
        sessionId: sessionId,
        type: type,
        minutes: type == ClockEventType.extend ? minutes : null,
        occurredAt: now,
        staffId: staff.id,
        note: note,
      ),
      orderId: session.orderId,
    );
    _ref.read(samgyupRevisionProvider.notifier).state++;
    EventBus.instance.emit(AppEvents.samgyupClockChanged, {
      'session_id': sessionId,
    });
    await _afterWrite(sessionId);
    _audit(
      AuditAction.samgyupClock,
      'Timer ${type.name}'
      '${minutes != null ? ' +$minutes min' : ''}',
      sessionId,
      {'event': type.name, 'minutes': minutes, 'note': note},
    );
  }
    final Map<String, Future<void>> _locks = {};

  /// Runs [job] after any earlier job with the same [key] has finished.
  Future<T> _serial<T>(String key, Future<T> Function() job) async {
    final prev = _locks[key] ?? Future<void>.value();
    final done = Completer<void>();
    final mine = done.future;
    _locks[key] = mine;
    try {
      await prev;
      return await job();
    } finally {
      done.complete();
      if (identical(_locks[key], mine)) _locks.remove(key);
    }
  }

  // ── Refills ────────────────────────────────────────────────────────────

  Future<RefillAllowance> allowance(String sessionId, String productId) async {
    final session = await _repo.sessionById(sessionId);
    if (session == null) {
      return const RefillAllowance(
        included: false,
        unlimited: false,
        allowed: 0,
        used: 0,
      );
    }
    final items = await _repo.activeItemsForProduct(
      session.businessId,
      productId,
    );
    final byPackage = {for (final i in items) i.packageId: i};
    var included = false, unlimited = false, allowed = 0;
    for (final g in await _repo.guestPackages(sessionId)) {
      if (!g.isActive) continue;
      final item = byPackage[g.packageId];
      if (item == null) continue;
      included = true;
      if (item.maxPerHead == null) {
        unlimited = true;
      } else {
        allowed += item.maxPerHead! * g.headCount;
      }
    }
    final used = (await _repo.refills(sessionId))
        .where((r) => r.productId == productId)
        .fold<int>(0, (s, r) => s + r.quantity);
    return RefillAllowance(
      included: included,
      unlimited: unlimited,
      allowed: allowed,
      used: used,
    );
  }

  Future<RefillResult> refill({
    required String sessionId,
    required Product product,
    ProductVariant? variant,
    int quantity = 1,
  }) => _serial(
    sessionId,
    () => _refill(
      sessionId: sessionId,
      product: product,
      variant: variant,
      quantity: quantity,
    ),
  );

  Future<RefillResult> _refill({
    required String sessionId,
    required Product product,
    ProductVariant? variant,
    int quantity = 1,
  }) async {
    if (quantity <= 0) throw const SamgyupException('Quantity must be 1 or more.');
    final session = await _openSession(sessionId);
    final orderId = _orderIdOf(session);
    final staff = _staff();
    // Included refills stay available while the session is open, even after
    // the timer is stopped.

    final a = await allowance(sessionId, product.id);
    if (!a.included) {
      throw SamgyupException(
        '${product.name} is not part of these guests\' packages. '
        'Add it as an à la carte item.',
      );
    }
    final left = a.remaining;
    if (left != null && quantity > left) {
      throw SamgyupException(
        left == 0
            ? '${product.name} limit reached for this table.'
            : 'Only $left more ${product.name} allowed for this table.',
      );
    }

    final res = await _ref
        .read(checkoutServiceProvider)
        .addToTab(
          orderId: orderId,
          hasKitchen: _hasKitchen,
          items: [
            CartItem.refill(product: product, variant: variant, quantity: quantity),
          ],
          clearCart: false,
        );
    if (res.status == CheckoutStatus.error) {
      if (res.outcomeUnknown) {
        throw RefillOutcomeUnknownException(
          res.errorMessage ?? 'Could not confirm the refill was sent.',
        );
      }
      throw SamgyupException(res.errorMessage ?? 'Could not send the refill.');
    }

    try {
      await _repo.addRefill(
        Refill(
          id: const Uuid().v4(),
          businessId: session.businessId,
          sessionId: sessionId,
          orderId: res.billId ?? orderId,
          productId: product.id,
          variantId: variant?.id,
          productName: product.name,
          quantity: quantity,
          staffId: staff.id,
          createdAt: _now(),
        ),
      );
    } catch (e) {
      debugPrint('[Samgyup] refill row failed after bill line landed: $e');
      throw const RefillUncountedException(
        'The refill was sent, but it could not be counted against the limit. '
        'Tell a manager.',
      );
    }
    await _afterWrite(sessionId);
    _audit(
      AuditAction.samgyupRefill,
      'Refill $quantity× ${product.name}',
      sessionId,
      {'product_id': product.id, 'quantity': quantity},
    );
    return RefillResult(round: res.round ?? 0, pendingSync: res.pendingSync);
  }

  /// Sends several refills as ONE kitchen round. Every line is checked
  /// against its allowance first; if any line fails, nothing is sent.
  Future<RefillResult> refillBatch({
    required String sessionId,
    required List<RefillLine> lines,
    /// True for a QR request: it may arrive while the screen is PIN locked,
    /// so it is recorded against the staff member who opened the session.
    bool fromGuest = false,
  }) => _serial(
    sessionId,
    () => _refillBatch(
      sessionId: sessionId,
      lines: lines,
      fromGuest: fromGuest,
    ),
  );

  Future<RefillResult> _refillBatch({
    required String sessionId,
    required List<RefillLine> lines,
    required bool fromGuest,
  }) async {
    if (lines.isEmpty) throw const SamgyupException('Nothing to send.');
    final session = await _openSession(sessionId);
    final orderId = _orderIdOf(session);
    final staffId =
        fromGuest
            ? (_ref.read(activeStaffProvider)?.id ?? session.staffId)
            : _staff().id;
    // Included refills stay available while the session is open, even after
    // the timer is stopped.

    // Validate every line before anything is written.
    for (final l in lines) {
      if (l.quantity <= 0) {
        throw SamgyupException('${l.product.name}: quantity must be 1 or more.');
      }
      final a = await allowance(sessionId, l.product.id);
      if (!a.included) {
        throw SamgyupException(
          '${l.product.name} is not part of these guests\' packages.',
        );
      }
      final left = a.remaining;
      if (left != null && l.quantity > left) {
        throw SamgyupException(
          left == 0
              ? '${l.product.name} limit reached for this table.'
              : 'Only $left more ${l.product.name} allowed for this table.',
        );
      }
    }

    final res = await _ref
        .read(checkoutServiceProvider)
        .addToTab(
          orderId: orderId,
          hasKitchen: _hasKitchen,
          items: [
            for (final l in lines)
              CartItem.refill(
                product: l.product,
                variant: l.variant,
                quantity: l.quantity,
              ),
          ],
          clearCart: false,
        );
    if (res.status == CheckoutStatus.error) {
      if (res.outcomeUnknown) {
        throw RefillOutcomeUnknownException(
          res.errorMessage ?? 'Could not confirm the refills were sent.',
        );
      }
      throw SamgyupException(res.errorMessage ?? 'Could not send the refills.');
    }

    try {
      for (final l in lines) {
        await _repo.addRefill(
          Refill(
            id: const Uuid().v4(),
            businessId: session.businessId,
            sessionId: sessionId,
            orderId: res.billId ?? orderId,
            productId: l.product.id,
            variantId: l.variant?.id,
            productName: l.product.name,
            quantity: l.quantity,
            staffId: staffId,
            createdAt: _now(),
          ),
        );
      }
    } catch (e) {
      debugPrint('[Samgyup] refill rows failed after bill lines landed: $e');
      throw const RefillUncountedException(
        'The refills were sent, but could not be counted against the limit. '
        'Tell a manager.',
      );
    }
    await _afterWrite(sessionId);
    _audit(
      AuditAction.samgyupRefill,
      'Refill basket: ${lines.map((l) => '${l.quantity}x ${l.product.name}').join(', ')}',
      sessionId,
      {
        'items': [
          for (final l in lines)
            {'product_id': l.product.id, 'quantity': l.quantity},
        ],
      },
    );
    return RefillResult(round: res.round ?? 0, pendingSync: res.pendingSync);
  }

  // ── Stop and bill ──────────────────────────────────────────────────────

  List<_OvertimeDue> _overtimeDue(
    List<GuestPackage> guests,
    ClockState clock,
    Set<String> alreadyBilled,
  ) {
    final due = <_OvertimeDue>[];
    for (final g in guests) {
      if (!g.isActive || alreadyBilled.contains(g.id)) continue;
      if (g.overtimeFeeCents <= 0) continue;
      final blocks = overtimeBlocks(g, clock);
      if (blocks > 0) due.add(_OvertimeDue(g, blocks));
    }
    return due;
  }

  /// Stops the clock (if running) and adds one overtime line per guest
  /// package. Safe to run again after a failure: it only adds what is missing.
  /// [waiveOvertime] adds the lines at 100% discount so the waiver is on the
  /// bill and in the audit log. The caller must have checked permission and
  /// pass the approving manager as [authorisedBy].
  Future<StopAndBillResult> stopAndBill(
    String sessionId, {
    bool waiveOvertime = false,
    String? waiveReason,
    StaffMember? authorisedBy,
  }) async {
    final session = await _openSession(sessionId);
    final orderId = _orderIdOf(session);

    var events = await _repo.clockEvents(sessionId);
    var clock = computeClock(events, _now());
    if (clock.startedAt == null) {
      throw const SamgyupException('The timer never started.');
    }
    if (!clock.stopped) {
      await _clock(sessionId, ClockEventType.stop);
      events = await _repo.clockEvents(sessionId);
      clock = computeClock(events, _now());
    }

    final guests = await _repo.guestPackages(sessionId);
    final billed = await _repo.overtimeGuestPackageIdsForSession(session);
    final due = _overtimeDue(guests, clock, billed);

    var totalCents = 0;
    if (due.isNotEmpty) {
      final lines = <CartItem>[];
      for (final d in due) {
        final g = d.guest;
        final perHead = d.blocks * g.overtimeFeeCents;
        totalCents += perHead * g.headCount;
        lines.add(
          CartItem.service(
            lineKind: 'overtime',
            guestPackageId: g.id,
            name:
                'Overtime · ${g.packageName} '
                '(${d.blocks} × ${g.overtimeBlockMinutes} min)',
            unitPrice: Money(perHead).toPesos(),
            quantity: g.headCount,
            discountAmount: waiveOvertime ? 100 : 0,
            discountType:
                waiveOvertime ? DiscountType.percentage : DiscountType.fixed,
          ),
        );
      }
      final res = await _ref
          .read(checkoutServiceProvider)
          .addToTab(
            orderId: orderId,
            hasKitchen: _hasKitchen,
            items: lines,
            clearCart: false,
          );
      if (res.status == CheckoutStatus.error) {
        throw SamgyupException(
          res.errorMessage ??
              'The timer stopped but overtime could not be added. '
                  'Tap Stop & bill again.',
        );
      }
      _audit(
        AuditAction.samgyupOvertime,
        waiveOvertime
            ? 'Waived overtime ₱${Money(totalCents).toPesosString()}'
            : 'Added overtime ₱${Money(totalCents).toPesosString()}',
        sessionId,
        {
          'overtime_cents': totalCents,
          'waived': waiveOvertime,
          'reason': waiveReason,
        },
        authorisedBy,
      );
    }
    await _afterWrite(sessionId);
    return StopAndBillResult(overtimeCents: totalCents, waived: waiveOvertime);
  }

  // ── Payment gate and closing ───────────────────────────────────────────

  /// Non-null = payment must not proceed; the string is shown to staff.
  Future<String?> paymentBlockReason(String orderId) async {
    final session = await _repo.sessionForBill(orderId);
    if (session == null || !session.isOpen) return null;
    final clock = computeClock(await _repo.clockEvents(session.id), _now());
    // Timer running or paused: this is a prepayment and dining continues, so
    // there is no overtime to collect yet.
    if (clock.startedAt != null && !clock.stopped) return null;
    final due = _overtimeDue(
      await _repo.guestPackages(session.id),
      clock,
      await _repo.overtimeGuestPackageIdsForSession(session),
    );
    if (due.isNotEmpty) {
      return 'Overtime has not been added to the bill yet. '
          'Tap "Stop & bill" on the table first.';
    }
    return null;
  }

  /// A brand-new order must not be created on a table that has a session.
  Future<String?> newOrderBlockReason(String tableId) async {
    if (await _repo.openSessionForTable(tableId) == null) return null;
    return 'This table has an active Samgyup session. Open the table and use '
        '"Add to tab" so the items go on the same bill.';
  }

  /// Call after a CONFIRMED payment. Never throws.
  ///
  /// Paying NEVER ends a session (payment and occupancy are independent).
  /// The session is completed only by [endDining], which also requires the
  /// timer stopped and every bill settled. The name is kept for callers.
  ///
  /// Returns true when the bill belongs to a session that is still open, so
  /// the caller must keep the table occupied. False when there is no open
  /// session for this bill.
  Future<bool> closeAfterPayment(String orderId) async {
    try {
      final s = await _repo.sessionForBill(orderId);
      if (s == null || !s.isOpen) return false;
      await _afterWrite(s.id); // bill is paid; refresh sheets and tiles
      return true;
    } catch (e) {
      debugPrint('[Samgyup] afterPayment refresh failed (non-fatal): $e');
      return false;
    }
  }

  // ── Prepaid dining: follow-up bills and ending ─────────────────────────

  /// Called before an add-to-bill. Null = append to [orderId] as usual.
  /// Non-null = [orderId] is a PAID bill of an open session, so the lines go
  /// to the session's unpaid bill, or to a new one.
  Future<FollowUpTarget?> followUpTargetFor(String orderId) async {
    final session = await _repo.sessionForBill(orderId);
    if (session == null || !session.isOpen) return null;
    final bills = await _repo.billsForSession(session);
    final asked = bills.where((b) => b.id == orderId).firstOrNull;
    if (asked == null || asked.isOpen || asked.cancelled) return null;
    return FollowUpTarget(session, planAppendTarget(bills).existingOrderId);
  }

  /// Makes a new unpaid bill for a session whose earlier bill is paid. The
  /// table stays occupied. Stock was already checked by the caller.
  Future<Order> createFollowUpBill({
    required SamgyupSession session,
    required List<CartItem> items,
  }) async {
    final businessId = _businessId();
    final tableId = session.tableId;
    if (tableId == null) {
      throw const SamgyupException('This session has no table.');
    }
    String? shiftId;
    try {
      shiftId =
          await _ref.read(currentShiftProvider.notifier).resolveShiftIdForSale();
    } catch (e) {
      debugPrint('[Samgyup] shift lookup failed, bill unstamped: $e');
    }
    final Order order;
    try {
      order = await _ref
          .read(orderServiceProvider)
          .placeOrder(
            businessId: businessId,
            items: items,
            tableId: tableId,
            taxRate: _ref.read(businessConfigProvider)?.taxRate ?? 0.0,
            cashierId: _ref.read(activeStaffProvider)?.id ?? session.staffId,
            shiftId: shiftId,
            samgyupSessionId: session.id,
          );
    } catch (e) {
      if (e.toString().contains('orders_one_open_per_table_uidx')) {
        unawaited(_ref.read(tableProvider.notifier).refresh());
        throw const SamgyupException(
          'Another device just opened a bill for this table. '
          'Wait a few seconds and try again.',
        );
      }
      rethrow;
    }
    final name = _ref.read(tableProvider).tableNameForUuid(tableId);
    if (name != null) {
      _ref.read(tableProvider.notifier).occupyTable(name, order.id);
    }
    _audit(
      AuditAction.samgyupSession,
      'New bill #${order.orderNumber} on the running session '
      '(earlier bill already paid)',
      session.id,
      {'order_id': order.id},
    );
    return order;
  }

  /// Paid so far / still owed, for the table sheet.
  Future<SessionBillSummary> billSummary(SamgyupSession s) async {
    final bills = await _repo.billsForSession(s);
    return SessionBillSummary(
      paidCents: paidSoFarCents(bills),
      dueCents: amountDueCents(bills),
      openBillId: openBill(bills)?.id,
    );
  }

  /// The bill "Add items" should open for a table with a running session:
  /// its unpaid bill, or the first bill when everything so far is paid (the
  /// add then makes a follow-up bill). Null when the table has no session.
  Future<({String orderId, int orderNumber})?> addItemsTarget(
    String tableId,
  ) async {
    final s = await _repo.openSessionForTable(tableId);
    if (s == null) return null;
    final id = openBill(await _repo.billsForSession(s))?.id ?? s.orderId;
    if (id == null) return null;
    return (orderId: id, orderNumber: await _repo.orderNumberOf(id) ?? 0);
  }

  /// Ends a stopped session once nothing is owed: settles zero-total refill
  /// bills at no charge, closes the session and frees the table.
  Future<void> endDining(String sessionId) async {
    final session = await _openSession(sessionId);
    final clock = computeClock(await _repo.clockEvents(sessionId), _now());
    final bills = await _repo.billsForSession(session);
    final plan = planEndDining(timerStopped: clock.stopped, bills: bills);
    switch (plan.block) {
      case EndDiningBlock.timerNotStopped:
        throw const SamgyupException(
          'Tap "Stop & bill" first so overtime is added.',
        );
      case EndDiningBlock.amountDue:
        throw SamgyupException(
          'There is still ₱${Money(amountDueCents(bills)).toPesosString()} '
          'to pay. Take payment first.',
        );
      case null:
        break;
    }
    final unbilled = _overtimeDue(
      await _repo.guestPackages(sessionId),
      clock,
      await _repo.overtimeGuestPackageIdsForSession(session),
    );
    if (unbilled.isNotEmpty) {
      throw const SamgyupException(
        'Overtime has not been added yet. Tap "Stop & bill" first.',
      );
    }

    for (final id in plan.zeroBillsToSettle) {
      await _ref
          .read(orderServiceProvider)
          .processPayment(
            orderId: id,
            method: PaymentMethod.cash,
            amountTendered: 0,
            changeAmount: 0,
          );
    }
    final closed = await _repo.closeSession(
      sessionId: sessionId,
      status: 'closed',
      endedAt: _now(),
      orderId: session.orderId,
    );
    if (!closed) throw const SamgyupException('This session is already closed.');

    final tableId = session.tableId;
    final name =
        tableId == null ? null : _ref.read(tableProvider).tableNameForUuid(tableId);
    if (name != null) _ref.read(tableProvider.notifier).freeTable(name);
    unawaited(_ref.read(tableProvider.notifier).refresh());
    await _afterWrite(sessionId);
    _audit(
      AuditAction.samgyupSession,
      'Ended dining',
      sessionId,
      {'zero_bills_settled': plan.zeroBillsToSettle.length},
    );
  }

  /// Call after a whole-order void. Never throws.
  Future<void> cancelForVoidedOrder(String orderId) async {
    try {
      final s = await _repo.sessionForOrder(orderId);
      if (s == null || !s.isOpen) return;
      final done = await _repo.closeSession(
        sessionId: s.id,
        status: 'cancelled',
        endedAt: _now(),
        orderId: orderId,
        notes: 'Order voided',
      );
      if (done) await _afterWrite(s.id);
    } catch (e) {
      debugPrint('[Samgyup] cancelForVoidedOrder failed (non-fatal): $e');
    }
  }

  /// True when this order exists locally and is cancelled. Never throws.
  Future<bool> orderIsCancelled(String orderId) async {
    try {
      final businessId = _ref.read(activeBusinessIdProvider);
      if (businessId == null) return false;
      final orders =
          await _ref.read(localDbServiceProvider).getOrders(businessId);
      final o = orders.where((x) => x.id == orderId).firstOrNull;
      return o != null && o.status == OrderStatus.cancelled;
    } catch (_) {
      return false;
    }
  }

  /// Call after a single-item void. Cancels the session only if the order
  /// ended up cancelled. Cheap no-op when the order has no session.
  Future<void> cancelIfOrderCancelled(String orderId) async {
    try {
      final s = await _repo.sessionForOrder(orderId);
      if (s == null || !s.isOpen) return;
      if (await orderIsCancelled(orderId)) {
        await cancelForVoidedOrder(orderId);
      }
    } catch (e) {
      debugPrint('[Samgyup] cancelIfOrderCancelled failed (non-fatal): $e');
    }
  }
}