// lib/core/services/samgyup_sync_ops.dart
//
// Sync-queue operations for Samgyup mode (Supabase schema v2).
// SyncQueueService delegates here:
//   _conflictKey  -> isSamgyupOp(op) ? samgyupConflictKey(entry)
//   _replay       -> isSamgyupOp(op) ? replaySamgyupOp(...)
//
// Rules every op follows
//   * INSERTS are idempotent: client-generated ids + upsert(ignoreDuplicates).
//     A replay never overwrites a row that already exists on the server.
//   * UPDATES of mutable rows are version-checked: payload carries
//     'expected_version' (the row's version when the edit was made). Zero rows
//     matched + the row not already in the desired state => SyncConflictException
//     (dead-lettered, shown in Settings, never overwrites newer server data).
//     Zero rows matched + row already in the desired state => the previous
//     attempt landed before the response was lost; treated as success.
//   * NO DELETES anywhere (there is no DELETE policy). Removal = is_active:false.
//
// Operations (record_id in parentheses)
//   samgyup_start_session         (session id)  session row + 'guests' list
//                                               + optional 'start_event' row
//   samgyup_assign_guest_package  (guest pkg id) insert; needs 'session_id'
//   samgyup_update_guest_package  (guest pkg id) 'expected_version' + 'changes'
//                                               {guest_type, head_count, is_active}
//   samgyup_add_clock_event       (event id)    insert; needs 'session_id'
//   samgyup_add_refill            (refill id)   insert; needs 'session_id'
//   samgyup_close_session         (session id)  'expected_version', 'status'
//                                               (closed|cancelled), 'ended_at', 'notes'
//   samgyup_upsert_package        (package id)  package row (+ 'items' if the item
//                                               set changed). 'expected_version'
//                                               null/absent = create.
//
// CONFLICT KEYS: every op of a session whose tab order exists MUST carry
// 'order_id' in its payload. That puts all of them on key order:<id>, so they
// replay in queue order AFTER insert_order (FK safe) and after start_session.
// An op that omits order_id lands on samgyup_session:<id> and may run in
// parallel with the order's own entries.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'sync_conflict_exception.dart';

const Set<String> kSamgyupOps = {
  'samgyup_start_session',
  'samgyup_assign_guest_package',
  'samgyup_update_guest_package',
  'samgyup_add_clock_event',
  'samgyup_add_refill',
  'samgyup_close_session',
  'samgyup_upsert_package',
};

bool isSamgyupOp(String op) => kSamgyupOps.contains(op);

/// Ops whose record_id is a child row id, so the session must come from the payload.
const Set<String> _kNeedsSessionId = {
  'samgyup_assign_guest_package',
  'samgyup_update_guest_package',
  'samgyup_add_clock_event',
  'samgyup_add_refill',
};

const Set<String> _kPackageEditable = {
  'name', 'description', 'price_adult_cents', 'price_child_cents',
  'price_senior_cents', 'time_limit_minutes', 'grace_minutes',
  'overtime_fee_cents', 'overtime_block_minutes', 'sort_order', 'is_active',
};
const Set<String> _kItemEditable = {'product_name', 'max_per_head', 'is_active'};
const Set<String> _kGuestPackageEditable = {
  'guest_type', 'head_count', 'is_active',
};

/// Entries sharing a key replay sequentially in queue order.
String samgyupConflictKey(Map<String, dynamic> entry) {
  final op = entry['operation'] as String;
  final recordId = entry['record_id'] as String;

  if (op == 'samgyup_upsert_package') return 'samgyup_pkg:$recordId';

  final payload =
      jsonDecode(entry['payload'] as String) as Map<String, dynamic>;
  final orderId = payload['order_id'] as String?;
  if (orderId != null) return 'order:$orderId';

  // No order: serialise per session. start/close use the session id as
  // record_id; every other op carries session_id.
  final sessionId = (payload['session_id'] as String?) ?? recordId;
  return 'samgyup_session:$sessionId';
}

Future<void> replaySamgyupOp(
  SupabaseClient client,
  String op,
  String recordId,
  Map<String, dynamic> payload,
  String? idemKey, // accepted for dispatcher symmetry; row ids are the idempotency
) async {
  if (_kNeedsSessionId.contains(op) && payload['session_id'] is! String) {
    throw StateError('samgyup_payload_invalid:$op:session_id');
  }

  switch (op) {
    case 'samgyup_start_session':
      final guests = _list(payload.remove('guests'));
      final startEvent = payload.remove('start_event') as Map<String, dynamic>?;
      try {
        await _insertOnce(client, 'samgyup_sessions', {
          ..._forInsert(payload),
          'id': recordId,
        });
      } on PostgrestException catch (e) {
        // ON CONFLICT (id) only absorbs a duplicate id. A 23505 here is the
        // one-open-session-per-table or one-session-per-order index: another
        // device got there first.
        if (e.code == '23505') {
          throw SyncConflictException(
            'This table already has an open session on the server '
            '(started on another device). Review it in Settings > Sync issues. '
            '[${e.message}]',
          );
        }
        rethrow;
      }
      if (guests.isNotEmpty) {
        await client
            .from('samgyup_guest_packages')
            .upsert(
              [
                for (final g in guests)
                  {...(_forInsert(g)..remove('order_id')), 'session_id': recordId},
              ],
              onConflict: 'id',
              ignoreDuplicates: true,
            );
      }
      if (startEvent != null) {
        await _insertOnce(client, 'samgyup_clock_events', {
          ...(_forInsert(startEvent)..remove('order_id')),
          'session_id': recordId,
        });
      }

    case 'samgyup_assign_guest_package':
      await _insertOnce(client, 'samgyup_guest_packages', {
        ...(_forInsert(payload)..remove('order_id')),
        'id': recordId,
      });

    case 'samgyup_update_guest_package':
      await _versionedUpdate(
        client,
        'samgyup_guest_packages',
        recordId,
        payload['expected_version'],
        _pick(_map(payload['changes']), _kGuestPackageEditable),
      );

    case 'samgyup_add_clock_event':
      await _insertOnce(client, 'samgyup_clock_events', {
        ...(_forInsert(payload)..remove('order_id')),
        'id': recordId,
      });

    case 'samgyup_add_refill':
      await _insertOnce(client, 'samgyup_refills', {
        ..._forInsert(payload),
        'id': recordId,
      });

    case 'samgyup_close_session':
      final status = payload['status'] as String?;
      if (status != 'closed' && status != 'cancelled') {
        throw StateError('samgyup_payload_invalid:close_session:status=$status');
      }
      final endedAt = payload['ended_at'] as String?;
      if (endedAt == null) {
        throw StateError('samgyup_payload_invalid:close_session:ended_at');
      }
      await _versionedUpdate(
        client,
        'samgyup_sessions',
        recordId,
        payload['expected_version'],
        {
          'status': status,
          'ended_at': endedAt,
          if (payload.containsKey('notes')) 'notes': payload['notes'],
        },
      );

    case 'samgyup_upsert_package':
      final hasItems = payload.containsKey('items');
      final items = _list(payload.remove('items'));
      final expected = payload.remove('expected_version');
      final row = _forInsert(payload);
      if (expected == null) {
        await _insertOnce(client, 'samgyup_packages', {...row, 'id': recordId});
      } else {
        await _versionedUpdate(
          client,
          'samgyup_packages',
          recordId,
          expected,
          _pick(row, _kPackageEditable),
        );
      }
      if (hasItems) await _syncPackageItems(client, recordId, items);

    default:
      throw UnsupportedError('Unknown samgyup sync operation: $op');
  }
}

// ── Helpers ─────────────────────────────────────────────────────────────────

List<Map<String, dynamic>> _list(Object? v) =>
    (v as List?)?.cast<Map<String, dynamic>>() ?? const [];

Map<String, dynamic> _map(Object? v) {
  if (v is Map<String, dynamic>) return v;
  throw StateError('samgyup_payload_invalid:changes');
}

/// Drops local-only columns and anything the server must set itself
/// (version starts at 1, recorded_at defaults to now()).
Map<String, dynamic> _forInsert(Map<String, dynamic> m) =>
    Map<String, dynamic>.from(m)
      ..remove('is_offline')
      ..remove('synced_at')
      ..remove('synced')
      ..remove('version')
      ..remove('recorded_at')
      ..remove('expected_version')
      ..remove('_idempotency_key');

/// Whitelist: only editable columns reach an UPDATE (never business_id,
/// session_id, prices snapshotted on a guest package, etc.).
Map<String, dynamic> _pick(Map<String, dynamic> m, Set<String> allowed) {
  final out = {
    for (final e in m.entries)
      if (allowed.contains(e.key)) e.key: e.value,
  };
  if (out.isEmpty) throw StateError('samgyup_payload_invalid:no_editable_fields');
  return out;
}

Future<void> _insertOnce(
  SupabaseClient client,
  String table,
  Map<String, dynamic> row,
) => client.from(table).upsert(row, onConflict: 'id', ignoreDuplicates: true);

/// UPDATE ... WHERE id = ? AND version = ?. See file header for semantics.
Future<void> _versionedUpdate(
  SupabaseClient client,
  String table,
  String id,
  Object? expectedVersion,
  Map<String, dynamic> changes,
) async {
  if (expectedVersion is! int) {
    throw StateError('samgyup_payload_invalid:expected_version');
  }
  final rows = await client
      .from(table)
      .update(changes)
      .eq('id', id)
      .eq('version', expectedVersion)
      .select('id');
  if ((rows as List).isNotEmpty) return;

  final current =
      await client.from(table).select().eq('id', id).maybeSingle();
  if (current == null) {
    throw StateError('samgyup_row_missing_on_server:$table:$id');
  }
  if (samgyupAlreadyApplied(current, changes)) {
    debugPrint('[SyncQueue] $table/$id already in desired state, skipping');
    return;
  }
  throw SyncConflictException(
    '$table row changed on the server (now version ${current['version']}, '
    'this edit was made on version $expectedVersion). Review it in '
    'Settings > Sync issues.',
  );
}

/// True when every changed column already holds the desired value, i.e. a
/// previous attempt of the same edit landed. Timestamps compare by instant,
/// numbers by value.
@visibleForTesting
bool samgyupAlreadyApplied(
  Map<String, dynamic> current,
  Map<String, dynamic> changes,
) => changes.entries.every((e) => _sameValue(current[e.key], e.value));

bool _sameValue(Object? a, Object? b) {
  if (a == null || b == null) return a == b;
  if (a is num && b is num) return a == b;
  if (a is String && b is String && a.contains('T') && b.contains('T')) {
    final da = DateTime.tryParse(a);
    final db = DateTime.tryParse(b);
    if (da != null && db != null) return da.isAtSameMomentAs(db);
  }
  return a == b;
}

/// Makes the package's item set match [items]: existing product -> update in
/// place, new product -> insert, product no longer listed -> is_active:false.
/// Keyed by product_id (unique per package), never deletes, idempotent.
Future<void> _syncPackageItems(
  SupabaseClient client,
  String packageId,
  List<Map<String, dynamic>> items,
) async {
  final existing = await client
      .from('samgyup_package_items')
      .select('id, product_id')
      .eq('package_id', packageId);
  final idByProduct = {
    for (final r in existing as List)
      r['product_id'] as String: r['id'] as String,
  };

  final keep = <String>{};
  for (final item in items) {
    final productId = item['product_id'] as String;
    keep.add(productId);
    final row = {..._forInsert(item), 'package_id': packageId};
    final existingId = idByProduct[productId];
    if (existingId == null) {
      await _insertOnce(client, 'samgyup_package_items', row);
    } else {
      await client
          .from('samgyup_package_items')
          .update(_pick(row, _kItemEditable))
          .eq('id', existingId);
    }
  }

  final stale = [
    for (final e in idByProduct.entries)
      if (!keep.contains(e.key)) e.value,
  ];
  if (stale.isNotEmpty) {
    await client
        .from('samgyup_package_items')
        .update({'is_active': false})
        .inFilter('id', stale);
  }
}