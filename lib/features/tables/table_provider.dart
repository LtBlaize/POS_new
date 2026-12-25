import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import '../../features/auth/auth_provider.dart';
import 'package:flutter/foundation.dart';
import '../../core/models/order.dart';
import '../../core/services/local_db_service.dart';
import 'table_state.dart';

enum TableStatus { available, occupied, reserved }

class TableEntry {
  final String name;
  final String? uuid;
  final TableStatus status;
  final String? orderId;

  /// When the current visit began. Null when nobody was seated.
  final DateTime? seatedAt;

  /// Set from Bill Out or Customers Left until Table Ready.
  final DateTime? cleaningSince;

  /// An order of this visit has been paid.
  final bool paidSinceSeated;
  final double x;
  final double y;
  final double w;
  final double h;

  const TableEntry({
    required this.name,
    this.uuid,
    this.status = TableStatus.available,
    this.orderId,
    this.seatedAt,
    this.cleaningSince,
    this.paidSinceSeated = false,
    this.x = 0,
    this.y = 0,
    this.w = 80,
    this.h = 80,
  });

  /// True when the table is not free for a new party. Use this for blocking
  /// checks, so a status added later cannot silently count as free.
  bool get isBusy => visit != TableVisitState.available;

  /// What staff see. [status] only says whether there is live work.
  TableVisitState get visit => deriveTableState(
    TableFacts(
      seatedAt: seatedAt,
      cleaningSince: cleaningSince,
      hasUnbilledOpenOrder: status != TableStatus.available,
      hasPaidOrderSinceSeated: paidSinceSeated,
    ),
  );

  TableEntry copyWith({
    String? uuid,
    TableStatus? status,
    String? orderId,
    bool clearOrder = false,
    DateTime? seatedAt,
    DateTime? cleaningSince,
    bool? paidSinceSeated,
    bool clearVisit = false,
    double? x,
    double? y,
    double? w,
    double? h,
  }) {
    return TableEntry(
      name: name,
      uuid: uuid ?? this.uuid,
      status: status ?? this.status,
      orderId: clearOrder ? null : (orderId ?? this.orderId),
      seatedAt: seatedAt ?? (clearVisit ? null : this.seatedAt),
      cleaningSince:
          cleaningSince ?? (clearVisit ? null : this.cleaningSince),
      paidSinceSeated:
          paidSinceSeated ?? (!clearVisit && this.paidSinceSeated),
      x: x ?? this.x,
      y: y ?? this.y,
      w: w ?? this.w,
      h: h ?? this.h,
    );
  }
}

class TableState {
  final List<TableEntry> tables;
  final String? selectedTableName;
  final bool isLoading;

  const TableState({
    required this.tables,
    this.selectedTableName,
    this.isLoading = false,
  });

  TableState copyWith({
    List<TableEntry>? tables,
    String? selectedTableName,
    bool clearSelection = false,
    bool? isLoading,
  }) {
    return TableState(
      tables: tables ?? this.tables,
      selectedTableName:
          clearSelection ? null : selectedTableName ?? this.selectedTableName,
      isLoading: isLoading ?? this.isLoading,
    );
  }

  String? uuidForTable(String name) {
    try {
      return tables.firstWhere((t) => t.name == name).uuid;
    } catch (_) {
      return null;
    }
  }

  String? tableNameForUuid(String uuid) {
    try {
      return tables.firstWhere((t) => t.uuid == uuid).name;
    } catch (_) {
      return null;
    }
  }
}

class TableNotifier extends StateNotifier<TableState> {
  final SupabaseClient _client;
  final String? _businessId;

  RealtimeChannel? _channel;
  Timer? _reloadTimer;

  /// Only the newest load may write its result, so a slow reload cannot
  /// overwrite a newer one.
  int _loadGen = 0;

  /// Tables dragged but not yet saved; a reload must not snap them back.
  bool _layoutDirty = false;

  TableNotifier({required SupabaseClient client, required String? businessId})
    : _client = client,
      _businessId = businessId,
      super(const TableState(tables: [], isLoading: true)) {
    if (businessId != null) {
      _loadTables();
      _subscribe(businessId);
    }
  }

  /// Reload when another device changes a table or an order.
  void _subscribe(String businessId) {
    try {
      var channel = _client.channel('tables_$businessId');
      for (final table in const ['restaurant_tables', 'orders']) {
        channel = channel.onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: table,
          filter: PostgresChangeFilter(
            type: PostgresChangeFilterType.eq,
            column: 'business_id',
            value: businessId,
          ),
          callback: (_) => _scheduleReload(),
        );
      }
      // Also reload on every (re)connect: events sent while away are lost.
      _channel = channel.subscribe((status, _) {
        if (status == RealtimeSubscribeStatus.subscribed) _scheduleReload();
      });
    } catch (e) {
      debugPrint('[Tables] realtime subscribe failed: $e');
    }
  }

  /// One order change fires several events; reload once after they settle.
  void _scheduleReload() {
    if (!mounted) return;
    _reloadTimer?.cancel();
    _reloadTimer = Timer(
      const Duration(milliseconds: 500),
      () => unawaited(_loadTables(silent: true, keepOnError: true)),
    );
  }

  @override
  void dispose() {
    _reloadTimer?.cancel();
    final channel = _channel;
    if (channel != null) unawaited(_client.removeChannel(channel));
    super.dispose();
  }

  /// Soft-hides a table (is_active = false) so historical orders keep their
  /// reference. Returns null on success, or a message to show the user.
  Future<String?> deleteTable(String uuid) async {
    try {
      final rows = await _client
          .from('restaurant_tables')
          .update({'is_active': false})
          .eq('id', uuid)
          .select('id');
      if ((rows as List).isEmpty) {
        return 'Could not hide the table. It was not found or you do not have permission.';
      }
    } catch (e) {
      return 'Could not hide the table: $e';
    }
    await _loadTables();
    return null;
  }

  List<TableEntry> _parseRows(List rows) =>
      rows.map((r) {
        final row = Map<String, dynamic>.from(r as Map);
        final meta = (row['metadata'] as Map?)?.cast<String, dynamic>() ?? {};
        final openOrder =
            (row['orders'] as List?)
                ?.cast<Map<String, dynamic>>()
                .where(
                  (o) =>
                      o['paid_at'] == null &&
                      o['status'] != 'cancelled' &&
                      o['billed_out_at'] == null,
                )
                .firstOrNull;
        return TableEntry(
          name: row['table_number'].toString(),
          uuid: row['id'] as String,
          // Occupied = has a real open order. The is_occupied flag goes
          // stale whenever the fire-and-forget update fails.
          status:
              openOrder != null ? TableStatus.occupied : TableStatus.available,
          x: (meta['x'] as num?)?.toDouble() ?? 0,
          y: (meta['y'] as num?)?.toDouble() ?? 0,
          w: (meta['w'] as num?)?.toDouble() ?? 80,
          h: (meta['h'] as num?)?.toDouble() ?? 80,
          orderId: openOrder?['id'] as String?,
          seatedAt: DateTime.tryParse(row['seated_at'] as String? ?? ''),
          cleaningSince: DateTime.tryParse(
            row['cleaning_since'] as String? ?? '',
          ),
          paidSinceSeated: row['paid_since_seated'] == true,
        );
      }).toList();

  /// [silent] skips the loading spinner. [keepOnError] keeps what is on screen
  /// instead of falling back to the cache when a background reload fails.
  Future<void> _loadTables({
    bool silent = false,
    bool keepOnError = false,
  }) async {
    if (_businessId == null || !mounted) return;
    final gen = ++_loadGen;
    final local = LocalDbService();
    final key = 'tables:$_businessId';
    if (!silent) state = state.copyWith(isLoading: true);
    try {
      final tableRows = await _client
          .from('restaurant_tables')
          .select(
            'id, table_number, is_occupied, metadata, '
            'seated_at, cleaning_since',
          )
          .eq('business_id', _businessId)
          .eq('is_active', true)
          .order('table_number')
          .timeout(const Duration(seconds: 8));
      // Only open orders (uses your idx_orders_open_tickets index).
      final openRows = await _client
          .from('orders')
          .select('id, status, paid_at, billed_out_at, table_id')
          .eq('business_id', _businessId)
          .isFilter('paid_at', null)
          .neq('status', 'cancelled')
          .not('table_id', 'is', null)
          .timeout(const Duration(seconds: 8));
      final byTable = <String, List<Map<String, dynamic>>>{};
      for (final o in openRows as List) {
        final m = Map<String, dynamic>.from(o as Map);
        byTable.putIfAbsent(m['table_id'] as String, () => []).add(m);
      }
      final rows = [
        for (final t in tableRows as List)
          {
            ...Map<String, dynamic>.from(t as Map),
            'orders': byTable[(t)['id']] ?? <Map<String, dynamic>>[],
          },
      ];
      await _markPaidSinceSeated(rows);
      await local.setKv(key, rows);
      var loaded = await _overlayPendingOrders(_parseRows(rows as List), local);
      loaded = await _overlayOpenSessions(loaded, local);
      if (!mounted || gen != _loadGen) return;
      state = state.copyWith(
        tables: _keepUnsavedLayout(loaded),
        isLoading: false,
      );
    } catch (e) {
      debugPrint('[Tables] load failed: $e');
      // Nothing on screen yet: the cache is still better than a spinner.
      if (keepOnError && !state.isLoading) return;
      final cached = await local.getKv(key);
      var tables = cached is List ? _parseRows(cached) : <TableEntry>[];
      tables = await _overlayLocalOccupancy(tables, local);
      tables = await _overlayOpenSessions(tables, local);
      if (!mounted || gen != _loadGen) return;
      state = state.copyWith(
        tables: _keepUnsavedLayout(tables),
        isLoading: false,
      );
    }
  }

  /// Flags tables where an order of the current visit is already paid. Uses the
  /// order's creation time, so no device clock is compared with the server's.
  Future<void> _markPaidSinceSeated(List<Map<String, dynamic>> rows) async {
    final seated = <String, DateTime>{};
    for (final r in rows) {
      final at = DateTime.tryParse(r['seated_at'] as String? ?? '');
      if (at != null) seated[r['id'] as String] = at;
    }
    if (seated.isEmpty) return;
    final earliest = seated.values.reduce((a, b) => a.isBefore(b) ? a : b);
    final paid = await _client
        .from('orders')
        .select('table_id, created_at')
        .eq('business_id', _businessId!)
        .inFilter('table_id', seated.keys.toList())
        .not('paid_at', 'is', null)
        .neq('status', 'cancelled')
        .gte('created_at', earliest.toUtc().toIso8601String())
        .timeout(const Duration(seconds: 8));
    final ids = <String>{
      for (final o in paid as List)
        if (!DateTime.parse(
          o['created_at'] as String,
        ).isBefore(seated[o['table_id']]!))
          o['table_id'] as String,
    };
    for (final r in rows) {
      r['paid_since_seated'] = ids.contains(r['id']);
    }
  }

  List<TableEntry> _keepUnsavedLayout(List<TableEntry> loaded) {
    if (!_layoutDirty) return loaded;
    final current = {for (final t in state.tables) t.name: t};
    return [
      for (final t in loaded)
        t.copyWith(x: current[t.name]?.x, y: current[t.name]?.y),
    ];
  }

  /// Orders taken on this device that the server has not received yet still
  /// hold their table.
  Future<List<TableEntry>> _overlayPendingOrders(
    List<TableEntry> tables,
    LocalDbService local,
  ) async {
    try {
      final d = await local.db;
      final rows = await d.rawQuery(
        'SELECT id, table_id FROM orders '
        'WHERE table_id IS NOT NULL AND paid_at IS NULL '
        "AND status != 'cancelled' AND billed_out_at IS NULL "
        'AND id IN (SELECT record_id FROM sync_queue '
        "WHERE status = 'pending')",
      );
      if (rows.isEmpty) return tables;
      final byTable = <String, String>{
        for (final r in rows) r['table_id'] as String: r['id'] as String,
      };
      return [
        for (final t in tables)
          if (!t.isBusy && byTable.containsKey(t.uuid))
            t.copyWith(status: TableStatus.occupied, orderId: byTable[t.uuid])
          else
            t,
      ];
    } catch (_) {
      return tables;
    }
  }

  /// Samgyup prepaid dining: a table with a running session stays occupied
  /// even while every bill on it is paid. No-op when there are no sessions.
  Future<List<TableEntry>> _overlayOpenSessions(
    List<TableEntry> tables,
    LocalDbService local,
  ) async {
    try {
      final d = await local.db;
      final rows = await d.rawQuery(
        "SELECT table_id, order_id FROM samgyup_sessions "
        "WHERE status = 'open' AND table_id IS NOT NULL",
      );
      if (rows.isEmpty) return tables;
      final byTable = <String, String?>{
        for (final r in rows) r['table_id'] as String: r['order_id'] as String?,
      };
      return [
        for (final t in tables)
          if (t.uuid != null &&
              t.status != TableStatus.occupied &&
              byTable.containsKey(t.uuid))
            t.copyWith(status: TableStatus.occupied, orderId: byTable[t.uuid])
          else
            t,
      ];
    } catch (_) {
      return tables;
    }
  }

  /// Offline: work out which tables are occupied from local unpaid orders.
  Future<List<TableEntry>> _overlayLocalOccupancy(
    List<TableEntry> tables,
    LocalDbService local,
  ) async {
    try {
      final orders = await local.getOrders(_businessId!);
      final byId = {for (final o in orders) o.id: o};
      final open = <String, Order>{};
      for (final o in orders) {
        if (o.tableId == null || !o.holdsTable) continue;
        open.putIfAbsent(o.tableId!, () => o); // newest first
      }
      // Payments taken offline also count towards the current visit.
      tables = [
        for (final t in tables)
          if (t.seatedAt != null &&
              orders.any(
                (o) =>
                    o.tableId == t.uuid &&
                    o.paidAt != null &&
                    o.status != OrderStatus.cancelled &&
                    !o.createdAt.isBefore(t.seatedAt!),
              ))
            t.copyWith(paidSinceSeated: true)
          else
            t,
      ];
      return [
        for (final t in tables)
          if (t.uuid != null && open.containsKey(t.uuid))
            t.copyWith(status: TableStatus.occupied, orderId: open[t.uuid]!.id)
          else if (t.orderId != null && byId[t.orderId] != null)
            t.copyWith(status: TableStatus.available, clearOrder: true)
          else
            t,
      ];
    } catch (_) {
      return tables;
    }
  }

  Future<void> refresh() => _loadTables(silent: true);

  void selectTable(String name) {
    if (state.selectedTableName == name) {
      state = state.copyWith(clearSelection: true);
    } else {
      state = state.copyWith(selectedTableName: name);
    }
  }

  void clearSelection() => state = state.copyWith(clearSelection: true);

  /// [seatAt] starts a visit for this order (not used in Samgyup mode, which
  /// keeps its own sessions).
  void occupyTable(String name, String orderId, {DateTime? seatAt}) {
    state = state.copyWith(
      tables: [
        for (final t in state.tables)
          if (t.name != name)
            t
          else if (seatAt == null)
            t.copyWith(status: TableStatus.occupied, orderId: orderId)
          else
            t.copyWith(
              status: TableStatus.occupied,
              orderId: orderId,
              // A table still marked Cleaning starts a new visit.
              clearVisit: t.cleaningSince != null,
              seatedAt:
                  t.cleaningSince != null ? seatAt : (t.seatedAt ?? seatAt),
            ),
      ],
    );
    _updateOccupied(name, occupied: true);
    final uuid = state.uuidForTable(name);
    if (seatAt != null && uuid != null) {
      unawaited(
        _call('table_seat', {'p_table_id': uuid, 'p_order_id': orderId}),
      );
    }
  }

  /// Manager reset: clears the table and any visit on it.
  void freeTable(String name) {
    final uuid = state.uuidForTable(name);
    state = state.copyWith(
      tables: [
        for (final t in state.tables)
          if (t.name == name)
            t.copyWith(
              status: TableStatus.available,
              clearOrder: true,
              clearVisit: true,
            )
          else
            t,
      ],
      clearSelection: state.selectedTableName == name,
    );
    _updateOccupied(name, occupied: false);
    if (uuid != null) {
      unawaited(_call('table_ready', {'p_table_id': uuid, 'p_force': true}));
    }
  }

  TableEntry? _entry(String name) =>
      state.tables.where((t) => t.name == name).firstOrNull;

  /// Payment confirmed and nothing else open. A table with a visit stays Paid
  /// until Customers Left; one without behaves as before and is freed.
  void releaseAfterPayment(String name) {
    final t = _entry(name);
    if (t == null || (t.seatedAt == null && t.cleaningSince == null)) {
      freeTable(name);
      return;
    }
    state = state.copyWith(
      tables: [
        for (final e in state.tables)
          if (e.name == name)
            e.copyWith(
              status: TableStatus.available,
              clearOrder: true,
              paidSinceSeated: true,
            )
          else
            e,
      ],
      clearSelection: state.selectedTableName == name,
    );
    _scheduleReload();
  }

  /// A void left nothing open. Reset a visit that never paid anything (for
  /// example the wrong table was picked); otherwise leave the table as it is.
  void releaseAfterVoid(String name) {
    final t = _entry(name);
    if (t == null || (t.cleaningSince == null && !t.paidSinceSeated)) {
      freeTable(name);
    } else {
      _scheduleReload();
    }
  }

  // ── Table actions ──────────────────────────────────────────────────────────
  // Each returns null on success, or a message to show. They need a connection.

  Future<String?> seat(String uuid) => _action(
    'table_seat',
    uuid,
    'This table can no longer be seated.',
  );

  Future<String?> billOut(String uuid) =>
      _action('table_bill_out', uuid, 'There is no open bill to send.');

  Future<String?> undoBillOut(String uuid) => _action(
    'table_undo_bill_out',
    uuid,
    'Nothing to undo. The bill may already be paid.',
  );

  Future<String?> customersLeft(String uuid) => _action(
    'table_customers_left',
    uuid,
    'The table has an open bill or was already cleared.',
  );

  Future<String?> tableReady(String uuid) =>
      _action('table_ready', uuid, 'This table is already ready.');

  Future<bool> _rpc(String fn, Map<String, dynamic> params) async =>
      await _client
          .rpc(fn, params: params)
          .timeout(const Duration(seconds: 8)) ==
      true;

  Future<String?> _action(String fn, String uuid, String noChange) async {
    try {
      final changed = await _rpc(fn, {'p_table_id': uuid});
      await _loadTables(silent: true, keepOnError: true);
      return changed ? null : noChange;
    } catch (e) {
      debugPrint('[Tables] $fn failed: $e');
      return 'Could not update the table. Check the internet connection.';
    }
  }

  /// Best effort, for writes that follow a sale which already succeeded.
  Future<void> _call(String fn, Map<String, dynamic> params) async {
    try {
      await _rpc(fn, params);
    } catch (e) {
      debugPrint('[Tables] $fn failed: $e');
    }
  }

  void moveTable(String name, double x, double y) {
    _layoutDirty = true;
    state = state.copyWith(
      tables: [
        for (final t in state.tables)
          if (t.name == name) t.copyWith(x: x, y: y) else t,
      ],
    );
  }

  Future<void> saveLayout() async {
    if (_businessId == null) return;
    for (final t in state.tables) {
      if (t.uuid == null) continue;
      try {
        await _client
            .from('restaurant_tables')
            .update({
              'metadata': {'x': t.x, 'y': t.y, 'w': t.w, 'h': t.h},
            })
            .eq('id', t.uuid!);
      } catch (_) {}
    }
    _layoutDirty = false;
  }

  Future<void> _updateOccupied(String name, {required bool occupied}) async {
    if (_businessId == null) return;
    try {
      await _client
          .from('restaurant_tables')
          .update({'is_occupied': occupied})
          .eq('business_id', _businessId)
          .eq('table_number', name);
    } catch (_) {}
  }
}

final tableProvider = StateNotifierProvider<TableNotifier, TableState>((ref) {
  final client = ref.watch(supabaseClientProvider);
  final businessId = ref.watch(
    profileProvider.select((p) => p.value?.businessId),
  );
  return TableNotifier(client: client, businessId: businessId);
});

final selectedTableProvider = Provider<String?>((ref) {
  return ref.watch(tableProvider).selectedTableName;
});
