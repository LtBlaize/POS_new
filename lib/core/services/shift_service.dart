// lib/core/services/shift_service.dart

import 'package:fluxpoint/core/services/app_info.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';
import '../models/shift.dart';
import 'local_db_service.dart';
import 'connectivity_service.dart';
import 'shift_rules.dart';
import 'sync_queue_service.dart';

final shiftServiceProvider = Provider<ShiftService>((ref) {
  return ShiftService(
    ref.watch(localDbServiceProvider),
    Supabase.instance.client,
    syncQueue: ref.read(syncQueueServiceProvider),
    isOnline: () => ref.read(isOnlineProvider),
  );
});

class _OfflineSkip implements Exception {
  const _OfflineSkip();
}

/// True if [createdAt] falls inside [from, to]. DateTime.parse reads a string
/// ending in 'Z' as UTC and a naive string as local time, so both storage
/// formats resolve to the correct instant. String comparison does not.
bool _inWindow(Object? createdAt, DateTime from, DateTime to) {
  if (createdAt == null) return false;
  final t = DateTime.tryParse(createdAt as String);
  if (t == null) return false;
  return !t.isBefore(from) && !t.isAfter(to);
}

class ShiftService {
  final LocalDbService _db;
  final SupabaseClient _supabase;
  final SyncQueueService? _syncQueue;
  final bool Function() _isOnline;
  static const _net = Duration(seconds: 4);

  ShiftService(
    this._db,
    this._supabase, {
    SyncQueueService? syncQueue,
    bool Function()? isOnline,
  }) : _syncQueue = syncQueue,
       _isOnline = isOnline ?? (() => true);

  // ── Shift sync (upsert by id, so replays are safe) ─────────────────────────

  Future<bool> _hasPendingSync(String shiftId) async {
    final d = await _db.db;
    final r = await d.rawQuery(
      "SELECT 1 FROM sync_queue WHERE record_id = ? AND operation = 'upsert_shift' AND status = 'pending' LIMIT 1",
      [shiftId],
    );
    return r.isNotEmpty;
  }

  /// A shift opened offline that hasn't reached the server yet.
  @visibleForTesting
  Future<CashierShift?> pendingLocalOpenShiftForTest(
    String businessId,
    String staffId,
  ) => _pendingLocalOpenShift(businessId, staffId);

  Future<CashierShift?> _pendingLocalOpenShift(
    String businessId,
    String staffId,
  ) async {
    final d = await _db.db;
    final rows = await d.rawQuery(
      '''
      SELECT * FROM cashier_shifts
      WHERE business_id = ? AND staff_id = ? AND status = 'open'
        AND id IN (SELECT record_id FROM sync_queue
                   WHERE operation = 'upsert_shift'
                     AND status IN ('pending','failed'))
      ORDER BY opened_at DESC LIMIT 1
    ''',
      [businessId, staffId],
    );
    return rows.isEmpty ? null : _shiftFromMap(rows.first);
  }

  /// Push the local row now if online and nothing older is queued for it;
  /// otherwise queue it. (Pushing directly past a queued entry could let the
  /// older queued state overwrite the newer one.)
  Future<void> _pushShift(String shiftId) async {
    final d = await _db.db;
    final rows = await d.query(
      'cashier_shifts',
      where: 'id = ?',
      whereArgs: [shiftId],
      limit: 1,
    );
    if (rows.isEmpty) return;
    final row = Map<String, dynamic>.from(rows.first);
    // FP-072: stamp the build on the server copy only. Not stored locally,
    // so no local schema change is needed.
    row['app_version'] = await AppInfo.version();
    // Never overwrite a server device_id with null: a local row rebuilt from
    // the server copy used to lose it (84 of 86 closed shifts have null).
    if (row['device_id'] == null) row.remove('device_id');
    // SQLite keeps force_closed as 0/1; the server column is boolean.
    if (row.containsKey('force_closed')) {
      row['force_closed'] =
          row['force_closed'] == 1 || row['force_closed'] == true;
    }

    if (_isOnline() && !await _hasPendingSync(shiftId)) {
      try {
        await _supabase
            .from('cashier_shifts')
            .upsert(row, onConflict: 'id')
            .timeout(_net);
        return;
      } catch (e) {
        debugPrint('[Shift] sync failed, queuing: $e');
      }
    }
    await _syncQueue?.enqueue(
      operation: 'upsert_shift',
      tableName: 'cashier_shifts',
      recordId: shiftId,
      payload: row,
    );
  }

  // ── Device ID ──────────────────────────────────────────────────────────────

  static String? _cachedDeviceId;

  Future<String> _getDeviceId() async {
    if (_cachedDeviceId != null) return _cachedDeviceId!;
    final prefs = await SharedPreferences.getInstance();
    var id = prefs.getString('device_id');
    if (id == null) {
      id = const Uuid().v4();
      await prefs.setString('device_id', id);
    }
    _cachedDeviceId = id;
    return id;
  }

  // ── Open Shift ─────────────────────────────────────────────────────────────

  Future<CashierShift> openShift({
    required String businessId,
    required String staffId,
    required String staffName,
    required double openingCash,
  }) async {
    final deviceId = await _getDeviceId();
    final existing = await getOpenShift(
      businessId: businessId,
      staffId: staffId,
      deviceId: deviceId,
    );
    if (existing != null) return existing;

    final id = const Uuid().v4();
    final now = DateTime.now().toUtc();

    final payload = {
      'id': id,
      'business_id': businessId,
      'staff_id': staffId,
      'staff_name': staffName,
      'device_id': deviceId,
      'opening_cash': openingCash,
      'opened_at': now.toIso8601String(),
      'status': 'open',
      'total_sales': 0.0,
      'cash_sales': 0.0,
      'gcash_sales': 0.0,
      'other_sales': 0.0,
      'credit_given': 0.0,
      'credits_paid': 0.0,
      'expenses': 0.0,
    };

    final d = await _db.db;
    await d.insert(
      'cashier_shifts',
      payload,
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
    await _pushShift(id);

    final shift = CashierShift(
      id: id,
      businessId: businessId,
      staffId: staffId,
      staffName: staffName,
      openingCash: openingCash,
      openedAt: now,
      status: ShiftStatus.open,
    );

    return shift;
  }

  // ── Get Open Shift ─────────────────────────────────────────────────────────

  Future<CashierShift?> getOpenShift({
    required String businessId,
    required String staffId,
    String? deviceId,
  }) async {
    final resolvedDeviceId = deviceId ?? await _getDeviceId();

    if (_isOnline()) {
      try {
        final rows = await _supabase
            .from('cashier_shifts')
            .select()
            .eq('business_id', businessId)
            .eq('staff_id', staffId)
            .eq('status', 'open')
            .order('opened_at', ascending: false)
            .limit(1)
            .timeout(_net);
        await _reconcileLocalOpen(
          businessId,
          staffId,
          rows.map((r) => r['id'] as String).toSet(),
        );
        if (rows.isNotEmpty) {
          final shift = _shiftFromMap(rows.first);
          // Unsynced local change (e.g. closed offline) is newer than the server.
          if (await _hasPendingSync(shift.id)) {
            return _pendingLocalOpenShift(businessId, staffId);
          }
          final d = await _db.db;
          await d.insert(
            'cashier_shifts',
            _shiftToRow(
              shift,
              deviceId:
                  (rows.first['device_id'] as String?) ?? resolvedDeviceId,
            ),
            conflictAlgorithm: ConflictAlgorithm.replace,
          );
          return shift;
        }
        // Server has none: keep a shift opened offline that hasn't synced yet.
        return await _pendingLocalOpenShift(businessId, staffId);
      } catch (_) {}
    }

    // Offline fallback
    final d = await _db.db;
    final rows = await d.query(
      'cashier_shifts',
      where:
          'business_id = ? AND staff_id = ? AND status = ? AND device_id = ?',
      whereArgs: [businessId, staffId, 'open', resolvedDeviceId],
      orderBy: 'opened_at DESC',
      limit: 1,
    );
    if (rows.isEmpty) {
      final fallback = await d.query(
        'cashier_shifts',
        where: 'business_id = ? AND staff_id = ? AND status = ?',
        whereArgs: [businessId, staffId, 'open'],
        orderBy: 'opened_at DESC',
        limit: 1,
      );
      if (fallback.isEmpty) return null;
      return _shiftFromMap(fallback.first);
    }
    return _shiftFromMap(rows.first);
  }

  // ── Close Shift ────────────────────────────────────────────────────────────

  Future<CashierShift> closeShift({
    required String shiftId,
    required double actualCashCount,
    String? notes,
    String? closedByStaffId,
    String? closedByStaffName,
    bool forced = false,
    String? forceReason,
    String? varianceReason,
    bool zeroConfirmed = false,
    double? varianceThreshold,
  }) async {
    final shift = await _getShiftById(shiftId);
    if (shift == null) throw Exception('Shift not found');

    // Push pending sales first so the server path is usable and totals match.
    if (_isOnline()) {
      try {
        await _syncQueue?.flushQueue().timeout(const Duration(seconds: 20));
      } catch (e) {
        debugPrint('[ShiftClose] pre-close flush incomplete: $e');
      }
    }

    final summary = await _computeShiftSummary(
      shiftId: shift.id,
      businessId: shift.businessId,
      staffId: shift.staffId,
      from: shift.openedAt,
      to: DateTime.now().toUtc(),
    );

    final now = DateTime.now().toUtc();
    // Read the running expense total from local DB
    final d2 = await _db.db;
    final expRows = await d2.query(
      'cashier_shifts',
      columns: ['expenses'],
      where: 'id = ?',
      whereArgs: [shiftId],
    );
    // FP-058: a shift this device never stored reads 0 locally. Take the
    // largest of local, loaded and server values, so a close never writes
    // a lower expense total than the server already has.
    final localExpenses =
        (expRows.firstOrNull?['expenses'] as num?)?.toDouble();
    final serverExpenses = await _fetchServerExpenses(shiftId);
    final expenses = pickExpenses(
      local: pickExpenses(local: localExpenses, server: shift.expenses),
      server: serverExpenses,
    );
    final expectedAtClose = expectedCashFrom(
      openingCash: shift.openingCash,
      cashSales: summary['cash_sales']!,
      creditsPaid: summary['credits_paid']!,
      expenses: expenses,
    );

    // FP-073, FP-083: judge the count against the expected cash that is
    // stored below, before anything is written.
    final countKind = classifyCount(expectedAtClose, actualCashCount);
    final needsZeroConfirm = countKind == CountClass.zero && !zeroConfirmed;
    final reasonMissing =
        (varianceReason ?? '').trim().isEmpty &&
        countKind != CountClass.ok &&
        varianceNeedsReason(
          expectedAtClose,
          actualCashCount,
          varianceThreshold,
        );
    if (needsZeroConfirm || reasonMissing) {
      throw CountNeedsConfirmation(
        expected: expectedAtClose,
        needsZeroConfirm: needsZeroConfirm,
        needsReason: reasonMissing,
      );
    }

    final updates = {
      'status': 'closed',
      'closed_at': now.toIso8601String(),
      'actual_cash_count': actualCashCount,
      'notes': notes,
      'total_sales': summary['total_sales'],
      'cash_sales': summary['cash_sales'],
      'gcash_sales': summary['gcash_sales'],
      'other_sales': summary['other_sales'],
      'credit_given': summary['credit_given'],
      'credits_paid': summary['credits_paid'],
      'expenses': expenses,
      // FP-058: who closed it. The opening cashier stays in staff_id/staff_name.
      'closed_by_staff_id': closedByStaffId ?? shift.staffId,
      'closed_by_staff_name': closedByStaffName ?? shift.staffName,
      'force_closed': forced ? 1 : 0,
      'force_close_reason': forceReason,
      'expected_cash': expectedAtClose,
      'variance_reason': varianceReason,
    };

    final d = await _db.db;
    final rowsAffected = await d.update(
      'cashier_shifts',
      updates,
      where: 'id = ?',
      whereArgs: [shiftId],
    );
    if (rowsAffected == 0) {
      await d.insert('cashier_shifts', {
        ..._shiftToRow(shift),
        ...updates,
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }
    await _pushShift(shiftId); // syncs now, or queues for later

    final closed = shift.copyWith(
      status: ShiftStatus.closed,
      closedAt: now,
      actualCashCount: actualCashCount,
      notes: notes,
      totalSales: summary['total_sales']!,
      cashSales: summary['cash_sales']!,
      gcashSales: summary['gcash_sales']!,
      otherSales: summary['other_sales']!,
      creditGiven: summary['credit_given']!,
      creditsPaid: summary['credits_paid']!,
      expenses: expenses,
      closedByStaffId: closedByStaffId ?? shift.staffId,
      closedByStaffName: closedByStaffName ?? shift.staffName,
      forceClosed: forced,
      forceCloseReason: forceReason,
      expectedCashAtClose: expectedAtClose,
      varianceReason: varianceReason,
    );

    debugPrint('[ShiftClose] Closed shift: ${closed.id}');

    return closed;
  }

  // ── Live totals preview ────────────────────────────────────────────────────

  Future<double?> _fetchServerExpenses(String shiftId) async {
    if (!_isOnline()) return null;
    try {
      final rows = await _supabase
          .from('cashier_shifts')
          .select('expenses')
          .eq('id', shiftId)
          .limit(1)
          .timeout(_net);
      if (rows.isEmpty) return null;
      return (rows.first['expenses'] as num?)?.toDouble();
    } catch (e) {
      debugPrint('[ShiftClose] server expenses lookup failed: $e');
      return null;
    }
  }

  /// All open shifts of a business, oldest first (stale-shift banner, FP-058).
  /// Server first, local table when offline.
  Future<List<CashierShift>> getOpenShiftsForBusiness(String businessId) async {
    if (_isOnline()) {
      try {
        final rows = await _supabase
            .from('cashier_shifts')
            .select()
            .eq('business_id', businessId)
            .eq('status', 'open')
            .order('opened_at', ascending: true)
            .timeout(_net);
        return rows.map(_shiftFromMap).toList();
      } catch (e) {
        debugPrint('[Shift] business open-shift lookup failed: $e');
      }
    }
    final d = await _db.db;
    final rows = await d.query(
      'cashier_shifts',
      where: 'business_id = ? AND status = ?',
      whereArgs: [businessId, 'open'],
      orderBy: 'opened_at ASC',
    );
    return rows.map(_shiftFromMap).toList();
  }

  /// A shift closed elsewhere (for example force-closed by a manager) stays
  /// open in this device's local table. Mark it closed here, so the offline
  /// fallback cannot bring it back. Only rows the server says are closed and
  /// that have nothing waiting to sync are touched, so a shift opened offline
  /// is never hidden. No network call when nothing disagrees.
  Future<void> _reconcileLocalOpen(
    String businessId,
    String staffId,
    Set<String> serverOpenIds,
  ) async {
    final d = await _db.db;
    final local = await d.query(
      'cashier_shifts',
      columns: ['id'],
      where: 'business_id = ? AND staff_id = ? AND status = ?',
      whereArgs: [businessId, staffId, 'open'],
    );
    final candidates = <String>[];
    for (final r in local) {
      final id = r['id'] as String;
      if (serverOpenIds.contains(id)) continue;
      if (await _hasPendingSync(id)) continue;
      candidates.add(id);
    }
    if (candidates.isEmpty) return;
    try {
      final closed = await _supabase
          .from('cashier_shifts')
          .select()
          .inFilter('id', candidates)
          .eq('status', 'closed')
          .timeout(_net);
      for (final row in closed) {
        final update = _shiftToRow(_shiftFromMap(row))..remove('id');
        await d.update(
          'cashier_shifts',
          update,
          where: 'id = ?',
          whereArgs: [row['id']],
        );
        debugPrint('[Shift] ${row['id']} was closed on another device');
      }
    } catch (e) {
      debugPrint('[Shift] local reconcile failed: $e');
    }
  }

  Future<CashierShift> withLiveTotals(CashierShift shift) async {
    final summary = await _computeShiftSummary(
      shiftId: shift.id,
      businessId: shift.businessId,
      staffId: shift.staffId,
      from: shift.openedAt,
      to: DateTime.now().toUtc(),
    );
    return shift.copyWith(
      totalSales: summary['total_sales'],
      cashSales: summary['cash_sales'],
      gcashSales: summary['gcash_sales'],
      otherSales: summary['other_sales'],
      creditGiven: summary['credit_given'],
      creditsPaid: summary['credits_paid'],
    );
  }

  // ── Compute shift totals from orders ───────────────────────────────────────
  Future<bool> _isOwnerStaff(String businessId, String staffId) async {
    final d = await _db.db;
    final r = await d.query(
      'staff_members',
      columns: ['role'],
      where: 'id = ? AND business_id = ?',
      whereArgs: [staffId, businessId],
      limit: 1,
    );
    return r.isNotEmpty && r.first['role'] == 'owner';
  }

  Future<Map<String, double>> _computeShiftSummary({
    String? shiftId,
    required String businessId,
    required String staffId,
    required DateTime from,
    required DateTime to,
  }) async {
    double totalSales = 0;
    double cashSales = 0;
    double gcashSales = 0;
    double otherSales = 0;
    double creditGiven = 0;
    double creditsPaid = 0;

    final includeUnassigned = await _isOwnerStaff(businessId, staffId);
    final seen = <String>{};
    final splitOrderIds = <String>[];
    final splitTips = <String, double>{};

    void tally(Map<String, dynamic> o) {
      final paidAt = o['paid_at'];
      final isPaid = paidAt != null;
      if (!isPaid) return;
      if (o['status'] == 'cancelled') return; // voided orders are not sales
      if (!seen.add(o['id'] as String)) return; // never count an order twice

      // Tips go straight to staff: not sales, not drawer cash.
      final tip = (o['tip_amount'] as num?)?.toDouble() ?? 0.0;
      final amount = (o['total_amount'] as num).toDouble() - tip;
      final isSplit =
          o['is_split_payment'] == true || o['is_split_payment'] == 1;

      if (isSplit) {
        // Defer — real per-method breakdown comes from order_payments,
        // fetched in one batch below to avoid N+1 queries.
        splitOrderIds.add(o['id'] as String);
        splitTips[o['id'] as String] = tip;
        totalSales += amount;
        return;
      }

      final method = o['payment_method'] as String? ?? '';
      totalSales += amount;

      switch (method) {
        case 'cash':
          cashSales += amount;
        case 'gcash':
        case 'maya':
        case 'e_wallet':
          gcashSales += amount;
        case 'credit':
          creditGiven += amount;
          totalSales -= amount; // credit sales are not collected cash
        default:
          otherSales += amount;
      }
    }

    Future<void> tallySplitOrders() async {
      if (splitOrderIds.isEmpty) return;

      List<Map<String, dynamic>> legs;
      try {
        if (!_isOnline()) throw const _OfflineSkip();
        final res = await _supabase
            .from('order_payments')
            .select('order_id, method, amount')
            .inFilter('order_id', splitOrderIds);
        legs = List<Map<String, dynamic>>.from(res as List);
      } catch (_) {
        final d = await _db.db;
        final placeholders = List.filled(splitOrderIds.length, '?').join(',');
        final rows = await d.rawQuery(
          'SELECT order_id, method, amount FROM order_payments '
          'WHERE order_id IN ($placeholders)',
          splitOrderIds,
        );
        legs = rows.map((r) => Map<String, dynamic>.from(r)).toList();
      }

      // Group legs per order. The tip comes out of the cash leg first
      // (customers tip in cash), then out of other non-credit legs.
      final byOrder = <String, List<Map<String, dynamic>>>{};
      for (final leg in legs) {
        byOrder.putIfAbsent(leg['order_id'] as String, () => []).add(leg);
      }

      int rank(Map<String, dynamic> l) {
        final m = l['method'];
        if (m == 'cash') return 0;
        if (m == 'credit') return 2;
        return 1;
      }

      for (final entry in byOrder.entries) {
        var tipLeft = splitTips[entry.key] ?? 0.0;
        final ordered = [...entry.value]
          ..sort((a, b) => rank(a).compareTo(rank(b)));

        for (final leg in ordered) {
          var amount = (leg['amount'] as num).toDouble();
          final method = leg['method'] as String;

          if (method != 'credit' && tipLeft > 0) {
            final take = tipLeft < amount ? tipLeft : amount;
            amount -= take;
            tipLeft -= take;
          }

          switch (method) {
            case 'cash':
              cashSales += amount;
            case 'gcash':
            case 'maya':
            case 'e_wallet':
              gcashSales += amount;
            case 'credit':
              creditGiven += amount;
              totalSales -= amount; // utang is counted when collected
            default:
              otherSales += amount;
          }
        }
      }
    }

    try {
      // Offline, or sales/payments still waiting to sync: the server doesn't
      // have them yet, so compute from this device's local data instead.
      if (!_isOnline() || await _db.pendingOrderQueueCount() > 0) {
        throw const _OfflineSkip();
      }
      // ── Tally paid orders ──────────────────────────────────────────────────
      // Orders stamped with this shift's id: exact match, no time window.
      if (shiftId != null) {
        final stamped = await _supabase
            .from('orders')
            .select(
              'id, total_amount, tip_amount, payment_method, status, paid_at, is_split_payment',
            )
            .eq('business_id', businessId)
            .eq('shift_id', shiftId);
        for (final o in stamped) {
          tally(o);
        }
      }
      // Legacy orders (no shift_id): match by cashier + time window.
      final assignedOrders = await _supabase
          .from('orders')
          .select(
            'id, total_amount, tip_amount, payment_method, status, paid_at, is_split_payment',
          )
          .eq('business_id', businessId)
          .eq('cashier_id', staffId)
          .isFilter('shift_id', null)
          .gte('created_at', from.toUtc().toIso8601String())
          .lte('created_at', to.toUtc().toIso8601String());

      for (final o in assignedOrders) {
        tally(o);
      }

      // Also include orders with no cashier_id (owner-placed orders on older
      // accounts that were created before the staff row existed)
      if (includeUnassigned) {
        final nullCashierOrders = await _supabase
            .from('orders')
            .select(
              'id, total_amount, tip_amount, payment_method, status, paid_at, is_split_payment',
            )
            .eq('business_id', businessId)
            .isFilter('cashier_id', null)
            .isFilter('shift_id', null)
            .gte('created_at', from.toUtc().toIso8601String())
            .lte('created_at', to.toUtc().toIso8601String());

        for (final o in nullCashierOrders) {
          tally(o);
        }
      }

      // ── Tally credits paid (payments collected on existing utang) ──────────
      try {
        final payments = await _supabase
            .from('credit_transactions')
            .select('amount')
            .eq('business_id', businessId)
            .eq('type', 'payment')
            .gte('created_at', from.toUtc().toIso8601String())
            .lte('created_at', to.toUtc().toIso8601String());

        for (final p in payments) {
          creditsPaid += (p['amount'] as num).toDouble();
        }
      } catch (_) {}

      await tallySplitOrders();
    } catch (_) {
      // ── Full offline fallback ──────────────────────────────────────────────
      final d = await _db.db;

      final rows = await d.rawQuery(
        '''
        SELECT id, total_amount, tip_amount, payment_method, status, paid_at,
               is_split_payment, created_at, shift_id
        FROM orders
        WHERE business_id = ?
          AND paid_at IS NOT NULL
          AND status != 'cancelled'
          AND (shift_id = ? OR (shift_id IS NULL AND (cashier_id = ? OR (cashier_id IS NULL AND ? = 1))))
      ''',
        [businessId, shiftId ?? '', staffId, includeUnassigned ? 1 : 0],
      );
      for (final o in rows) {
        // Compare as instants, not strings (local rows are stored in local time).
        if (o['shift_id'] == null && !_inWindow(o['created_at'], from, to)) {
          continue;
        }
        tally(o);
      }
      await tallySplitOrders();

      // Credits paid — offline
      try {
        final paymentRows = await d.rawQuery(
          '''
          SELECT amount FROM credit_transactions
          WHERE type = 'payment'
            AND created_at >= ? AND created_at <= ?
        ''',
          [from.toUtc().toIso8601String(), to.toUtc().toIso8601String()],
        );
        for (final p in paymentRows) {
          creditsPaid += (p['amount'] as num).toDouble();
        }
      } catch (_) {}
    }

    return {
      'total_sales': totalSales,
      'cash_sales': cashSales,
      'gcash_sales': gcashSales,
      'other_sales': otherSales,
      'credit_given': creditGiven,
      'credits_paid': creditsPaid,
    };
  }

  Future<CashierShift?> _getShiftById(String shiftId) async {
    final d = await _db.db;
    final local = await d.query(
      'cashier_shifts',
      where: 'id = ?',
      whereArgs: [shiftId],
      limit: 1,
    );
    if (local.isNotEmpty) return _shiftFromMap(local.first);
    if (_isOnline()) {
      try {
        final rows = await _supabase
            .from('cashier_shifts')
            .select()
            .eq('id', shiftId)
            .limit(1)
            .timeout(_net);
        if (rows.isNotEmpty) return _shiftFromMap(rows.first);
      } catch (e) {
        debugPrint('[Shift] server lookup of shift $shiftId failed: $e');
      }
    }
    return null;
  }

  // ── Log expense ────────────────────────────────────────────────────────────

  Future<void> logExpense({
    required String shiftId,
    required String businessId,
    required double amount,
    required String description,
  }) async {
    // 1. Update local SQLite first so UI reflects change immediately
    final d = await _db.db;
    await d.rawUpdate(
      'UPDATE cashier_shifts SET expenses = expenses + ? WHERE id = ?',
      [amount, shiftId],
    );

    // 2. Sync to Supabase
    try {
      await _supabase.rpc(
        'increment_shift_expenses',
        params: {'p_shift_id': shiftId, 'p_amount': amount},
      );
    } catch (_) {
      // Non-fatal — local value is correct, Supabase will be updated
      // at shift close when the full summary is written.
    }
  }

  Future<double> getExpenses(String shiftId) async {
    final d = await _db.db;
    final rows = await d.query(
      'cashier_shifts',
      columns: ['expenses'],
      where: 'id = ?',
      whereArgs: [shiftId],
    );
    if (rows.isEmpty) return 0;
    return (rows.first['expenses'] as num? ?? 0).toDouble();
  }

  // ── Shift history ──────────────────────────────────────────────────────────

  Future<List<CashierShift>> getShiftHistory({
    required String businessId,
    required String staffId,
    int limit = 20,
  }) async {
    try {
      final rows = await _supabase
          .from('cashier_shifts')
          .select()
          .eq('business_id', businessId)
          .eq('staff_id', staffId)
          .order('opened_at', ascending: false)
          .limit(limit);
      return rows.map(_shiftFromMap).toList();
    } catch (_) {
      final d = await _db.db;
      final rows = await d.query(
        'cashier_shifts',
        where: 'business_id = ? AND staff_id = ?',
        whereArgs: [businessId, staffId],
        orderBy: 'opened_at DESC',
        limit: limit,
      );
      return rows.map(_shiftFromMap).toList();
    }
  }

  /// Newest closed shift of this cashier, for reprinting. Reads this device as
  /// well as the server, because a shift closed offline may not be there yet.
  Future<CashierShift?> lastClosedShift({
    required String businessId,
    required String staffId,
  }) async {
    final d = await _db.db;
    final rows = await d.query(
      'cashier_shifts',
      where: "business_id = ? AND staff_id = ? AND status = 'closed'",
      whereArgs: [businessId, staffId],
      orderBy: 'closed_at DESC',
      limit: 1,
    );
    final found = rows.map(_shiftFromMap).toList();

    if (_isOnline()) {
      try {
        found.addAll(
          await getShiftHistory(
            businessId: businessId,
            staffId: staffId,
          ).timeout(_net),
        );
      } catch (e) {
        debugPrint('[Shift] last closed shift lookup failed: $e');
      }
    }

    final closed =
        found
            .where((s) => s.status == ShiftStatus.closed && s.closedAt != null)
            .toList()
          ..sort((a, b) => b.closedAt!.compareTo(a.closedAt!));
    return closed.isEmpty ? null : closed.first;
  }

  // ── Mappers ────────────────────────────────────────────────────────────────

  CashierShift _shiftFromMap(Map<String, dynamic> r) => CashierShift(
    id: r['id'] as String,
    businessId: r['business_id'] as String,
    staffId: r['staff_id'] as String,
    staffName: r['staff_name'] as String,
    openingCash: (r['opening_cash'] as num).toDouble(),
    openedAt: DateTime.parse(r['opened_at'] as String).toLocal(),
    status: r['status'] == 'open' ? ShiftStatus.open : ShiftStatus.closed,
    closedAt:
        r['closed_at'] != null
            ? DateTime.parse(r['closed_at'] as String).toLocal()
            : null,
    actualCashCount:
        r['actual_cash_count'] != null
            ? (r['actual_cash_count'] as num).toDouble()
            : null,
    notes: r['notes'] as String?,
    closedByStaffId: r['closed_by_staff_id'] as String?,
    closedByStaffName: r['closed_by_staff_name'] as String?,
    forceClosed: r['force_closed'] == true || r['force_closed'] == 1,
    forceCloseReason: r['force_close_reason'] as String?,
    expectedCashAtClose: (r['expected_cash'] as num?)?.toDouble(),
    varianceReason: r['variance_reason'] as String?,
    totalSales: (r['total_sales'] as num? ?? 0).toDouble(),
    cashSales: (r['cash_sales'] as num? ?? 0).toDouble(),
    gcashSales: (r['gcash_sales'] as num? ?? 0).toDouble(),
    otherSales: (r['other_sales'] as num? ?? 0).toDouble(),
    creditGiven: (r['credit_given'] as num? ?? 0).toDouble(),
    creditsPaid: (r['credits_paid'] as num? ?? 0).toDouble(),
    expenses: (r['expenses'] as num? ?? 0).toDouble(),
  );

  Map<String, dynamic> _shiftToRow(CashierShift s, {String? deviceId}) => {
    'id': s.id,
    'business_id': s.businessId,
    'staff_id': s.staffId,
    'staff_name': s.staffName,
    'opening_cash': s.openingCash,
    'opened_at': s.openedAt.toUtc().toIso8601String(),
    'status': s.status == ShiftStatus.open ? 'open' : 'closed',
    'closed_at': s.closedAt?.toUtc().toIso8601String(),
    'actual_cash_count': s.actualCashCount,
    'notes': s.notes,
    'closed_by_staff_id': s.closedByStaffId,
    'closed_by_staff_name': s.closedByStaffName,
    'force_closed': s.forceClosed ? 1 : 0,
    'force_close_reason': s.forceCloseReason,
    'expected_cash': s.expectedCashAtClose,
    'variance_reason': s.varianceReason,
    'total_sales': s.totalSales,
    'cash_sales': s.cashSales,
    'gcash_sales': s.gcashSales,
    'other_sales': s.otherSales,
    'credit_given': s.creditGiven,
    'credits_paid': s.creditsPaid,
    'expenses': s.expenses,
    if (deviceId != null) 'device_id': deviceId,
  };
}
