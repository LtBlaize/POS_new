// lib/core/services/refill_request_service.dart
//
// Receives QR refill requests (public.refill_requests, inserted by the guest
// website) and sends them to the kitchen through SamgyupService.refillBatch,
// so the allowance check, per-session lock, 100%-discount line, kitchen round
// and audit behave exactly like a refill tapped by staff.
//
// Life of a request:
//   pending -> processing (atomic claim, one device wins) -> sent | rejected
//
//   * Items over their allowance are trimmed, not refused wholesale: the guest
//     asked for 3, 2 are left -> 2 are sent and result records 1 rejected.
//   * A locked device (PIN screen) does not claim anything. It leaves requests
//     pending for a device that is unlocked, because refills are attributed to
//     the active staff member.
//   * A request stuck in 'processing' (app killed mid-way) is never retried
//     automatically: its refill lines may already exist.
//
// Start it with ref.watch(refillRequestProvider) from a widget that stays
// mounted for the whole shift (see the note in the chat).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../features/auth/auth_provider.dart';
import '../providers/app_context_provider.dart';
import '../providers/staff_provider.dart';
import 'connectivity_service.dart';
import 'local_db_service.dart';
import 'samgyup_repository.dart';
import 'samgyup_service.dart';
import 'samgyup_sync_service.dart';

const _kSweepEvery = Duration(seconds: 15); // safety net if realtime misses one
const _kBatch = 20;

final refillRequestProvider = Provider<RefillRequestController>((ref) {
  final businessId = ref.watch(activeBusinessIdProvider);
  final c = RefillRequestController(ref, businessId);
  ref.listen<bool>(isOnlineProvider, (prev, next) {
    if (next && prev == false) c.schedule(immediate: true);
  });
  ref.onDispose(c.dispose);
  c.start();
  return c;
});

class RefillRequestController {
  final Ref _ref;
  final String? _businessId;
  final String _deviceId = const Uuid().v4();

  RealtimeChannel? _channel;
  Timer? _debounce;
  Timer? _poll;
  bool _sweeping = false;
  bool _again = false;
  bool _disposed = false;

  /// Final status writes that failed (offline). Retried at the next sweep.
  final Map<String, Map<String, dynamic>> _unreported = {};

  RefillRequestController(this._ref, this._businessId);

  void start() {
    if (_businessId == null) return;
    _subscribe();
    _poll = Timer.periodic(_kSweepEvery, (_) => schedule());
    schedule(immediate: true);
  }

  void dispose() {
    _disposed = true;
    _debounce?.cancel();
    _poll?.cancel();
    final ch = _channel;
    if (ch != null) {
      try {
        _ref.read(supabaseClientProvider).removeChannel(ch);
      } catch (_) {}
    }
  }

  void schedule({bool immediate = false}) {
    if (_disposed || _businessId == null) return;
    _debounce?.cancel();
    _debounce = Timer(
      immediate ? Duration.zero : const Duration(milliseconds: 300),
      () => unawaited(sweep()),
    );
  }

  void _subscribe() {
    if (!_ref.read(isOnlineProvider)) return; // the periodic sweep still runs
    try {
      _channel =
          _ref
              .read(supabaseClientProvider)
              .channel('refill_requests_$_businessId')
              .onPostgresChanges(
                event: PostgresChangeEvent.insert,
                schema: 'public',
                table: 'refill_requests',
                filter: PostgresChangeFilter(
                  type: PostgresChangeFilterType.eq,
                  column: 'business_id',
                  value: _businessId!,
                ),
                callback: (_) => schedule(immediate: true),
              )
              .subscribe();
    } catch (e) {
      debugPrint('[Refill] realtime subscribe failed: $e');
    }
  }

  List<Map<String, dynamic>> _rows(Object? r) =>
      List<Map<String, dynamic>>.from(r as List);

  Future<void> sweep() async {
    final businessId = _businessId;
    if (businessId == null || _disposed) return;
    if (!_ref.read(isOnlineProvider)) return;
    if (_sweeping) {
      _again = true;
      return;
    }
    _sweeping = true;
    try {
      final c = _ref.read(supabaseClientProvider);
      await _flushUnreported(c);

      // Locked device: leave requests for one that is unlocked.
      if (_ref.read(activeStaffProvider) == null) return;

      final rows = _rows(
        await c
            .from('refill_requests')
            .select()
            .eq('business_id', businessId)
            .eq('status', 'pending')
            .order('created_at')
            .limit(_kBatch),
      );
      for (final row in rows) {
        if (_disposed) return;
        await _handle(c, row);
      }
    } catch (e, s) {
      debugPrint('[Refill] sweep failed: $e\n$s');
    } finally {
      _sweeping = false;
      if (_again && !_disposed) {
        _again = false;
        schedule();
      }
    }
  }

  Future<void> _handle(SupabaseClient c, Map<String, dynamic> row) async {
    final id = row['id'] as String;

    // Claim: the update only matches while the row is still 'pending', so when
    // two devices race, exactly one gets a row back.
    final claimed = _rows(
      await c
          .from('refill_requests')
          .update({'status': 'processing', 'claimed_by': _deviceId})
          .eq('id', id)
          .eq('status', 'pending')
          .select('id'),
    );
    if (claimed.isEmpty) return;

    Map<String, dynamic> outcome;
    try {
      outcome = await _process(row);
    } catch (e, s) {
      debugPrint('[Refill] processing $id failed: $e\n$s');
      outcome = {'status': 'rejected', 'reject_reason': _short('error: $e')};
    }
    if (outcome['status'] != 'pending') {
      outcome['processed_at'] = DateTime.now().toUtc().toIso8601String();
    }
    await _report(c, id, outcome);
  }

  Future<Map<String, dynamic>> _process(Map<String, dynamic> row) async {
    final sessionId = row['session_id'] as String;
    final svc = _ref.read(samgyupServiceProvider);
    final repo = _ref.read(samgyupRepositoryProvider);

    var session = await repo.sessionById(sessionId);
    if (session == null) {
      // This device may not have pulled the session yet.
      await _ref.read(samgyupSyncProvider).pull();
      session = await repo.sessionById(sessionId);
    }
    if (session == null || !session.isOpen) return _rejected('session_closed');

    final requested = <String, int>{};
    for (final raw in row['items'] as List) {
      final m = Map<String, dynamic>.from(raw as Map);
      final qty = (m['qty'] as num).toInt();
      if (qty > 0) {
        final pid = m['product_id'] as String;
        requested[pid] = (requested[pid] ?? 0) + qty;
      }
    }
    if (requested.isEmpty) return _rejected('empty');

    // Same source the table session sheet uses for its refill basket.
    final menu = await _ref
        .read(localDbServiceProvider)
        .getProducts(session.businessId);
    final products = {for (final p in menu) p.id: p};

    // Trim each item to what the table is still allowed.
    final lines = <RefillLine>[];
    final result = <Map<String, dynamic>>[];
    for (final e in requested.entries) {
      final product = products[e.key];
      if (product == null) {
        result.add({'product_id': e.key, 'sent': 0, 'rejected': e.value});
        continue;
      }
      final a = await svc.allowance(sessionId, e.key);
      final left = a.remaining; // null = unlimited, 0 if not in a package
      final send = (left == null || e.value <= left) ? e.value : left;
      if (send > 0) lines.add(RefillLine(product: product, quantity: send));
      result.add({
        'product_id': e.key,
        'sent': send,
        'rejected': e.value - send,
      });
    }
    if (lines.isEmpty) return _rejected('limit_reached');

    try {
      // Takes the per-session lock and re-checks every line itself.
      await svc.refillBatch(sessionId: sessionId, lines: lines);
    } on SamgyupException catch (e) {
      // The lines reached the kitchen but the limit rows failed to save.
      // Report as sent (the kitchen has it) and flag it for staff.
      if (e.message.contains('counted against the limit')) {
        return {'status': 'sent', 'reject_reason': 'not_counted', 'result': result};
      }
      // PIN screen came up between the check and the send: nothing was written,
      // so hand the request back for an unlocked device.
      if (_ref.read(activeStaffProvider) == null) {
        return {'status': 'pending', 'claimed_by': null};
      }
      return _rejected(_short(e.message)); // staff-only text, never shown to guests
    }
    return {'status': 'sent', 'result': result};
  }

  Map<String, dynamic> _rejected(String reason) => {
    'status': 'rejected',
    'reject_reason': reason,
  };

  String _short(String s) => s.length > 120 ? s.substring(0, 120) : s;

  Future<void> _report(
    SupabaseClient c,
    String id,
    Map<String, dynamic> outcome,
  ) async {
    try {
      await c.from('refill_requests').update(outcome).eq('id', id);
      _unreported.remove(id);
    } catch (e) {
      debugPrint('[Refill] could not report $id, will retry: $e');
      _unreported[id] = outcome;
    }
  }

  Future<void> _flushUnreported(SupabaseClient c) async {
    if (_unreported.isEmpty) return;
    for (final e in Map<String, Map<String, dynamic>>.of(_unreported).entries) {
      await _report(c, e.key, e.value);
    }
  }
}