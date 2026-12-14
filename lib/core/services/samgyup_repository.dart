// lib/core/services/samgyup_repository.dart
//
// Local (SQLite) access for Samgyup mode.
//
// Every write that must reach Supabase commits its data row and its
// sync_queue entry in ONE transaction (writeGuarded + enqueueTxn), so a crash
// can never leave a row without its queue entry or the reverse.
//
// Payload rules (see samgyup_sync_ops.dart):
//   * every op of a session whose order exists carries 'order_id', which puts
//     it on conflict key order:<id> (replays after insert_order, in order);
//   * versioned updates carry 'expected_version' = the version this device
//     last saw. This file does NOT bump the local version after queuing an
//     update: no session gets more than one versioned update from this
//     device (close), and guest packages get at most one (deactivate).
//     Pull-sync overwrites the local version with the server's.

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:sqflite/sqflite.dart';

import '../models/samgyup.dart';
import '../utils/session_bill_plan.dart';
import 'local_db_service.dart';

/// Bumped after every local Samgyup write and every pull merge. Providers
/// watch it to re-query SQLite (same pattern as localOrdersRevisionProvider).
final samgyupRevisionProvider = StateProvider<int>((ref) => 0);

final samgyupRepositoryProvider = Provider<SamgyupRepository>(
  (ref) => SamgyupRepository(ref.read(localDbServiceProvider)),
);

/// One product included in a package. max_per_head null = unlimited.
class SamgyupPackageItem {
  final String id;
  final String businessId;
  final String packageId;
  final String productId;
  final String productName;
  final int? maxPerHead;
  final bool isActive;
  final int version;

  const SamgyupPackageItem({
    required this.id,
    required this.businessId,
    required this.packageId,
    required this.productId,
    required this.productName,
    this.maxPerHead,
    this.isActive = true,
    this.version = 1,
  });

  factory SamgyupPackageItem.fromMap(Map<String, dynamic> m) {
    final active = m['is_active'];
    return SamgyupPackageItem(
      id: m['id'] as String,
      businessId: m['business_id'] as String,
      packageId: m['package_id'] as String,
      productId: m['product_id'] as String,
      productName: m['product_name'] as String,
      maxPerHead: (m['max_per_head'] as num?)?.toInt(),
      isActive: active == null ? true : (active is bool ? active : active == 1),
      version: (m['version'] as num?)?.toInt() ?? 1,
    );
  }
}

class SamgyupRepository {
  final LocalDbService _local;
  SamgyupRepository(this._local);

  static String _nowIso() => DateTime.now().toUtc().toIso8601String();

  // ── Reads ──────────────────────────────────────────────────────────────

  Future<List<SamgyupPackage>> getPackages(
    String businessId, {
    bool activeOnly = true,
  }) async {
    final d = await _local.db;
    final rows = await d.query(
      'samgyup_packages',
      where: activeOnly ? 'business_id = ? AND is_active = 1' : 'business_id = ?',
      whereArgs: [businessId],
      orderBy: 'sort_order, name',
    );
    return rows.map(SamgyupPackage.fromMap).toList();
  }

  Future<List<SamgyupPackageItem>> getPackageItems(
    String packageId, {
    bool activeOnly = true,
  }) async {
    final d = await _local.db;
    final rows = await d.query(
      'samgyup_package_items',
      where: activeOnly ? 'package_id = ? AND is_active = 1' : 'package_id = ?',
      whereArgs: [packageId],
      orderBy: 'product_name',
    );
    return rows.map(SamgyupPackageItem.fromMap).toList();
  }

  /// Active package items for one product, across all packages.
  Future<List<SamgyupPackageItem>> activeItemsForProduct(
    String businessId,
    String productId,
  ) async {
    final d = await _local.db;
    final rows = await d.query(
      'samgyup_package_items',
      where: 'business_id = ? AND product_id = ? AND is_active = 1',
      whereArgs: [businessId, productId],
    );
    return rows.map(SamgyupPackageItem.fromMap).toList();
  }

  Future<SamgyupSession?> _sessionWhere(String where, List<Object?> args) async {
    final d = await _local.db;
    final rows = await d.query(
      'samgyup_sessions',
      where: where,
      whereArgs: args,
      orderBy: 'started_at DESC',
      limit: 1,
    );
    return rows.isEmpty ? null : SamgyupSession.fromMap(rows.first);
  }

  Future<SamgyupSession?> sessionById(String id) =>
      _sessionWhere('id = ?', [id]);

  Future<SamgyupSession?> sessionForOrder(String orderId) =>
      _sessionWhere('order_id = ?', [orderId]);

  Future<SamgyupSession?> openSessionForTable(String tableId) =>
      _sessionWhere("table_id = ? AND status = 'open'", [tableId]);

  Future<List<SamgyupSession>> openSessions(String businessId) async {
    final d = await _local.db;
    final rows = await d.query(
      'samgyup_sessions',
      where: "business_id = ? AND status = 'open'",
      whereArgs: [businessId],
      orderBy: 'started_at',
    );
    return rows.map(SamgyupSession.fromMap).toList();
  }

  Future<List<GuestPackage>> guestPackages(String sessionId) async {
    final d = await _local.db;
    final rows = await d.query(
      'samgyup_guest_packages',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'created_at, id',
    );
    return rows.map(GuestPackage.fromMap).toList();
  }

  Future<List<ClockEvent>> clockEvents(String sessionId) async {
    final d = await _local.db;
    final rows = await d.query(
      'samgyup_clock_events',
      where: 'session_id = ?',
      whereArgs: [sessionId],
    );
    return rows.map(ClockEvent.fromMap).toList();
  }

  Future<List<Refill>> refills(String sessionId) async {
    final d = await _local.db;
    final rows = await d.query(
      'samgyup_refills',
      where: 'session_id = ?',
      whereArgs: [sessionId],
      orderBy: 'created_at',
    );
    return rows.map(Refill.fromMap).toList();
  }

  /// The session a bill belongs to: the first bill (session.order_id) or a
  /// follow-up bill (orders.samgyup_session_id). Null for any other order.
  Future<SamgyupSession?> sessionForBill(String orderId) async {
    final direct = await sessionForOrder(orderId);
    if (direct != null) return direct;
    final d = await _local.db;
    final rows = await d.query(
      'orders',
      columns: ['samgyup_session_id'],
      where: 'id = ?',
      whereArgs: [orderId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final sid = rows.first['samgyup_session_id'] as String?;
    return sid == null ? null : sessionById(sid);
  }

  /// Every bill of a session that this device has, oldest first.
  Future<List<SessionBill>> billsForSession(SamgyupSession s) async {
    final d = await _local.db;
    final rows = await d.rawQuery(
      'SELECT id, paid_at, status, total_amount, created_at FROM orders '
      'WHERE id = ? OR samgyup_session_id = ? ORDER BY created_at',
      [s.orderId ?? '', s.id],
    );
    return [
      for (final r in rows)
        SessionBill(
          id: r['id'] as String,
          paid: r['paid_at'] != null,
          cancelled: r['status'] == 'cancelled',
          totalCents: (((r['total_amount'] as num?) ?? 0) * 100).round(),
          createdAt: DateTime.parse(r['created_at'] as String),
        ),
    ];
  }

  /// Order number of a local order, for display. Null if not on this device.
  Future<int?> orderNumberOf(String orderId) async {
    final d = await _local.db;
    final rows = await d.query(
      'orders',
      columns: ['order_number'],
      where: 'id = ?',
      whereArgs: [orderId],
      limit: 1,
    );
    return rows.isEmpty ? null : (rows.first['order_number'] as num).toInt();
  }

  /// Guest package ids that already have an overtime line on ANY bill of the
  /// session (so overtime is never charged twice across bills).
  Future<Set<String>> overtimeGuestPackageIdsForSession(
    SamgyupSession s,
  ) async {
    final d = await _local.db;
    final rows = await d.rawQuery(
      "SELECT DISTINCT guest_package_id AS g FROM order_items "
      "WHERE order_id IN (SELECT id FROM orders "
      "WHERE id = ? OR samgyup_session_id = ?) "
      "AND line_kind = 'overtime' AND guest_package_id IS NOT NULL",
      [s.orderId ?? '', s.id],
    );
    return rows.map((r) => r['g'] as String).toSet();
  }

  /// Guest package ids that already have an overtime line on the order.
  Future<Set<String>> overtimeGuestPackageIds(String orderId) async {
    final d = await _local.db;
    final rows = await d.rawQuery(
      "SELECT DISTINCT guest_package_id AS g FROM order_items "
      "WHERE order_id = ? AND line_kind = 'overtime' "
      "AND guest_package_id IS NOT NULL",
      [orderId],
    );
    return rows.map((r) => r['g'] as String).toSet();
  }

  // ── Local row builders ─────────────────────────────────────────────────

  Map<String, dynamic> _sessionRow(SamgyupSession s, String now) => {
    ...toLocalRow(s.toMap()),
    'created_at': now,
    'updated_at': now,
    'version': s.version,
    'is_offline': 1,
    'synced_at': null,
  };

  Map<String, dynamic> _guestRow(GuestPackage g, String now) => {
    ...toLocalRow(g.toMap()),
    'created_at': now,
    'updated_at': now,
    'version': g.version,
    'is_offline': 1,
    'synced_at': null,
  };

  Map<String, dynamic> _clockRow(ClockEvent e, String now) => {
    ...e.toMap(),
    'recorded_at': now,
    'synced_at': null,
  };

  // ── Writes (row + queue entry, one transaction) ────────────────────────

  /// Starts a session: session + guest packages + start event, queued as ONE
  /// samgyup_start_session entry. [session.orderId] is required (the tab
  /// order must already exist, so the entry replays after insert_order).
  Future<void> startSession({
    required SamgyupSession session,
    required List<GuestPackage> guests,
    required ClockEvent startEvent,
  }) {
    if (session.orderId == null) {
      throw ArgumentError('startSession needs session.orderId');
    }
    return _local.writeGuarded((d) async {
      final now = _nowIso();
      await d.transaction((txn) async {
        await txn.insert('samgyup_sessions', _sessionRow(session, now));
        for (final g in guests) {
          await txn.insert('samgyup_guest_packages', _guestRow(g, now));
        }
        await txn.insert('samgyup_clock_events', _clockRow(startEvent, now));
        await _local.enqueueTxn(
          txn,
          operation: 'samgyup_start_session',
          tableName: 'samgyup_sessions',
          recordId: session.id,
          payload: {
            ...session.toMap(),
            'guests': [for (final g in guests) g.toMap()],
            'start_event': startEvent.toMap(),
          },
          idempotencyKey: 'samgyup_start:${session.id}',
        );
      });
    });
  }

  Future<void> addClockEvent(ClockEvent e, {required String? orderId}) =>
      _local.writeGuarded((d) async {
        final now = _nowIso();
        await d.transaction((txn) async {
          await txn.insert('samgyup_clock_events', _clockRow(e, now));
          await _local.enqueueTxn(
            txn,
            operation: 'samgyup_add_clock_event',
            tableName: 'samgyup_clock_events',
            recordId: e.id,
            payload: {...e.toMap(), if (orderId != null) 'order_id': orderId},
            idempotencyKey: 'samgyup_clock:${e.id}',
          );
        });
      });

  Future<void> addRefill(Refill r) => _local.writeGuarded((d) async {
    await d.transaction((txn) async {
      await txn.insert('samgyup_refills', {...r.toMap(), 'synced_at': null});
      await _local.enqueueTxn(
        txn,
        operation: 'samgyup_add_refill',
        tableName: 'samgyup_refills',
        recordId: r.id,
        payload: r.toMap(), // carries order_id (a real column here)
        idempotencyKey: 'samgyup_refill:${r.id}',
      );
    });
  });

  Future<void> addGuestPackage(GuestPackage g, {required String? orderId}) =>
      _local.writeGuarded((d) async {
        final now = _nowIso();
        await d.transaction((txn) async {
          await txn.insert('samgyup_guest_packages', _guestRow(g, now));
          await _local.enqueueTxn(
            txn,
            operation: 'samgyup_assign_guest_package',
            tableName: 'samgyup_guest_packages',
            recordId: g.id,
            payload: {...g.toMap(), if (orderId != null) 'order_id': orderId},
            idempotencyKey: 'samgyup_gp:${g.id}',
          );
        });
      });

  /// Soft-removes a guest package (never charges overtime once inactive).
  /// Used to undo an assignment whose bill line could not be added.
  Future<void> deactivateGuestPackage(String id, {required String? orderId}) =>
      _local.writeGuarded((d) async {
        await d.transaction((txn) async {
          final rows = await txn.query(
            'samgyup_guest_packages',
            columns: ['session_id', 'version'],
            where: 'id = ?',
            whereArgs: [id],
            limit: 1,
          );
          if (rows.isEmpty) return;
          await txn.update(
            'samgyup_guest_packages',
            {'is_active': 0, 'updated_at': _nowIso()},
            where: 'id = ?',
            whereArgs: [id],
          );
          await _local.enqueueTxn(
            txn,
            operation: 'samgyup_update_guest_package',
            tableName: 'samgyup_guest_packages',
            recordId: id,
            payload: {
              'session_id': rows.first['session_id'],
              if (orderId != null) 'order_id': orderId,
              'expected_version': (rows.first['version'] as num).toInt(),
              'changes': {'is_active': false},
            },
            idempotencyKey: 'samgyup_gp_off:$id',
          );
        });
      });

  /// Closes or cancels an OPEN session. Returns false if it was not open.
  Future<bool> closeSession({
    required String sessionId,
    required String status, // 'closed' | 'cancelled'
    required DateTime endedAt,
    required String? orderId,
    String? notes,
  }) => _local.writeGuarded((d) async {
    var done = false;
    await d.transaction((txn) async {
      final rows = await txn.query(
        'samgyup_sessions',
        columns: ['version'],
        where: "id = ? AND status = 'open'",
        whereArgs: [sessionId],
        limit: 1,
      );
      if (rows.isEmpty) return;
      final version = (rows.first['version'] as num).toInt();
      final endedIso = endedAt.toUtc().toIso8601String();
      await txn.update(
        'samgyup_sessions',
        {
          'status': status,
          'ended_at': endedIso,
          if (notes != null) 'notes': notes,
          'updated_at': _nowIso(),
        },
        where: 'id = ?',
        whereArgs: [sessionId],
      );
      await _local.enqueueTxn(
        txn,
        operation: 'samgyup_close_session',
        tableName: 'samgyup_sessions',
        recordId: sessionId,
        payload: {
          if (orderId != null) 'order_id': orderId,
          'expected_version': version,
          'status': status,
          'ended_at': endedIso,
          if (notes != null) 'notes': notes,
        },
        idempotencyKey: 'samgyup_close:$sessionId',
      );
      done = true;
    });
    return done;
  });

  // ── Pull-sync merge ────────────────────────────────────────────────────

  /// Applies server rows to SQLite. Never touches a row that still has a
  /// pending OR dead-lettered queue entry (the local copy is newer / needs a
  /// human), never deletes anything, and skips a remote session that would
  /// violate the local one-open-per-table / one-per-order indexes.
  Future<({int sessionsChanged, int rows})> mergeRemote({
    required List<Map<String, dynamic>> packages,
    required List<Map<String, dynamic>> packageItems,
    required List<Map<String, dynamic>> sessions,
    required List<Map<String, dynamic>> guestPackages,
    required List<Map<String, dynamic>> clockEvents,
    required List<Map<String, dynamic>> refills,
  }) => _local.writeGuarded((d) async {
    final protectedRows = await d.rawQuery(
      "SELECT DISTINCT record_id FROM sync_queue "
      "WHERE status IN ('pending','failed')",
    );
    final protected = protectedRows.map((r) => r['record_id'] as String).toSet();
    final now = _nowIso();
    var sessionsChanged = 0;
    var rows = 0;

    await d.transaction((txn) async {
      final colCache = <String, Set<String>>{};

      Future<Map<String, dynamic>> localRow(
        String table,
        Map<String, dynamic> remote,
      ) async {
        var cols = colCache[table];
        if (cols == null) {
          cols =
              (await txn.rawQuery('PRAGMA table_info($table)'))
                  .map((r) => r['name'] as String)
                  .toSet();
          colCache[table] = cols;
        }
        final out = <String, dynamic>{};
        for (final e in remote.entries) {
          if (!cols.contains(e.key)) continue;
          final v = e.value;
          out[e.key] = v is bool ? (v ? 1 : 0) : v;
        }
        out['synced_at'] = now;
        if (cols.contains('is_offline')) out['is_offline'] = 0;
        return out;
      }

      Future<void> put(String table, Map<String, dynamic> remote) async {
        await txn.insert(
          table,
          await localRow(table, remote),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        rows++;
      }

      for (final p in packages) {
        if (protected.contains(p['id'])) continue;
        await put('samgyup_packages', p);
      }
      for (final i in packageItems) {
        if (protected.contains(i['id']) || protected.contains(i['package_id'])) {
          continue;
        }
        await put('samgyup_package_items', i);
      }

      // Closed rows first, so a stale local open session on a table is
      // closed before a newer open session for the same table is inserted.
      final ordered = [...sessions]..sort((a, b) {
        int rank(Map<String, dynamic> m) => m['status'] == 'open' ? 1 : 0;
        return rank(a).compareTo(rank(b));
      });
      for (final s in ordered) {
        final id = s['id'] as String;
        if (protected.contains(id)) continue;
        final orderId = s['order_id'] as String?;
        final tableId = s['table_id'] as String?;

        if (orderId != null) {
          final clash = await txn.query(
            'samgyup_sessions',
            columns: ['id'],
            where: 'order_id = ? AND id != ?',
            whereArgs: [orderId, id],
            limit: 1,
          );
          if (clash.isNotEmpty) {
            debugPrint('[Samgyup] pull skipped $id: order $orderId clash');
            continue;
          }
        }
        if (s['status'] == 'open' && tableId != null) {
          final clash = await txn.query(
            'samgyup_sessions',
            columns: ['id'],
            where: "table_id = ? AND status = 'open' AND id != ?",
            whereArgs: [tableId, id],
            limit: 1,
          );
          if (clash.isNotEmpty) {
            debugPrint('[Samgyup] pull skipped $id: table $tableId clash');
            continue;
          }
        }

        final prev = await txn.query(
          'samgyup_sessions',
          columns: ['status', 'version'],
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        final changed =
            prev.isEmpty ||
            prev.first['status'] != s['status'] ||
            prev.first['version'] != s['version'];
        await put('samgyup_sessions', s);
        if (changed) sessionsChanged++;
      }

      for (final g in guestPackages) {
        if (protected.contains(g['id'])) continue;
        await put('samgyup_guest_packages', g);
      }
      for (final e in clockEvents) {
        if (protected.contains(e['id'])) continue;
        await put('samgyup_clock_events', e);
      }
      for (final r in refills) {
        if (protected.contains(r['id'])) continue;
        await put('samgyup_refills', r);
      }
    });
    return (sessionsChanged: sessionsChanged, rows: rows);
  });
}