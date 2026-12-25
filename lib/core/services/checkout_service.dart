// lib/core/services/checkout_service.dart
// ignore_for_file: unused_element

import 'package:fluxpoint/shared/table_label.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../models/order.dart';
import '../models/order_payment.dart';
import '../providers/cart_provider.dart';
import '../models/cart_item.dart';
import '../providers/order_provider.dart';
import '../providers/staff_provider.dart';
import '../services/connectivity_service.dart';
import '../services/local_db_service.dart';
import '../../features/auth/auth_provider.dart';
import '../providers/app_context_provider.dart';
import '../../features/tables/table_provider.dart';
import '../../features/settings/settings_provider.dart';
import 'receipt_service.dart';
import 'thermal_print_service.dart';
import '../services/sync_queue_service.dart';
import '../config/access_enforcement_flag.dart';
import '../providers/shift_provider.dart';
import '../models/product.dart';
import 'samgyup_service.dart';

final checkoutServiceProvider = Provider<CheckoutService>((ref) {
  return CheckoutService(ref);
});

class CheckoutService {
  final Ref _ref;
  CheckoutService(this._ref);

  bool get _isOnline => _ref.read(isOnlineProvider);

  /// Fail-closed entitlement check at the transaction boundary. Does not
  /// touch the cart, so nothing the cashier built is lost.
  CheckoutResult? _subscriptionBlock() {
    final fm = _ref.read(featureManagerProvider);
    if (kEnforceCoreAccess && !fm.hasCoreAccess) {
      return CheckoutResult.error(
        'Your subscription has expired. Your cart is saved. '
        'Renew your plan to complete this sale.',
      );
    }
    return null;
  }

  Future<String?> resolveTableUuid({
    required String businessId,
    required String tableNumber,
  }) async {
    final localUuid = _ref.read(tableProvider).uuidForTable(tableNumber);
    if (localUuid != null) return localUuid;
    if (!_isOnline) return null;

    final client = _ref.read(supabaseClientProvider);
    final row =
        await client
            .from('restaurant_tables')
            .select('id')
            .eq('business_id', businessId)
            .eq('table_number', tableNumber.toString())
            .eq('is_active', true)
            .maybeSingle();
    return row?['id'] as String?;
  }

  Future<CheckoutResult> placeOrder({
    required BuildContext context,
    required bool payNow,
    required bool isRestaurant,
    required bool hasKitchen,
    required String? existingOrderId,
    required PaymentMethod paymentMethod,
    required double tendered,
    required double change,
    List<PaymentSplitInput>? splitPayments,
    required double subtotal,
    required List<CartItem> items,
    required double discountAmount,
    double tipAmount = 0,
    String? referenceNumber,
    String? tableNumber,
    String? roomName,
    double splitChangeAmount = 0,
    String? customerName,
    String? notes,
  }) async {
    final effectiveSplitPayments = splitPayments ?? const <PaymentSplitInput>[];
    final isSplit = effectiveSplitPayments.isNotEmpty;
    final businessId = _ref.read(activeBusinessIdProvider);
    if (businessId == null) {
      return CheckoutResult.error('No business profile found.');
    }
    final profile = _ref.read(profileProvider).asData?.value;
    if (profile == null) {
      return CheckoutResult.error('No business profile found.');
    }

    // New sales only. Settling an order that was already created before
    // expiry is deliberately still allowed so in-flight customers can pay.
    if (existingOrderId == null) {
      final blocked = _subscriptionBlock();
      if (blocked != null) return blocked;
    }

    // Validate reference number
    // Split payments carry their own per-leg reference numbers (validated
    // by the caller before this is invoked), so this check is skipped
    // entirely when splitPayments is provided.
    if (payNow &&
        !isSplit &&
        paymentMethod != PaymentMethod.cash &&
        paymentMethod != PaymentMethod.credit &&
        (referenceNumber == null || referenceNumber.trim().isEmpty)) {
      return CheckoutResult.error(
        'Please enter the ${_methodLabel(paymentMethod)} reference number.',
      );
    }

    if (payNow && isSplit) {
      final applied = effectiveSplitPayments.fold<double>(
        0,
        (s, p) => s + p.amount,
      );
      if (((applied - subtotal) * 100).round().abs() > 1) {
        return CheckoutResult.error(
          'Split payments (₱${applied.toStringAsFixed(2)}) do not match '
          'the amount due (₱${subtotal.toStringAsFixed(2)}).',
        );
      }
    }

    final service = _ref.read(orderServiceProvider);
    _ref.read(localDbServiceProvider);
    final selectedTableName = _ref.read(tableProvider).selectedTableName;

    // Read tax rate from business config
    final config = _ref.read(businessConfigProvider);
    final taxRate = config?.taxRate ?? 0.0;

    // Resolve cashier ID from active staff session
    final activeStaff = _ref.read(activeStaffProvider);
    final cashierId = activeStaff?.id;
    String? shiftId;
    try {
      shiftId = await _ref.read(currentShiftProvider.notifier).resolveShiftIdForSale();
    } catch (e) {
      debugPrint('[Checkout] shift lookup failed, order will be unstamped: $e');
    }
    debugPrint(
      '[Checkout] activeStaff: ${activeStaff?.name}, cashierId: $cashierId',
    );

    Order order;

    if (existingOrderId != null) {
      final samgyupWhy = await _ref
          .read(samgyupServiceProvider)
          .paymentBlockReason(existingOrderId);
      if (samgyupWhy != null) return CheckoutResult.error(samgyupWhy);

      order = await service.fetchOrderWithItems(existingOrderId);
      if (order.paidAt != null) {
        return CheckoutResult.error('This order is already paid.');
      }
      if (order.status == OrderStatus.cancelled) {
        return CheckoutResult.error('This order was cancelled.');
      }
      // Save the discount/tip shown in the dialog onto the order itself.
      if ((discountAmount - order.discountAmount).abs() > 0.005 ||
          (tipAmount - order.tipAmount).abs() > 0.005) {
        await service.applyAdjustments(
          orderId: order.id,
          discount: discountAmount,
          tip: tipAmount,
        );
        order = order.copyWith(
          discountAmount: discountAmount,
          tipAmount: tipAmount,
          totalAmount:
              order.subtotal + order.taxAmount - discountAmount + tipAmount,
        );
      }
    } else {
      final stockErr = await _validateCartStock(businessId, items);
      if (stockErr != null) return CheckoutResult.error(stockErr);

      // ── Table resolution ────────────────────────────────────────────────
      if (isRestaurant &&
          selectedTableName != null &&
          _ref.read(featureManagerProvider).isSamgyupMode) {
        final tid = _ref.read(tableProvider).uuidForTable(selectedTableName);
        if (tid != null) {
          final why = await _ref
              .read(samgyupServiceProvider)
              .newOrderBlockReason(tid);
          if (why != null) return CheckoutResult.error(why);
        }
      }

      String? tableUuid;
      if (isRestaurant && selectedTableName != null) {
        tableUuid = await resolveTableUuid(
          businessId: businessId,
          tableNumber: selectedTableName,
        );
        if (tableUuid == null && _isOnline) {
          return CheckoutResult.error(
            'Could not find ${tableLabel(selectedTableName)}.',
          );
        }
      }

      final orderType = _ref.read(cartProvider.notifier).orderType;
      try {
        order = await service.placeOrder(
          businessId: businessId,
          items: items,
          tableId: tableUuid,
          notes: notes,
          cashierId: cashierId,
          shiftId: shiftId,
          taxRate: taxRate,
          discountAmount: discountAmount,
          tipAmount: tipAmount,
          orderType: orderType,
          customerName: customerName,
        );
      } catch (e) {
        if (e.toString().contains('orders_one_open_per_table_uidx')) {
          return CheckoutResult.error(
            '${tableLabel(selectedTableName ?? '')} was just opened on another '
            'device. Open its tab from the floor plan to add items.',
          );
        }
        rethrow;
      }
      final kitchenItems = items.where((i) => i.hasKitchenWork).toList();

      if (hasKitchen && kitchenItems.isNotEmpty) {
        if (_isOnline) {
          try {
            final client = _ref.read(supabaseClientProvider);
            await client.from('kitchen_tickets').upsert(
              {
                'order_id': order.id,
                'business_id': businessId,
                'status': 'queued',
                'round': 1,
              },
              onConflict: 'order_id,round',
              ignoreDuplicates: true,
            );
          } catch (e) {
            debugPrint('[Checkout] Kitchen ticket online failed, queuing: $e');
            await _ref
                .read(syncQueueServiceProvider)
                .enqueue(
                  operation: 'insert_kitchen_ticket',
                  tableName: 'kitchen_tickets',
                  recordId: order.id,
                  payload: {
                    'order_id': order.id,
                    'business_id': businessId,
                    'status': 'queued',
                  },
                );
          }
        } else {
          await _ref
              .read(syncQueueServiceProvider)
              .enqueue(
                operation: 'insert_kitchen_ticket',
                tableName: 'kitchen_tickets',
                recordId: order.id,
                payload: {
                  'order_id': order.id,
                  'business_id': businessId,
                  'status': 'queued',
                },
              );
        }
      }

      if (isRestaurant && selectedTableName != null) {
        _ref
            .read(tableProvider.notifier)
            .occupyTable(
              selectedTableName,
              order.id,
              seatAt:
                  _ref.read(featureManagerProvider).isSamgyupMode
                      ? null
                      : order.createdAt,
            );
      }

      if (!payNow) {
        _ref.read(cartProvider.notifier).clear();
        return CheckoutResult.sentToKitchen(order);
      }
    }

    // ── Process payment ─────────────────────────────────────────────────────
    final actualTendered =
        isSplit
            ? effectiveSplitPayments.fold<double>(0, (s, p) => s + p.amount) +
                splitChangeAmount
            : (paymentMethod == PaymentMethod.cash ? tendered : subtotal);
    final actualChange =
        isSplit
            ? splitChangeAmount
            : (paymentMethod == PaymentMethod.cash ? change : 0.0);
    final cleanRef =
        referenceNumber?.trim().isEmpty == true
            ? null
            : referenceNumber?.trim();

    if (isSplit) {
      await service.processSplitPayment(
        orderId: order.id,
        businessId: businessId,
        payments: effectiveSplitPayments,
        changeAmount: splitChangeAmount,
      );
    } else {
      await service.processPayment(
        orderId: order.id,
        method: paymentMethod,
        amountTendered: actualTendered,
        changeAmount: actualChange,
        referenceNumber: cleanRef,
      );
    }

    // True for a Samgyup prepayment: the session (and table) stay open.
    final sessionStillOpen =
        await _ref.read(samgyupServiceProvider).closeAfterPayment(order.id);

    if (!hasKitchen || !order.items.any((i) => i.hasKitchenWork)) {
      await service.updateStatus(order.id, OrderStatus.completed);
    }

    // ── Receipt ─────────────────────────────────────────────────────────────
    // Use the already-loaded business from profileProvider — avoids a
    // redundant Supabase round-trip on every payment (#14).
    final business = profile.business;
    String businessName = business?.name ?? 'My Business';
    String? businessAddress = business?.address;
    String? businessPhone = business?.phone;
    String? businessEmail = business?.email;

    final paidOrder = order.copyWith(
      items: mergeForReceipt(order.items),
      paymentMethod: paymentMethod,
      amountTendered: actualTendered,
      changeAmount: actualChange,
      referenceNumber: cleanRef,
      isSplitPayment: isSplit,
    );

    try {
      await _ref
          .read(receiptServiceProvider)
          .createReceipt(
            order: paidOrder,
            businessName: businessName,
            businessAddress: businessAddress,
            businessPhone: businessPhone,
            businessEmail: businessEmail,
            taxRate: taxRate,
            issuedBy: profile.id,
            footerText:
                isRestaurant
                    ? 'Thank you for dining with us!'
                    : 'Thank you for shopping with us!',
          );
    } catch (e) {
      // Payment is already recorded. A receipt failure must not surface as a
      // failed checkout, or a re-tap of Pay duplicates the sale.
      debugPrint('[Checkout] Receipt creation failed (non-fatal): $e');
    }

    // ✅ NEW: Auto open cash drawer — also opens when a split payment
    // includes a cash leg, not just when cash is the sole method.
    final hasCashLeg =
        isSplit
            ? effectiveSplitPayments.any((p) => p.method == PaymentMethod.cash)
            : paymentMethod == PaymentMethod.cash;
    if (hasCashLeg) {
      try {
        await ThermalPrintService.openCashDrawer();
      } catch (e) {
        debugPrint('[Checkout] Cash drawer failed: $e');
      }
    }

    // Auto print receipt
    try {
      await ThermalPrintService.printReceipt(
        order: paidOrder,
        tendered: actualTendered,
        change: actualChange,
        businessName: businessName,
        tableNumber: tableNumber,
        roomName: roomName,
      );
    } catch (e) {
      debugPrint('[Checkout] Print failed: $e');
    }

    _ref.read(cartProvider.notifier).clear();
    return CheckoutResult.paid(
      order: paidOrder,
      tendered: actualTendered,
      change: actualChange,
      sessionStillOpen: sessionStillOpen,
    );
  }

  Future<CheckoutResult> addToTab({
    required String orderId,
    required bool hasKitchen,
    required List<CartItem> items,
    bool clearCart = true,
  }) async {
    final businessId = _ref.read(activeBusinessIdProvider);
    if (businessId == null) {
      return CheckoutResult.error('No business profile found.');
    }
    if (items.isEmpty) return CheckoutResult.error('Cart is empty.');
    final blocked = _subscriptionBlock();
    if (blocked != null) return blocked;
    // Set once the lines are on a bill. An error after that point cannot say
    // whether the kitchen got them, so the caller must not treat it as "not sent".
    var landed = false;
    try {
      final stockErr = await _validateCartStock(businessId, items);
      if (stockErr != null) return CheckoutResult.error(stockErr);

      final taxRate = _ref.read(businessConfigProvider)?.taxRate ?? 0.0;
      final sendToKitchen = hasKitchen && items.any((i) => i.hasKitchenWork);

      // Prepaid Samgyup: if this bill is already paid, a paid bill is never
      // edited. The lines go to the session's unpaid bill, or a new bill.
      var targetId = orderId;
      final samgyup = _ref.read(samgyupServiceProvider);
      final follow = await samgyup.followUpTargetFor(orderId);
      if (follow != null) {
        if (follow.existingOrderId == null) {
          final bill = await samgyup.createFollowUpBill(
            session: follow.session,
            items: items,
          );
          if (sendToKitchen) {
            await _createKitchenTicket(bill.id, businessId, 1);
          }
          landed = true;
          final queued = await _ref
              .read(localDbServiceProvider)
              .isOrderPendingSync(bill.id);
          if (clearCart) _ref.read(cartProvider.notifier).clear();
          return CheckoutResult.addedToTab(
            round: 1,
            pendingSync: queued,
            billId: bill.id,
          );
        }
        targetId = follow.existingOrderId!;
      }

      final res = await _ref
          .read(orderServiceProvider)
          .appendItems(
            orderId: targetId,
            businessId: businessId,
            items: items,
            taxRate: taxRate,
            reopenForKitchen: sendToKitchen,
          );
      landed = true;

      if (sendToKitchen) {
        await _createKitchenTicket(targetId, businessId, res.round);
      }

      if (clearCart) _ref.read(cartProvider.notifier).clear();
      return CheckoutResult.addedToTab(
        round: res.round,
        pendingSync: res.queued,
        billId: targetId,
      );
    } catch (e) {
      return CheckoutResult.error(
        'Could not add items: $e',
        outcomeUnknown: landed,
      );
    }
  }

  Future<void> _createKitchenTicket(
    String orderId,
    String businessId,
    int round,
  ) async {
    final payload = {
      'order_id': orderId,
      'business_id': businessId,
      'status': 'queued',
      'round': round,
    };
    if (_isOnline) {
      try {
        await _ref
            .read(supabaseClientProvider)
            .from('kitchen_tickets')
            .upsert(
              payload,
              onConflict: 'order_id,round',
              ignoreDuplicates: true,
            );
        return;
      } catch (e) {
        debugPrint('[Checkout] Round ticket online failed, queuing: $e');
      }
    }
    await _ref
        .read(syncQueueServiceProvider)
        .enqueue(
          operation: 'insert_kitchen_ticket',
          tableName: 'kitchen_tickets',
          recordId: orderId,
          payload: payload,
        );
  }

  /// Sums what the whole cart needs per product/variant (plain lines AND
  /// promo/recipe components), then compares once against stock.
  Future<String?> _validateCartStock(
    String businessId,
    List<CartItem> items,
  ) async {
    final need = <String, _StockNeed>{};
    void add(String pid, String? vid, int qty, String name, bool tracked) {
      if (!tracked || qty <= 0) return;
      final k = '$pid|${vid ?? ''}';
      final e = need[k];
      if (e == null) {
        need[k] = _StockNeed(pid, vid, qty, name);
      } else {
        e.qty += qty;
      }
    }

    for (final item in items) {
      if (item.isPromo) {
        for (final c in item.promoComponents!) {
          add(
            c.productId,
            c.variantId,
            c.quantity * item.quantity,
            '${c.productName}${c.variantName != null ? ' (${c.variantName})' : ''}',
            c.trackInventory,
          );
        }
      } else {
        if (item.product.isCustom) continue;
        add(
          item.product.id,
          item.selectedVariant?.id,
          item.quantity,
          item.selectedVariant != null
              ? '${item.product.name} (${item.selectedVariant!.name})'
              : item.product.name,
          item.product.trackInventory,
        );
      }
    }
    if (need.isEmpty) return null;

    final local = _ref.read(localDbServiceProvider);
    List<Product>? cached;
    for (final n in need.values) {
      int? left;
      if (n.variantId != null) {
        left = await _variantStockLeft(n.productId, n.variantId!);
      } else {
        if (_isOnline) {
          try {
            final row =
                await _ref
                    .read(supabaseClientProvider)
                    .from('products')
                    .select('stock_quantity')
                    .eq('id', n.productId)
                    .single();
            left = row['stock_quantity'] as int? ?? 0;
          } catch (e) {
            debugPrint('[Checkout] Stock check failed, using local cache: $e');
          }
        }
        if (left == null) {
          cached ??= await local.getProducts(businessId);
          left =
              cached
                  .where((p) => p.id == n.productId)
                  .firstOrNull
                  ?.stockQuantity;
        }
      }
      if (left != null && n.qty > left) {
        return '${n.name} only has $left in stock '
            '(this order needs ${n.qty} in total).';
      }
    }
    return null;
  }

  Future<int?> _variantStockLeft(String productId, String variantId) async {
    if (_isOnline) {
      try {
        final row =
            await _ref
                .read(supabaseClientProvider)
                .from('product_variants')
                .select('stock_quantity')
                .eq('id', variantId)
                .single();
        return row['stock_quantity'] as int? ?? 0;
      } catch (_) {}
    }
    final vs = await _ref
        .read(localDbServiceProvider)
        .getVariantsForProduct(productId);
    return vs.where((v) => v.id == variantId).firstOrNull?.stockQuantity;
  }

  Future<String?> _checkVariantStock(CartItem item) async {
    final id = item.selectedVariant!.id;
    int? available;
    var name = item.selectedVariant!.name;

    if (_isOnline) {
      try {
        final row =
            await _ref
                .read(supabaseClientProvider)
                .from('product_variants')
                .select('stock_quantity, name')
                .eq('id', id)
                .single();
        available = row['stock_quantity'] as int? ?? 0;
        name = row['name'] as String? ?? name;
      } catch (_) {}
    }
    if (available == null) {
      final vs = await _ref
          .read(localDbServiceProvider)
          .getVariantsForProduct(item.product.id);
      final v = vs.where((v) => v.id == id).firstOrNull;
      if (v == null) return null;
      available = v.stockQuantity;
      name = v.name;
    }
    if (item.quantity > available) {
      return '${item.product.name} ($name) only has $available in stock '
          '(you have ${item.quantity} in cart).';
    }
    return null;
  }

  String _methodLabel(PaymentMethod method) => switch (method) {
    PaymentMethod.gcash => 'GCash',
    PaymentMethod.maya => 'Maya',
    PaymentMethod.card => 'card',
    PaymentMethod.cash => 'cash',
    PaymentMethod.credit => 'credit',
  };

  Future<String?> _checkPromoStockOnline(
    dynamic client,
    LocalDbService local,
    String businessId,
    CartItem item,
  ) async {
    for (final c in item.promoComponents!) {
      if (!c.trackInventory) continue;
      final needed = c.quantity * item.quantity;
      if (c.variantId != null) {
        final left = await _variantStockLeft(c.productId, c.variantId!);
        if (left != null && needed > left) {
          return '${c.productName}${c.variantName != null ? ' (${c.variantName})' : ''} only has $left in stock '
              '(this order needs $needed for "${item.product.name}").';
        }
        continue;
      }
      try {
        final row =
            await client
                .from('products')
                .select('stock_quantity, name')
                .eq('id', c.productId)
                .single();
        final available = row['stock_quantity'] as int? ?? 0;
        if (needed > available) {
          return '${row['name']} only has $available in stock '
              '(this order needs $needed for "${item.product.name}").';
        }
      } catch (e) {
        debugPrint(
          '[Checkout] Promo stock check failed, using local cache: $e',
        );
        final cached = await local.getProducts(businessId);
        final p = cached.where((p) => p.id == c.productId).firstOrNull;
        if (p != null && needed > p.stockQuantity) {
          return '${p.name} only has ${p.stockQuantity} in stock '
              '(this order needs $needed for "${item.product.name}").';
        }
      }
    }
    return null;
  }

  Future<String?> _checkPromoStockLocal(List cached, CartItem item) async {
    for (final c in item.promoComponents!) {
      if (!c.trackInventory) continue;
      final needed = c.quantity * item.quantity;
      if (c.variantId != null) {
        final left = await _variantStockLeft(c.productId, c.variantId!);
        if (left != null && needed > left) {
          return '${c.productName}${c.variantName != null ? ' (${c.variantName})' : ''} only has $left in stock '
              '(this order needs $needed for "${item.product.name}").';
        }
        continue;
      }
      final p = cached.where((p) => p.id == c.productId).firstOrNull;
      if (p != null && needed > p.stockQuantity) {
        return '${p.name} only has ${p.stockQuantity} in stock '
            '(this order needs $needed for "${item.product.name}").';
      }
    }
    return null;
  }
}

// ── Result type ───────────────────────────────────────────────────────────────

enum CheckoutStatus { paid, sentToKitchen, error }

class CheckoutResult {
  final CheckoutStatus status;
  final Order? order;
  final double tendered;
  final double change;
  final String? errorMessage;
  final bool pendingSync;
  final int? round;

  /// The bill an add-to-tab landed on (differs from the order the caller
  /// named when a prepaid Samgyup table got a follow-up bill).
  final String? billId;

  /// Samgyup prepayment: the order is paid but dining continues.
  final bool sessionStillOpen;

  /// Only for errors: the items may already be on the bill, so "error" does
  /// not prove nothing was sent.
  final bool outcomeUnknown;

  const CheckoutResult._({
    required this.status,
    this.order,
    this.tendered = 0,
    this.change = 0,
    this.errorMessage,
    this.pendingSync = false,
    this.round,
    this.billId,
    this.sessionStillOpen = false,
    this.outcomeUnknown = false,
  });

  factory CheckoutResult.paid({
    required Order order,
    required double tendered,
    required double change,
    bool sessionStillOpen = false,
  }) => CheckoutResult._(
    status: CheckoutStatus.paid,
    order: order,
    tendered: tendered,
    change: change,
    sessionStillOpen: sessionStillOpen,
  );

  factory CheckoutResult.sentToKitchen(Order order) =>
      CheckoutResult._(status: CheckoutStatus.sentToKitchen, order: order);

  factory CheckoutResult.addedToTab({
    required int round,
    required bool pendingSync,
    String? billId,
  }) => CheckoutResult._(
    status: CheckoutStatus.sentToKitchen,
    round: round,
    pendingSync: pendingSync,
    billId: billId,
  );

  factory CheckoutResult.error(String message, {bool outcomeUnknown = false}) =>
      CheckoutResult._(
        status: CheckoutStatus.error,
        errorMessage: message,
        outcomeUnknown: outcomeUnknown,
      );
}

class _StockNeed {
  final String productId;
  final String? variantId;
  final String name;
  int qty;
  _StockNeed(this.productId, this.variantId, this.qty, this.name);
}
