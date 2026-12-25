// lib/core/services/sync_queue_service.dart
//
// Stock adjustments (adjust_stock / adjust_variant_stock) now replay through
// the Postgres function apply_stock_change(), which checks the idempotency
// key, updates stock and writes the inventory log in ONE transaction. A failed
// log insert can no longer leave a stock change behind, so retries are safe.

import '../utils/append_guard.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import 'connectivity_service.dart';
import 'local_db_service.dart';
import 'image_storage_service.dart';
import '../../features/auth/auth_provider.dart';

import '../models/order.dart';
import 'samgyup_sync_ops.dart';
import 'sync_conflict_exception.dart';
export 'sync_conflict_exception.dart';

// ── Providers ─────────────────────────────────────────────────────────────────

final syncCompleteProvider = StateProvider<DateTime?>((ref) => null);
final shiftsReconciledProvider = StateProvider<DateTime?>((ref) => null);

final syncQueueServiceProvider = Provider<SyncQueueService>((ref) {
  final service = SyncQueueService(ref);
  service.init();
  ref.onDispose(service.dispose);
  return service;
});

final pendingQueueCountProvider = StateProvider<int>((ref) => 0);
final failedQueueCountProvider = StateProvider<int>((ref) => 0);
final isSyncingProvider = StateProvider<bool>((ref) => false);

// ── Constants / helpers ───────────────────────────────────────────────────────

/// True for connectivity failures (not business-rule failures).
bool isNetworkError(Object e) {
  if (e is PostgrestException) {
    final c = int.tryParse(e.code ?? '');
    if (c != null && c >= 500 && c <= 599) return true;
  }
  final s = e.toString();
  return s.contains('SocketException') ||
      s.contains('ClientException') ||
      s.contains('HttpException') ||
      s.contains('HandshakeException') ||
      s.contains('TlsException') ||
      s.contains('CERTIFICATE_VERIFY_FAILED') ||
      s.contains('Failed host lookup') ||
      s.contains('TimeoutException') ||
      s.contains('Connection closed') ||
      s.contains('Connection reset') ||
      s.contains('Connection refused') ||
      s.contains('Connection terminated') ||
      s.contains('Network is unreachable') ||
      s.contains('Software caused connection abort') ||
      s.contains('Bad Gateway') ||
      s.contains('Service Unavailable') ||
      s.contains('Gateway Time-out') ||
      s.contains('AuthRetryableFetchException');
}

const int kMaxRetries = 5;



// ── Service ───────────────────────────────────────────────────────────────────

class SyncQueueService {
  final Ref _ref;
  ProviderSubscription<bool>? _onlineSub;
  bool _syncInProgress = false;
  Timer? _retryTimer;

  SyncQueueService(this._ref);

  void init() {
    _onlineSub = _ref.listen<bool>(isOnlineProvider, (prev, next) async {
      if (next == true && prev == false) {
        await _refreshCount();
        await flushQueue();
      }
    });
    _retryTimer = Timer.periodic(const Duration(seconds: 60), (_) async {
      if (_ref.read(isOnlineProvider) &&
          _ref.read(pendingQueueCountProvider) > 0) {
        await flushQueue();
      }
    });
    _refreshCount();
    _refreshFailedCount();
    // Flush any queued entries that survived the last session.
    Future.microtask(() async {
      final isOnline = _ref.read(isOnlineProvider);
      if (isOnline) {
        debugPrint('[SyncQueue] Online at startup — flushing queue');
        await flushQueue();
      }
    });
  }

  void dispose() {
    _onlineSub?.close();
    _retryTimer?.cancel();
  }

  SupabaseClient get _client => _ref.read(supabaseClientProvider);
  LocalDbService get _local => _ref.read(localDbServiceProvider);

  // ── Public API ──────────────────────────────────────────────────────────────

  Future<void> enqueue({
    required String operation,
    required String tableName,
    required String recordId,
    required Map<String, dynamic> payload,
    String? idempotencyKey,
  }) async {
    final key = idempotencyKey ?? const Uuid().v4();
    await _local.enqueue(
      operation: operation,
      tableName: tableName,
      recordId: recordId,
      payload: {...payload, '_idempotency_key': key},
    );
    await _refreshCount();
  }

  Future<void> flushQueue() async {
    if (_syncInProgress) return;
    _syncInProgress = true;
    _ref.read(isSyncingProvider.notifier).state = true;

    try {
      final pending = await _local.getPendingQueue();
      debugPrint('[SyncQueue] Flushing ${pending.length} item(s)');

      // Entries sharing a conflict key stay sequential in queue order;
      // different keys run in parallel.
      // A dead-lettered (or about-to-be dead) entry blocks everything behind
      // it for the same conflict key, so a payment can never run without
      // its insert_order.
      final blockedKeys = <String>{
        for (final f in await _local.getFailedQueue()) _conflictKey(f),
        for (final e in pending)
          if ((e['retries'] as int) >= kMaxRetries) _conflictKey(e),
      };
      final groups = <String, List<Map<String, dynamic>>>{};
      for (final entry in pending) {
        if ((entry['retries'] as int) >= kMaxRetries) continue;
        final key = _conflictKey(entry);
        if (blockedKeys.contains(key)) continue;
        groups.putIfAbsent(key, () => []).add(entry);
      }

      final results = await Future.wait(groups.values.map(_flushGroup));
      final synced = results.fold<int>(0, (a, b) => a + b);

      await _markDeadEntries();
      await _refreshFailedCount();

      if (synced > 0) {
        _ref.read(syncCompleteProvider.notifier).state = DateTime.now();
        debugPrint('[SyncQueue] Synced $synced item(s) successfully');
      }
    } finally {
      _syncInProgress = false;
      _ref.read(isSyncingProvider.notifier).state = false;
      await _refreshCount();
    }
  }

  String _conflictKey(Map<String, dynamic> entry) {
    final op = entry['operation'] as String;
    final recordId = entry['record_id'] as String;
    switch (op) {
      case 'insert_order':
      case 'insert_order_items':
      case 'update_order_status':
      case 'process_payment':
      case 'process_split_payment':
      case 'append_order_items':
      case 'update_order_adjustments':
      case 'update_round_status':
        // recordId is the order id for all of these.
        return 'order:$recordId';
      case 'insert_receipt':
      case 'void_order_item':
      case 'void_order':
      case 'insert_kitchen_ticket':
        final payload =
            jsonDecode(entry['payload'] as String) as Map<String, dynamic>;
        final orderId = payload['order_id'] as String?;
        return orderId != null ? 'order:$orderId' : 'misc:$recordId';
      case 'upsert_shift':
        return 'shift:$recordId';
      case 'adjust_stock':
      case 'deactivate_product':
      case 'restore_product':
        return 'product:$recordId';
      case 'adjust_variant_stock':
        return 'variant:$recordId';
      case 'upsert_credit_customer':
        return 'credit:$recordId';
      case 'add_credit':
        final creditPayload =
            jsonDecode(entry['payload'] as String) as Map<String, dynamic>;
        final creditOrderId = creditPayload['order_id'] as String?;
        // Utang tied to an order must replay after that order's insert (FK).
        return creditOrderId != null
            ? 'order:$creditOrderId'
            : 'credit:${creditPayload['customer_id']}';
      case 'record_credit_payment':
        final payload =
            jsonDecode(entry['payload'] as String) as Map<String, dynamic>;
        return 'credit:${payload['customer_id']}';
      case 'add_staff':
      case 'update_staff':
      case 'delete_staff':
        return 'staff:$recordId';
      default:
        if (isSamgyupOp(op)) return samgyupConflictKey(entry);
        return 'misc:$recordId';
    }
  }

  Future<int> _flushGroup(List<Map<String, dynamic>> entries) async {
    int synced = 0;
    for (final entry in entries) {
      final id = entry['id'] as int;
      final retries = entry['retries'] as int;
      try {
        if (retries > 0) {
          final backoffSeconds = 1 << retries; // 2, 4, 8, 16 seconds
          await Future.delayed(Duration(seconds: backoffSeconds));
        }
        await _replay(entry).timeout(const Duration(seconds: 30));
        await _local.dequeue(id);
        synced++;
      } catch (e) {
        debugPrint('[SyncQueue] Entry $id failed: $e');

        // Plan-limit rejections never succeed on retry: dead-letter now.
        final limitMessage = _planLimitMessage(e);
        if (limitMessage != null) {
          await _local.incrementRetry(id, limitMessage);
          await _local.markQueueDead(id);
          await _refreshFailedCount();
          continue;
        }

        // Offline edit lost a version check: surface it in Settings, never overwrite.
        if (e is SyncConflictException) {
          await _local.incrementRetry(id, e.message);
          await _local.markQueueDead(id);
          await _refreshFailedCount();
          break; // dead entry blocks later entries for this key on next flush
        }

        // Network down is not the entry's fault: don't burn a retry.
        if (isNetworkError(e)) break;

        // Expired token after a long offline spell: refresh, don't burn a
        // retry. The next flush (60s timer) picks the entry up again.
        final s = e.toString();
        if (s.contains('JWT expired') || s.contains('PGRST301')) {
          try {
            await _client.auth.refreshSession();
          } catch (_) {}
          break;
        }

        // Subscription lapsed (server RLS 42501): not the entry's fault. Keep
        // it pending; it replays on its own once access is restored.
        if (e is PostgrestException && e.code == '42501') break;
        await _local.incrementRetry(id, e.toString());
        // Later entries in this group would likely fail for the same reason.
        break;
      }
    }
    return synced;
  }

  Future<void> _markDeadEntries() async {
    final pending = await _local.getPendingQueue();
    final dead = pending.where((e) => (e['retries'] as int) >= kMaxRetries);
    for (final entry in dead) {
      await _local.markQueueDead(entry['id'] as int);
    }
    if (dead.isNotEmpty) {
      debugPrint(
        '[SyncQueue] Dead-lettered ${dead.length} entr${dead.length == 1 ? 'y' : 'ies'}',
      );
    }
  }

  /// Re-queues a dead-lettered entry and immediately attempts a flush.
  Future<void> retryFailedEntry(int queueId) async {
    await _local.retryQueueEntry(queueId);
    await _refreshFailedCount();
    await _refreshCount();
    await flushQueue();
  }

  Future<List<Map<String, dynamic>>> getFailedEntries() =>
      _local.getFailedQueue();

  /// Permanently removes a dead-lettered entry.
  Future<void> discardFailedEntry(int queueId) async {
    await _local.dequeue(queueId);
    await _refreshFailedCount();
  }

  // ── Replay dispatcher ───────────────────────────────────────────────────────

  Future<void> _replay(Map<String, dynamic> entry) async {
    final op = entry['operation'] as String;
    final payload =
        jsonDecode(entry['payload'] as String) as Map<String, dynamic>;
    // Internal bookkeeping only. Never send to Supabase as a column.
    final idemKey = payload.remove('_idempotency_key') as String?;
    final recordId = entry['record_id'] as String;

    switch (op) {
      case 'insert_order':
        await _replayInsertOrder(payload);

      case 'insert_order_items':
        await _replayInsertOrderItems(payload);

      case 'append_order_items':
        await replayAppendOrderItems(payload);

      case 'update_order_adjustments':
        await replayOrderAdjustments(payload);

      case 'update_round_status':
        await replayRoundStatus(payload);

      case 'update_order_status':
        final newStatus = payload['status'] as String;
        final isOpenStatus = const {
          'pending',
          'preparing',
          'ready',
        }.contains(newStatus);
        // Never move a cancelled order, and never move a completed order
        // back to an open status.
        await _updateOrderExpectingRow(
          recordId,
          {'status': newStatus, 'updated_at': DateTime.now().toIso8601String()},
          notStatuses: [
            if (newStatus != 'cancelled') 'cancelled',
            if (isOpenStatus) 'completed',
          ],
        );

      case 'process_payment':
        if (await _alreadyPaidBySamePayment(
          recordId,
          paidAt: payload['paid_at'] as String?,
        )) {
          break;
        }
        await _updateOrderExpectingRow(recordId, {
          'payment_method': payload['payment_method'],
          'amount_tendered': payload['amount_tendered'],
          'change_amount': payload['change_amount'],
          'reference_number': payload['reference_number'],
          'paid_at': payload['paid_at'],
          'updated_at': DateTime.now().toIso8601String(),
        }, onlyIfUnpaid: true);

      case 'process_split_payment':
        final payments =
            (payload['payments'] as List).cast<Map<String, dynamic>>();
        await _alreadyPaidBySamePayment(
          recordId,
          paidAt: payload['paid_at'] as String?,
          legIds: {for (final p in payments) p['id'] as String},
        );
        final existingIds = await _client
            .from('order_payments')
            .select('id')
            .eq('order_id', recordId);
        final existing =
            (existingIds as List).map((r) => r['id'] as String).toSet();
        final toInsert =
            payments.where((p) => !existing.contains(p['id'])).toList();
        if (toInsert.isNotEmpty) {
          await _client.from('order_payments').insert(toInsert);
        }
        await _updateOrderExpectingRow(recordId, {
          'payment_method': payload['primary_method'],
          'amount_tendered': payload['amount_tendered'],
          'change_amount': payload['change_amount'],
          'is_split_payment': true,
          'paid_at': payload['paid_at'] ?? DateTime.now().toIso8601String(),
          'updated_at': DateTime.now().toIso8601String(),
        }, onlyIfUnpaid: true);

      case 'insert_receipt':
        // A receipt made offline carries a temporary order number. Rebuild
        // its number from the order's official one. The order's insert_order
        // entry always replays first (same conflict key).
        final rcOrder =
            await _client
                .from('orders')
                .select('order_number')
                .eq('id', payload['order_id'] as String)
                .maybeSingle();
        if (rcOrder != null) {
          final issued =
              DateTime.parse(payload['issued_at'] as String).toLocal();
          final rcDate =
              '${issued.year}'
              '${issued.month.toString().padLeft(2, '0')}'
              '${issued.day.toString().padLeft(2, '0')}';
          payload['receipt_number'] =
              'RCP-$rcDate-${(rcOrder['order_number'] as int).toString().padLeft(6, '0')}';
        }
        final rcNumber = payload['receipt_number'] as String;
        final rcExisting =
            await _client
                .from('receipts')
                .select('id')
                .eq('receipt_number', rcNumber)
                .maybeSingle();
        if (rcExisting != null) {
          debugPrint('[SyncQueue] Receipt $rcNumber already exists, skipping');
        } else {
          await _client.from('receipts').insert(payload);
        }

      // Atomic: idempotency check + stock update + log insert in one
      // transaction inside apply_stock_change().
      case 'adjust_stock':
      case 'adjust_variant_stock':
        final isVariant = op == 'adjust_variant_stock';
        await _client.rpc(
          'apply_stock_change',
          params: {
            'p_business_id': payload['business_id'],
            'p_product_id': isVariant ? payload['product_id'] : recordId,
            'p_variant_id': isVariant ? recordId : null,
            'p_delta': payload['quantity_change'],
            'p_action': payload['action'],
            'p_performed_by': payload['performed_by'],
            'p_notes': payload['notes'],
            'p_idempotency_key': idemKey,
          },
        );

      case 'remove_product_image':
        await _client
            .from('products')
            .update({'image_url': null})
            .eq('id', recordId);
        final staleObjectPath = payload['object_path'] as String?;
        if (staleObjectPath != null && staleObjectPath.isNotEmpty) {
          try {
            await _ref.read(imageStorageServiceProvider).delete(staleObjectPath);
          } catch (e) {
            debugPrint('[SyncQueue] remove_product_image: file not deleted: $e');
          }
        }

      case 'upload_product_image':
        final productId = recordId;
        final localPath = payload['local_path'] as String;
        if (!await File(localPath).exists()) {
          // The photo was removed or replaced after this upload was queued.
          debugPrint('[SyncQueue] upload_product_image: file gone, skipping');
          break;
        }
        final bytes = await ProductImagePipeline.readLocalBytes(localPath);
        final fileName = localPath.split(RegExp(r'[\\/]')).last;
        final remoteName =
            fileName.endsWith('.jpg') ? fileName : '$productId.jpg';
        final remotePath = '${payload['business_id']}/$remoteName';
        final storage = _ref.read(imageStorageServiceProvider);
        final url = await storage.upload(bytes, remotePath);

        await _client
            .from('products')
            .update({'image_url': url})
            .eq('id', productId);
        await _local.updateProductImageUrl(productId, url);

      case 'insert_kitchen_ticket':
        // One ticket per (order, round), enforced by
        // kitchen_tickets_order_round_uidx. A replay is a no-op.
        await _client.from('kitchen_tickets').upsert(
          payload,
          onConflict: 'order_id,round',
          ignoreDuplicates: true,
        );

      case 'void_order_item':
        final existingVoid =
            await _client
                .from('void_order_items')
                .select('id')
                .eq('id', recordId)
                .maybeSingle();
        if (existingVoid == null) {
          final voidOrderRow =
              await _client
                  .from('orders')
                  .select('paid_at, status')
                  .eq('id', payload['order_id'] as String)
                  .maybeSingle();
          if (voidOrderRow != null &&
              (voidOrderRow['paid_at'] != null ||
                  voidOrderRow['status'] == 'cancelled')) {
            throw const SyncConflictException(
              'An item void was queued for an order that was paid or '
              'cancelled on another device, so it was not applied. Review '
              'the order.',
            );
          }
          final voidPayload =
              Map<String, dynamic>.from(payload)
                ..remove('track_inventory')
                ..remove('current_stock')
                ..remove('business_id')
                ..remove('round');

          var find = _client
              .from('order_items')
              .select('id')
              .eq('order_id', payload['order_id'] as String)
              .eq('product_id', payload['product_id'] as String)
              .eq('quantity', payload['quantity'] as num)
              .isFilter('promo_group_id', null);
          if (payload['round'] != null) {
            find = find.eq('round', payload['round'] as num);
          }
          find =
              payload['variant_id'] != null
                  ? find.eq('variant_id', payload['variant_id'] as String)
                  : find.isFilter('variant_id', null);
          final target = await find.limit(1).maybeSingle();
          if (target != null) {
            await _client
                .from('order_items')
                .delete()
                .eq('id', target['id'] as String);
          }
          await _client.from('void_order_items').insert(voidPayload);
        }
        // Always recompute: covers a retry where the void row landed but
        // the totals update didn't.
        await _recomputeOrderTotals(payload['order_id'] as String);

      case 'upsert_credit_customer':
        await _client
            .from('credit_customers')
            .upsert(payload, onConflict: 'id', ignoreDuplicates: true);

      case 'add_credit':
        final creditCustomer = payload['customer'] as Map<String, dynamic>?;
        if (creditCustomer != null) {
          await _client
              .from('credit_customers')
              .upsert(creditCustomer, onConflict: 'id', ignoreDuplicates: true);
        }
        await _client.rpc(
          'add_credit',
          params: {
            'p_id': recordId,
            'p_customer_id': payload['customer_id'],
            'p_business_id': payload['business_id'],
            'p_amount': payload['amount'],
            'p_note': payload['note'],
            'p_order_id': payload['order_id'],
            'p_created_at': payload['created_at'],
          },
        );

      case 'record_credit_payment':
        await _client.rpc(
          'apply_credit_payment',
          params: {
            'p_payment_id': payload['payment_tx_id'],
            'p_customer_id': payload['customer_id'],
            'p_business_id': payload['business_id'],
            'p_amount': payload['amount'],
            'p_note': payload['note'],
            'p_created_at': payload['created_at'],
          },
        );

      case 'void_order':
        final orderRow =
            await _client
                .from('orders')
                .select('status, paid_at')
                .eq('id', payload['order_id'] as String)
                .maybeSingle();
        if (orderRow == null) break;
        if (orderRow['paid_at'] != null && orderRow['status'] != 'cancelled') {
          throw const SyncConflictException(
            'This order was paid on another device before the void synced, '
            'so the void was not applied. Review it and refund if needed.',
          );
        }

        final voidedAt = payload['voided_at'] as String;
        final voidedById = payload['voided_by_staff_id'] as String;
        final reason = payload['reason'] as String;

        await _client
            .from('orders')
            .update({
              'status': 'cancelled',
              'notes': reason,
              'updated_at': DateTime.now().toIso8601String(),
            })
            .eq('id', payload['order_id'] as String);

        // Upsert by id: safe to re-run after a partial failure.
        final items = (payload['items'] as List).cast<Map<String, dynamic>>();
        for (final item in items) {
          await _client
              .from('void_order_items')
              .upsert(
                {
                  'id': item['id'],
                  'order_id': payload['order_id'],
                  'product_id': item['product_id'],
                  'product_name': item['product_name'],
                  'unit_price': item['unit_price'],
                  'quantity': item['quantity'],
                  'subtotal': item['subtotal'],
                  'promo_id': item['promo_id'],
                  'promo_group_id': item['promo_group_id'],
                  'reason': reason,
                  'voided_by_staff_id': voidedById,
                  'voided_by_staff_name': payload['voided_by_staff_name'],
                  'voided_at': voidedAt,
                },
                onConflict: 'id',
                ignoreDuplicates: true,
              );
          await _local.markVoidSynced(item['id'] as String);
        }

        await _client
            .from('receipts')
            .update({
              'is_voided': true,
              'voided_at': voidedAt,
              'voided_by': voidedById,
              'void_reason': reason,
              'updated_at': DateTime.now().toIso8601String(),
            })
            .eq('order_id', payload['order_id'] as String)
            .eq('is_voided', false);

      case 'upsert_shift':
        try {
          await _client
              .from('cashier_shifts')
              .upsert(payload, onConflict: 'id');
        } on PostgrestException catch (e) {
          final dupOpen =
              e.code == '23505' &&
              e.message.contains('idx_one_open_shift_per_staff');
          if (!dupOpen) rethrow;
          // Staff already has an open shift on the server: adopt it.
          final server =
              await _client
                  .from('cashier_shifts')
                  .select()
                  .eq('staff_id', payload['staff_id'] as String)
                  .eq('status', 'open')
                  .limit(1)
                  .maybeSingle();
          if (server == null) rethrow;
          await _local.adoptServerShift(
            localId: recordId,
            server: Map<String, dynamic>.from(server),
          );
          _ref.read(shiftsReconciledProvider.notifier).state = DateTime.now();
        }

      case 'insert_audit_log':
        await _client
            .from('audit_logs')
            .upsert(payload, onConflict: 'id', ignoreDuplicates: true);

      case 'deactivate_product':
        await _client
            .from('products')
            .update({
              'is_active': false,
              'updated_at': DateTime.now().toIso8601String(),
            })
            .eq('id', recordId);

      case 'restore_product':
        await _client
            .from('products')
            .update({
              'is_active': true,
              'updated_at': DateTime.now().toIso8601String(),
            })
            .eq('id', recordId);

      case 'add_staff':
        await _client
            .from('staff_members')
            .upsert(payload, onConflict: 'id', ignoreDuplicates: true);

      case 'update_staff':
        await _client.from('staff_members').update(payload).eq('id', recordId);

      case 'delete_staff':
        await _client
            .from('staff_members')
            .update({'is_active': false})
            .eq('id', recordId);

      default:
        if (isSamgyupOp(op)) {
          await replaySamgyupOp(_client, op, recordId, payload, idemKey);
          break;
        }
        throw UnsupportedError('Unknown sync operation: $op');
    }
  }

  // ── Order helpers ───────────────────────────────────────────────────────────
  /// True when [orderId] was already settled by THIS same payment (an
  /// idempotent replay). False when it is unpaid and safe to pay now.
  /// Throws [SyncConflictException] when a different payment already settled
  /// it, or the order was voided before this payment synced.
  Future<bool> _alreadyPaidBySamePayment(
    String orderId, {
    String? paidAt,
    Set<String>? legIds,
  }) async {
    final cur =
        await _client
            .from('orders')
            .select('paid_at, status')
            .eq('id', orderId)
            .maybeSingle();
    if (cur == null) return false;

    if (cur['paid_at'] == null) {
      if (cur['status'] == 'cancelled') {
        throw const SyncConflictException(
          'This order was voided on another device before this payment '
          'synced, so the payment was not recorded. Money was taken: '
          'refund the customer or record it separately.',
        );
      }
      return false;
    }

    if (paidAt == null) {
      return true; // older queued entry: keep the previous skip behaviour
    }
    if (DateTime.parse(
      cur['paid_at'] as String,
    ).isAtSameMomentAs(DateTime.parse(paidAt))) {
      return true;
    }
    if (legIds != null) {
      final rows = await _client
          .from('order_payments')
          .select('id')
          .eq('order_id', orderId);
      final have = (rows as List).map((r) => r['id'] as String).toSet();
      if (have.containsAll(legIds)) return true;
    }

    throw const SyncConflictException(
      'This order was already paid on another device before this payment '
      'synced, so this payment was not recorded. Money may have been taken '
      'twice: check the drawer and refund the customer if so.',
    );
  }
  /// Single implementation used by both the live online path and queue replay.
  /// Idempotent: rows are keyed by client-generated ids, and totals are
  /// recomputed from the rows rather than incremented.
  Future<void> replayAppendOrderItems(Map<String, dynamic> payload) async {
    final orderId = payload['order_id'] as String;
    final rows = (payload['items'] as List).cast<Map<String, dynamic>>();
    final ids = rows.map((r) => r['id'] as String).toList();

    final existing = await _client
        .from('order_items')
        .select('id')
        .inFilter('id', ids);
    final have = (existing as List).map((r) => r['id'] as String).toSet();
    final fresh = <Map<String, dynamic>>[
      for (final r in rows)
        if (!have.contains(r['id'])) {...r, 'order_id': orderId},
    ];
    if (fresh.isNotEmpty) {
      // Never add lines to an order that was paid or cancelled elsewhere
      // (e.g. another device paid the tab while this one was offline).
      final cur = await _client
          .from('orders')
          .select('paid_at, status, billed_out_at')
          .eq('id', orderId)
          .maybeSingle();
      final refusal =
          cur == null
              ? null
              : appendRefusal(
                paid: cur['paid_at'] != null,
                cancelled: cur['status'] == 'cancelled',
                billedOut: cur['billed_out_at'] != null,
              );
      if (refusal != null) {
        throw SyncConflictException(
          '${fresh.length} item line(s) were added to this order after it '
          'was already $refusal on another device, so they were not added. '
          'Charge them separately and check stock.',
        );
      }
      await _client.from('order_items').insert(fresh);
    }

    final all = await _client
        .from('order_items')
        .select('subtotal')
        .eq('order_id', orderId);
    final subtotal = (all as List).fold<double>(
      0,
      (s, r) => s + (r['subtotal'] as num).toDouble(),
    );

    final order =
        await _client
            .from('orders')
            .select('discount_amount, tip_amount, status, paid_at')
            .eq('id', orderId)
            .single();
    final taxRate = (payload['tax_rate'] as num?)?.toDouble() ?? 0.0;
    final tax = subtotal * taxRate;
    final discount = (order['discount_amount'] as num).toDouble();
    final tip = (order['tip_amount'] as num?)?.toDouble() ?? 0.0;
    final reopen =
        payload['reopen_for_kitchen'] == true &&
        order['paid_at'] == null &&
        order['status'] != 'cancelled';

    await _client
        .from('orders')
        .update({
          'subtotal': subtotal,
          'tax_amount': tax,
          'total_amount': subtotal + tax - discount + tip,
          if (reopen) 'status': 'pending',
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', orderId);
  }

  /// Sets discount + tip and recomputes the total from the stored subtotal
  /// and tax. Idempotent; shared by the live path and queue replay.
  /// Idempotent: advances the round's unserved lines, then recomputes the
  /// order status from every line.
  Future<void> replayRoundStatus(Map<String, dynamic> payload) async {
    final orderId = payload['order_id'] as String;
    final round = payload['round'] as int;
    final status = payload['status'] as String;
    await _client
        .from('order_items')
        .update({'kitchen_status': status})
        .eq('order_id', orderId)
        .eq('round', round)
        .neq('kitchen_status', 'served');
    final rows = await _client
        .from('order_items')
        .select('kitchen_status')
        .eq('order_id', orderId);
    final derived = deriveOrderStatus(
      (rows as List).map((r) => r['kitchen_status'] as String),
    );
    await _client
        .from('orders')
        .update({
          'status': derived,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', orderId)
        .neq('status', 'cancelled');
  }

  Future<void> replayOrderAdjustments(Map<String, dynamic> payload) async {
    final orderId = payload['order_id'] as String;
    final discount = (payload['discount'] as num).toDouble();
    final tip = (payload['tip'] as num).toDouble();
    final o =
        await _client
            .from('orders')
            .select('subtotal, tax_amount, paid_at')
            .eq('id', orderId)
            .single();
    if (o['paid_at'] != null) return; // never rewrite a paid order
    final subtotal = (o['subtotal'] as num).toDouble();
    final tax = (o['tax_amount'] as num).toDouble();
    await _client
        .from('orders')
        .update({
          'discount_amount': discount,
          'tip_amount': tip,
          'total_amount': subtotal + tax - discount + tip,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('id', orderId);
  }

  /// Updates an order and fails loudly if the order doesn't exist on the
  /// server. A guarded update that matches nothing because the order is
  /// already paid/cancelled/completed is a deliberate skip, not a failure.
  Future<void> _updateOrderExpectingRow(
    String orderId,
    Map<String, dynamic> values, {
    bool onlyIfUnpaid = false,
    List<String> notStatuses = const [],
  }) async {
    var q = _client.from('orders').update(values).eq('id', orderId);
    if (onlyIfUnpaid) q = q.isFilter('paid_at', null);
    for (final s in notStatuses) {
      q = q.neq('status', s);
    }
    final rows = await q.select('id');
    if ((rows as List).isNotEmpty) return;

    final exists =
        await _client
            .from('orders')
            .select('id')
            .eq('id', orderId)
            .maybeSingle();
    if (exists == null) {
      throw StateError('order_missing_on_server:$orderId');
    }
    debugPrint('[SyncQueue] Guarded update skipped for order $orderId');
  }

  Future<void> _recomputeOrderTotals(String orderId) async {
    final remaining =
        await _client
                .from('order_items')
                .select('subtotal')
                .eq('order_id', orderId)
            as List;
    final now = DateTime.now().toIso8601String();
    if (remaining.isEmpty) {
      await _client
          .from('orders')
          .update({'status': 'cancelled', 'updated_at': now})
          .eq('id', orderId);
      return;
    }
    final newSubtotal = remaining.fold<double>(
      0,
      (s, r) => s + (r['subtotal'] as num).toDouble(),
    );
    final o =
        await _client
            .from('orders')
            .select('tax_amount, discount_amount, subtotal, tip_amount')
            .eq('id', orderId)
            .single();
    final oldSub = (o['subtotal'] as num).toDouble();
    final taxRate =
        oldSub > 0 ? (o['tax_amount'] as num).toDouble() / oldSub : 0.0;
    final newTax = newSubtotal * taxRate;
    final newDiscount = (o['discount_amount'] as num).toDouble().clamp(
      0.0,
      newSubtotal,
    );
    final tip = (o['tip_amount'] as num?)?.toDouble() ?? 0.0;
    await _client
        .from('orders')
        .update({
          'subtotal': newSubtotal,
          'tax_amount': newTax,
          'discount_amount': newDiscount,
          'total_amount': newSubtotal + newTax - newDiscount + tip,
          'updated_at': now,
        })
        .eq('id', orderId);
  }

  Future<void> _replayInsertOrder(Map<String, dynamic> payload) async {
    final orderId = payload['id'] as String;
    final items = (payload['items'] as List).cast<Map<String, dynamic>>();
    final orderPayload = Map<String, dynamic>.from(payload)..remove('items');

    // Check first: an upsert with ignoreDuplicates still fires the
    // BEFORE INSERT trigger on retries and would burn a number.
    final existingOrder =
        await _client
            .from('orders')
            .select('order_number')
            .eq('id', orderId)
            .maybeSingle();
    final int serverNumber;
    if (existingOrder == null) {
      final Map<String, dynamic> inserted;
      try {
        inserted =
            await _client
                .from('orders')
                .insert(orderPayload)
                .select('order_number')
                .single();
      } on PostgrestException catch (e) {
        if (e.code == '23505' &&
            e.message.contains('orders_one_open_per_table_uidx')) {
          throw const SyncConflictException(
            'This table was opened on another device before this order '
            'synced. Add these items to the existing tab instead, and check '
            'any payment taken for this order.',
          );
        }
        rethrow;
      }
      serverNumber = inserted['order_number'] as int;
    } else {
      serverNumber = existingOrder['order_number'] as int;
    }
    await _local.updateOrderNumber(orderId, serverNumber);

    final existing = await _client
        .from('order_items')
        .select('id')
        .eq('order_id', orderId)
        .limit(1);
    if ((existing as List).isEmpty && items.isNotEmpty) {
      await _client.from('order_items').insert([
        for (final i in items) {...i, 'order_id': orderId},
      ]);
    }

    await _local.markOrderSynced(orderId);
  }

  Future<void> _replayInsertOrderItems(Map<String, dynamic> payload) async {
    final items = (payload['items'] as List).cast<Map<String, dynamic>>();
    if (items.isNotEmpty) {
      await _client.from('order_items').upsert(items);
    }
  }

  // ── Helpers ─────────────────────────────────────────────────────────────────

  /// Maps a known DB-level plan-limit trigger rejection to a friendly message.
  /// Returns null for any other error, so normal retry/backoff applies.
  String? _planLimitMessage(Object error) {
    final msg = error.toString();
    if (msg.contains('staff_limit_exceeded')) {
      return 'This staff account couldn\'t be added — your plan\'s staff limit was reached before this synced. Remove a staff member or upgrade your plan, then re-add them from Settings.';
    }
    if (msg.contains('promo_limit_exceeded')) {
      return 'This promo couldn\'t be activated — your plan\'s active promo limit was reached before this synced. Deactivate another promo or upgrade your plan.';
    }
    if (msg.contains('table_limit_exceeded')) {
      return 'This table couldn\'t be added — your plan\'s table limit was reached before this synced. Upgrade your plan to add more tables.';
    }
    if (msg.contains('room_limit_exceeded')) {
      return 'This room couldn\'t be added, because your plan\'s room limit was reached before this synced. Upgrade your plan to add more rooms.';
    }
    return null;
  }

  Future<void> _refreshCount() async {
    final count = await _local.pendingQueueCount();
    _ref.read(pendingQueueCountProvider.notifier).state = count;
  }

  Future<void> _refreshFailedCount() async {
    final count = await _local.failedQueueCount();
    _ref.read(failedQueueCountProvider.notifier).state = count;
  }
}
