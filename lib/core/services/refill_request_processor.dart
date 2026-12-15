// lib/core/services/refill_request_processor.dart
//
// POS side of the table QR refill page. The website only inserts a 'pending'
// row into refill_requests; this turns it into a normal Samgyup refill
// (bill line + kitchen ticket + allowance count).
//
//   pending -> processing (claimed by ONE device)
//           -> sent | rejected | needs_reconciliation
//
// rejected only when nothing was sent. If we cannot tell whether the kitchen
// got the order, the request is needs_reconciliation (never rejected, so the
// guest is not invited to resubmit). Guests only ever see short reason codes,
// never raw exception text.
//
// A request is claimed only when this device can actually send it, so a
// device that has not synced the session yet leaves it for later or for
// another device. Nothing is ever retried after a claim, so a guest can
// never get the same order twice.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../features/auth/auth_provider.dart';
import '../models/product.dart';
import '../providers/app_context_provider.dart';
import '../utils/refill_request_plan.dart';
import '../utils/trusted_clock.dart';
import 'audit_service.dart';
import 'connectivity_service.dart';
import 'local_db_service.dart';
import 'refill_outcome.dart';
import 'samgyup_repository.dart';
import 'samgyup_service.dart';
import 'samgyup_sync_service.dart';

const _kPollInterval = Duration(seconds: 5);

/// A claim older than this belongs to a device that was closed mid-send.
const _kStaleClaim = Duration(minutes: 20);

final refillRequestProcessorProvider = Provider<RefillRequestProcessor>((ref) {
  final businessId = ref.watch(activeBusinessIdProvider);
  final p = RefillRequestProcessor(ref, businessId);
  ref.onDispose(p.dispose);
  p.start();
  return p;
});

class RefillRequestProcessor {
  final Ref _ref;
  final String? _businessId;
  final String _claimId = const Uuid().v4();

  /// Outcomes that could not be written to the server yet.
  final Map<String, Map<String, dynamic>> _unsaved = {};

  Timer? _timer;
  bool _busy = false;
  bool _disposed = false;

  RefillRequestProcessor(this._ref, this._businessId);

  void start() {
    if (_businessId == null) return;
    _timer = Timer.periodic(_kPollInterval, (_) => unawaited(tick()));
    unawaited(Future.microtask(tick));
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
  }

  Future<void> tick() async {
    final businessId = _businessId;
    if (businessId == null || _busy || _disposed) return;
    _busy = true;
    try {
      if (!_ref.read(isOnlineProvider)) return;
      await _saveUnsaved();
      try {
        await _releaseStaleClaims(businessId);
      } catch (e) {
        // Must never stop new requests from being processed.
        debugPrint('[RefillQR] stale-claim release failed: $e');
      }

      final rows = await _ref
          .read(supabaseClientProvider)
          .from('refill_requests')
          .select('id, session_id, items, created_at')
          .eq('business_id', businessId)
          .eq('status', 'pending')
          .order('created_at', ascending: true)
          .limit(10);

      for (final row in List<Map<String, dynamic>>.from(rows as List)) {
        if (_disposed) return;
        await _handle(businessId, row);
      }
    } catch (e) {
      debugPrint('[RefillQR] poll failed: $e');
    } finally {
      _busy = false;
    }
  }

  Future<void> _handle(String businessId, Map<String, dynamic> row) async {
    final id = row['id'] as String;
    final createdAt = DateTime.parse(row['created_at'] as String);
    if (isRefillRequestExpired(createdAt, TrustedClock.now())) {
      if (await _claim(id)) await _finish(id, 'rejected', reason: 'expired');
      return;
    }

    final sessionId = row['session_id'] as String;
    final repo = _ref.read(samgyupRepositoryProvider);
    final session = await repo.sessionById(sessionId);
    if (session == null) {
      // Started on another device and not pulled yet.
      _ref.read(samgyupSyncProvider).schedulePull();
      return;
    }
    if (!session.isOpen) {
      if (await _claim(id)) {
        await _finish(id, 'rejected', reason: 'session_closed');
      }
      return;
    }

    final orderId = session.orderId;
    final local = _ref.read(localDbServiceProvider);
    if (orderId == null || await local.getOrderAppendInfo(orderId) == null) {
      return; // bill not on this device yet
    }
    final products = <String, Product>{
      for (final p in await local.getProducts(businessId)) p.id: p,
    };
    if (products.isEmpty) return; // inventory not loaded yet

    if (!await _claim(id)) return; // another device took it

    final result = <Map<String, dynamic>>[];
    try {
      final service = _ref.read(samgyupServiceProvider);
      final lines = <RefillLine>[];
      for (final r in parseRefillItems(row['items'])) {
        final product = products[r.productId];
        final remaining =
            product == null
                ? 0
                : (await service.allowance(sessionId, r.productId)).remaining;
        final plan = planRefill(r, remaining);
        result.add(plan.toResult());
        if (product != null && plan.accepted > 0) {
          lines.add(RefillLine(product: product, quantity: plan.accepted));
        }
      }

      if (lines.isEmpty) {
        await _finish(
          id,
          'rejected',
          reason: 'nothing_allowed',
          result: result,
        );
        return;
      }
      await service.refillBatch(
        sessionId: sessionId,
        lines: lines,
        fromGuest: true,
      );
    } catch (e) {
      // Raw text stays in the log; the guest page only gets a short code.
      debugPrint('[RefillQR] problem with $id: $e');
      final outcome = classifyRefillError(e);
      if (outcome.flagManager) {
        unawaited(
          _ref
              .read(auditServiceProvider)
              .log(
                actionType: AuditAction.samgyupRefill,
                description:
                    outcome.status == 'sent'
                        ? 'QR refill sent but not counted against the limit'
                        : 'QR refill outcome unknown, check the kitchen',
                entityType: 'samgyup_session',
                entityId: sessionId,
                metadata: {
                  'refill_request_id': id,
                  'outcome': outcome.status,
                  'error_type': e.runtimeType.toString(),
                  'detail': e.toString(),
                },
              ),
        );
      }
      await _finish(
        id,
        outcome.status,
        reason: outcome.reason,
        result: outcome.status == 'sent' ? result : null,
      );
      return;
    }
    // Outside the try on purpose: nothing after a successful send may turn
    // into a rejection.
    await _finish(id, 'sent', result: result);
  }

  /// Atomic: only one device can move a row out of 'pending'.
  Future<bool> _claim(String id) async {
    final rows = await _ref
        .read(supabaseClientProvider)
        .from('refill_requests')
        .update({'status': 'processing', 'claimed_by': _claimId})
        .eq('id', id)
        .eq('status', 'pending')
        .select('id');
    return (rows as List).isNotEmpty;
  }

  Future<void> _finish(
    String id,
    String status, {
    String? reason,
    List<Map<String, dynamic>>? result,
  }) async {
    _unsaved[id] = {
      'status': status,
      'reject_reason': reason,
      'result': result,
      'processed_at': DateTime.now().toUtc().toIso8601String(),
    };
    await _saveUnsaved();
  }

  Future<void> _saveUnsaved() async {
    for (final id in _unsaved.keys.toList()) {
      try {
        await _ref
            .read(supabaseClientProvider)
            .from('refill_requests')
            .update(_unsaved[id]!)
            .eq('id', id)
            .eq('claimed_by', _claimId);
        _unsaved.remove(id);
      } catch (e) {
        debugPrint('[RefillQR] status for $id not saved yet: $e');
      }
    }
  }

  Future<void> _releaseStaleClaims(String businessId) async {
    final cutoff = TrustedClock.now().toUtc().subtract(_kStaleClaim);
    await _ref
        .read(supabaseClientProvider)
        .from('refill_requests')
        .update({
          'status': kRefillStatusNeedsReconciliation,
          'reject_reason': 'unknown_outcome',
        })
        .eq('business_id', businessId)
        .eq('status', 'processing')
        .lt('created_at', cutoff.toIso8601String());
  }
}
