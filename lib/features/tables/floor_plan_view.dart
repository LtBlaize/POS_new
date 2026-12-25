// lib/features/tables/floor_plan_view.dart
import 'dart:async';

import 'package:fluxpoint/shared/table_label.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'table_provider.dart';
import 'table_state.dart';
import '../../shared/widgets/app_colors.dart';
import '../../core/models/cart_item.dart';
import '../../core/models/order.dart';
import '../../core/providers/cart_provider.dart';
import '../../core/providers/order_provider.dart';
import '../auth/auth_provider.dart';
import '../pos/dialogs/checkout_dialog.dart';
import 'open_tab_provider.dart';
import '../../core/providers/app_context_provider.dart';
import '../../core/services/connectivity_service.dart';
import '../../core/services/local_db_service.dart';
import '../../core/services/samgyup_service.dart';
import '../../core/utils/for_payment.dart';

class FloorPlanView extends ConsumerStatefulWidget {
  /// Called when user taps a free table to select it
  final ValueChanged<String>? onSelectTable;

  /// If true, tables are draggable (settings/edit mode)
  final bool editMode;

  /// Samgyup mode: lets the host screen handle taps. Return 'pay' or 'add' to
  /// run those flows, 'default' for the standard behaviour, or null to do nothing.
  final Future<String?> Function(TableEntry table)? onTableTap;

  /// Optional replacement for the tile's status label. Return null to keep
  /// the default ("Busy" / "Free" / "Selected").
  final Widget? Function(TableEntry table)? statusBuilder;

  const FloorPlanView({
    super.key,
    this.onSelectTable,
    this.editMode = false,
    this.onTableTap,
    this.statusBuilder,
  });

  @override
  ConsumerState<FloorPlanView> createState() => _FloorPlanViewState();
}

class _FloorPlanViewState extends ConsumerState<FloorPlanView> {
  bool _dirty = false;
  final _zoom = TransformationController();
  Size _viewport = Size.zero;

  double get _minZoom => widget.editMode ? 0.3 : 1;
  static const _maxZoom = 4.0;

  @override
  void dispose() {
    _zoom.dispose();
    super.dispose();
  }

  void _setZoom(double scale, Offset translation) {
    _zoom.value = Matrix4(
      scale, 0, 0, 0, //
      0, scale, 0, 0,
      0, 0, 1, 0,
      translation.dx, translation.dy, 0, 1,
    );
  }

  /// Zooms around the middle of the plan.
  void _zoomBy(double factor) {
    final old = _zoom.value.getMaxScaleOnAxis();
    final scale = (old * factor).clamp(_minZoom, _maxZoom);
    final t = _zoom.value.getTranslation();
    final center = _viewport.center(Offset.zero);
    var next = center - (center - Offset(t.x, t.y)) * (scale / old);
    if (!widget.editMode) {
      next = Offset(
        next.dx.clamp(_viewport.width * (1 - scale), 0),
        next.dy.clamp(_viewport.height * (1 - scale), 0),
      );
    }
    _setZoom(scale, next);
  }

  /// Shows every table again.
  void _fit() {
    if (!widget.editMode) return _setZoom(1, Offset.zero);
    final w = _viewport.width / 1000;
    final h = _viewport.height / 800;
    _setZoom((w < h ? w : h).clamp(_minZoom, 1), Offset.zero);
  }

  void _arrange() {
    showDialog<void>(
      context: context,
      builder:
          (_) => Dialog.fullscreen(
            child: Scaffold(
              appBar: AppBar(title: const Text('Arrange tables')),
              body: const FloorPlanView(editMode: true),
            ),
          ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tableState = ref.watch(tableProvider);
    final tables = tableState.tables;
    final selected = tableState.selectedTableName;
    final bills =
        widget.editMode || ref.watch(featureManagerProvider).isSamgyupMode
            ? const <Order>[]
            : forPaymentBills(
              ref.watch(ordersStreamProvider).asData?.value ?? const <Order>[],
            );

    return Column(
      children: [
        if (bills.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () => _showForPayment(bills),
                icon: const Icon(Icons.receipt_long_outlined, size: 16),
                label: Text('For payment (${bills.length})'),
              ),
            ),
          ),
        if (widget.editMode && _dirty)
          Container(
            color: AppColors.warning.withValues(alpha: 0.1),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                const Icon(
                  Icons.edit_location_outlined,
                  size: 14,
                  color: AppColors.warning,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Layout changed — save to persist',
                    style: TextStyle(fontSize: 12, color: AppColors.warning),
                  ),
                ),
                TextButton(
                  onPressed: () async {
                    await ref.read(tableProvider.notifier).saveLayout();
                    if (mounted) setState(() => _dirty = false);
                  },
                  child: const Text('Save Layout'),
                ),
              ],
            ),
          ),
        if (tables.isNotEmpty)
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              if (!widget.editMode)
                TextButton.icon(
                  onPressed: _arrange,
                  icon: const Icon(Icons.open_with, size: 16),
                  label: const Text('Arrange'),
                ),
              IconButton(
                tooltip: 'Zoom out',
                icon: const Icon(Icons.zoom_out, size: 20),
                onPressed: () => _zoomBy(0.8),
              ),
              IconButton(
                tooltip: 'Zoom in',
                icon: const Icon(Icons.zoom_in, size: 20),
                onPressed: () => _zoomBy(1.25),
              ),
              IconButton(
                tooltip: 'Fit all tables',
                icon: const Icon(Icons.fit_screen, size: 20),
                onPressed: _fit,
              ),
            ],
          ),
        Expanded(
          child:
              tables.isEmpty
                  ? const Center(
                    child: Text(
                      'No tables set up yet',
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 13,
                      ),
                    ),
                  )
                  : LayoutBuilder(
                    builder: (_, box) {
                      _viewport = box.biggest;
                      return InteractiveViewer(
                        transformationController: _zoom,
                        constrained: !widget.editMode,
                        boundaryMargin: EdgeInsets.all(
                          widget.editMode ? 200 : 0,
                        ),
                        minScale: _minZoom,
                        maxScale: _maxZoom,
                        child:
                            !widget.editMode
                                ? _buildFitted(tables, selected)
                                : SizedBox(
                      width: 1000,
                      height: 800,
                      child: Stack(
                        children: [
                          // Grid background
                          Positioned.fill(
                            child: CustomPaint(painter: _GridPainter()),
                          ),
                          // Tables
                          ...tables.map((table) {
                            return _TableWidget(
                              key: ValueKey(table.uuid ?? table.name),
                              table: table,
                              isSelected: selected == table.name,
                              editMode: widget.editMode,
                              onTap: () {
                                if (widget.editMode) return;
                                _openTable(table);
                              },
                              onDragEnd: (x, y) {
                                ref
                                    .read(tableProvider.notifier)
                                    .moveTable(table.name, x, y);
                                setState(() => _dirty = true);
                              },
                            );
                          }),
                        ],
                      ),
                    ),
                      );
                    },
                  ),
        ),
      ],
    );
  }

  Future<void> _handleTap(TableEntry table) async {
    if (widget.editMode) return;
    final custom = widget.onTableTap;
    if (custom != null) {
      final action = await custom(table);
      if (!mounted) return;
      if (action == 'pay') return _startPay(table);
      if (action == 'add') return _startAddToTab(table);
      if (action != 'default') return;
    }
    await _openTable(table);
  }

  void _takeOrder(TableEntry table) {
    if (ref.read(tableProvider).selectedTableName != table.name) {
      ref.read(tableProvider.notifier).selectTable(table.name);
    }
    widget.onSelectTable?.call(table.name);
  }

  /// What a tap offers, depending on what the table is doing.
  Future<void> _openTable(TableEntry table) async {
    // Samgyup keeps its own sessions and has no seat or cleaning steps.
    if (ref.read(featureManagerProvider).isSamgyupMode) {
      if (table.isBusy) {
        await _showOccupiedSheet(table);
      } else {
        ref.read(tableProvider.notifier).selectTable(table.name);
        widget.onSelectTable?.call(table.name);
      }
      return;
    }

    const take = ('take', Icons.add_shopping_cart, 'Take order');
    const left = ('left', Icons.directions_walk, 'Customers left');
    final actions = switch (table.visit) {
      TableVisitState.available => [
        ('seat', Icons.event_seat_outlined, 'Seat customers'),
        take,
      ],
      TableVisitState.seatedNoOrder => [take, left],
      TableVisitState.occupied => [
        ('add', Icons.add_shopping_cart, 'Add items to tab'),
        ('pay', Icons.payments_outlined, 'Pay'),
        ('billout', Icons.receipt_long_outlined, 'Bill out'),
      ],
      TableVisitState.paidSeated => [take, left],
      TableVisitState.cleaning => [
        ('ready', Icons.check_circle_outline, 'Table ready'),
        ('undo', Icons.undo, 'Undo bill out'),
      ],
    };

    final action = await showModalBottomSheet<String>(
      context: context,
      builder:
          (ctx) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.all(14),
                  child: Text(
                    tableLabel(table.name),
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                for (final (value, icon, label) in actions)
                  ListTile(
                    leading: Icon(icon),
                    title: Text(label),
                    onTap: () => Navigator.pop(ctx, value),
                  ),
              ],
            ),
          ),
    );
    if (!mounted || action == null) return;

    switch (action) {
      case 'take':
        _takeOrder(table);
        return;
      case 'add':
        await _startAddToTab(table);
        return;
      case 'pay':
        await _startPay(table);
        return;
    }

    final uuid = table.uuid;
    if (uuid == null) return;
    final notifier = ref.read(tableProvider.notifier);
    final error = await switch (action) {
      'seat' => notifier.seat(uuid),
      'billout' => notifier.billOut(uuid),
      'undo' => notifier.undoBillOut(uuid),
      'left' => notifier.customersLeft(uuid),
      _ => notifier.tableReady(uuid),
    };
    if (error != null) {
      _toast(error);
      return;
    }
    // The party is leaving, so the next order must not land on this table.
    if ((action == 'billout' || action == 'left') &&
        mounted &&
        ref.read(tableProvider).selectedTableName == table.name) {
      ref.read(tableProvider.notifier).clearSelection();
    }
  }

  /// View mode: crop to the tables' bounding box and scale down to fit.
  Widget _buildFitted(List<TableEntry> tables, String? selected) {
    const pad = 8.0;
    var minX = double.infinity, minY = double.infinity;
    var maxX = -double.infinity, maxY = -double.infinity;
    for (final t in tables) {
      if (t.x < minX) minX = t.x;
      if (t.y < minY) minY = t.y;
      if (t.x + t.w > maxX) maxX = t.x + t.w;
      if (t.y + t.h > maxY) maxY = t.y + t.h;
    }
    final width = maxX - minX + pad * 2;
    final height = maxY - minY + pad * 2;

    return Center(
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: SizedBox(
          width: width,
          height: height,
          child: Stack(
            children: [
              for (final table in tables)
                _TableWidget(
                  key: ValueKey(table.uuid ?? table.name),
                  table: table.copyWith(
                    x: table.x - minX + pad,
                    y: table.y - minY + pad,
                  ),
                  isSelected: selected == table.name,
                  editMode: false,
                  onTap: () => _handleTap(table),
                  onDragEnd: (_, _) {},
                  statusBuilder: widget.statusBuilder,
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showOccupiedSheet(TableEntry table) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder:
          (ctx) => SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.all(14),
                  child: Text(
                    tableLabel(table.name),
                    style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.add_shopping_cart),
                  title: const Text('Add items to tab'),
                  onTap: () => Navigator.pop(ctx, 'add'),
                ),
                ListTile(
                  leading: const Icon(Icons.payments_outlined),
                  title: const Text('Pay'),
                  onTap: () => Navigator.pop(ctx, 'pay'),
                ),
                ListTile(
                  leading: const Icon(Icons.event_available_outlined),
                  title: const Text('Free table'),
                  onTap: () => Navigator.pop(ctx, 'free'),
                ),
              ],
            ),
          ),
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'add':
        await _startAddToTab(table);
      case 'pay':
        await _startPay(table);
      case 'free':
        _confirmFree(context, table.name);
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  /// Latest unpaid, non-cancelled order for this table (online lookup).
  /// Latest unpaid, non-cancelled order for this table. Online lookup first,
  /// local cache when offline or on a network failure.
  Future<Map<String, dynamic>?> _findOpenOrder(TableEntry table) async {
    final uuid = table.uuid;
    if (uuid == null) return null;
    if (ref.read(isOnlineProvider)) {
      try {
        return await ref
            .read(supabaseClientProvider)
            .from('orders')
            .select('id, order_number, total_amount')
            .eq('table_id', uuid)
            .isFilter('paid_at', null)
            .isFilter('billed_out_at', null)
            .neq('status', 'cancelled')
            .order('created_at', ascending: false)
            .limit(1)
            .maybeSingle();
      } catch (_) {
        /* fall through to local */
      }
    }
    final businessId = ref.read(activeBusinessIdProvider);
    if (businessId == null) return null;
    final local = await ref.read(localDbServiceProvider).getOrders(businessId);
    final open =
        local
            .where(
              (o) =>
                  o.tableId == uuid && o.holdsTable,
            )
            .toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    if (open.isEmpty) return null;
    final o = open.first;
    return {
      'id': o.id,
      'order_number': o.orderNumber,
      'total_amount': o.totalAmount,
    };
  }

  Future<void> _startAddToTab(TableEntry table) async {
    if (ref.read(cartProvider).isNotEmpty) {
      _toast('Send or hold the current cart first.');
      return;
    }
    var row = await _findOpenOrder(table);
    if (row == null && table.uuid != null) {
      // Prepaid Samgyup table: every bill so far is paid. Adding items makes
      // a new bill on the same session (checkout_service.addToTab).
      final t = await ref
          .read(samgyupServiceProvider)
          .addItemsTarget(table.uuid!);
      if (t != null) {
        row = {'id': t.orderId, 'order_number': t.orderNumber, 'total_amount': 0};
      }
    }
    if (!mounted) return;
    if (row == null) {
      _toast(
        'No open order found for ${tableLabel(table.name)} (needs a connection).',
      );
      return;
    }
    ref.read(openTabProvider.notifier).state = OpenTab(
      orderId: row['id'] as String,
      orderNumber: row['order_number'] as int,
      tableName: table.name,
      existingTotal: (row['total_amount'] as num).toDouble(),
    );
    if (ref.read(tableProvider).selectedTableName != table.name) {
      ref.read(tableProvider.notifier).selectTable(table.name);
    }
    widget.onSelectTable?.call(table.name); // closes sheet / collapses panel
  }

  Future<void> _startPay(TableEntry table) async {
    if (ref.read(cartProvider).isNotEmpty) {
      _toast('Send or hold the current cart first.');
      return;
    }
    final row = await _findOpenOrder(table);
    if (!mounted) return;
    if (row == null) {
      _toast(
        'No open order found for ${tableLabel(table.name)} (needs a connection).',
      );
      return;
    }
    await _openPayment(row['id'] as String, table: table);
  }

  String _billTable(Order bill) {
    final id = bill.tableId;
    final name =
        id == null ? null : ref.read(tableProvider).tableNameForUuid(id);
    return name == null ? 'No table' : tableLabel(name);
  }

  Future<void> _showForPayment(List<Order> bills) async {
    final orderId = await showModalBottomSheet<String>(
      context: context,
      builder:
          (ctx) => SafeArea(
            child: ListView(
              shrinkWrap: true,
              children: [
                const Padding(
                  padding: EdgeInsets.all(14),
                  child: Text(
                    'For payment',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
                  ),
                ),
                for (final bill in bills)
                  ListTile(
                    leading: const Icon(Icons.receipt_long_outlined),
                    title: Text(
                      '${_billTable(bill)} · #${bill.displayNumber}',
                    ),
                    trailing: Text(
                      '₱${bill.totalAmount.toStringAsFixed(2)}',
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    onTap: () => Navigator.pop(ctx, bill.id),
                  ),
              ],
            ),
          ),
    );
    if (!mounted || orderId == null) return;
    if (ref.read(cartProvider).isNotEmpty) {
      _toast('Send or hold the current cart first.');
      return;
    }
    await _openPayment(orderId);
  }

  /// Loads the bill into the cart and opens checkout. With no [table] (a bill
  /// from the For Payment list) nothing is left selected, because the table
  /// may already have new customers.
  Future<void> _openPayment(String orderId, {TableEntry? table}) async {
    try {
      // Prefer the stream's copy: promo lines are already grouped there.
      Order? order =
          ref
              .read(ordersStreamProvider)
              .asData
              ?.value
              .where((o) => o.id == orderId)
              .firstOrNull;
      if (order == null || order.items.isEmpty) {
        order = await ref
            .read(orderServiceProvider)
            .fetchOrderWithItems(orderId);
      }
      final cart = ref.read(cartProvider.notifier);
      cart.clear();
      cart.loadItems(
        order.items,
        orderDiscountAmount: order.discountAmount,
        orderDiscountType: DiscountType.fixed,
        tipAmount: order.tipAmount,
      );
      if (table == null) {
        ref.read(tableProvider.notifier).clearSelection();
      } else if (ref.read(tableProvider).selectedTableName != table.name) {
        ref.read(tableProvider.notifier).selectTable(table.name);
      }
      if (!mounted) return;
      final paid = await showDialog<Order>(
        context: context,
        barrierDismissible: false,
        builder:
            (_) => CheckoutDialog(
              featureManager: ref.read(featureManagerProvider),
              existingOrderId: orderId,
              existingOrder: order, // enables "Print Bill"
            ),
      );
      // Cancelled: don't leave the tab's items sitting in the cart.
      if (paid == null && mounted) ref.read(cartProvider.notifier).clear();
    } catch (e) {
      _toast('Could not open payment: $e');
    }
  }

  void _confirmFree(BuildContext context, String name) {
    showDialog(
      context: context,
      builder:
          (_) => AlertDialog(
            title: const Text('Free table?'),
            content: Text(
              'Table "$name" may still have an unpaid order. '
              'Freeing it will not cancel or pay that order — it stays open in '
              'Orders → Active. Mark as available anyway?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () {
                  Navigator.pop(context);
                  ref.read(tableProvider.notifier).freeTable(name);
                },
                child: const Text(
                  'Free Table',
                  style: TextStyle(color: AppColors.success),
                ),
              ),
            ],
          ),
    );
  }
}

// ── Table widget ──────────────────────────────────────────────────────────────

class _TableWidget extends StatefulWidget {
  final TableEntry table;
  final bool isSelected;
  final bool editMode;
  final VoidCallback onTap;
  final void Function(double x, double y) onDragEnd;
  final Widget? Function(TableEntry table)? statusBuilder;

  const _TableWidget({
    super.key,
    required this.table,
    required this.isSelected,
    required this.editMode,
    required this.onTap,
    required this.onDragEnd,
    this.statusBuilder,
  });

  @override
  State<_TableWidget> createState() => _TableWidgetState();
}

class _TableWidgetState extends State<_TableWidget> {
  late double _x;
  late double _y;

  /// Redraws the tile so the no-order warning turns red on time.
  Timer? _tick;

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 15), (_) {
      if (mounted && widget.table.visit == TableVisitState.seatedNoOrder) {
        setState(() {});
      }
    });
    _x = widget.table.x;
    _y = widget.table.y;
  }

  @override
  void didUpdateWidget(_TableWidget old) {
    super.didUpdateWidget(old);
    if (!widget.editMode) {
      _x = widget.table.x;
      _y = widget.table.y;
    }
  }

  bool get _overdue =>
      widget.table.visit == TableVisitState.seatedNoOrder &&
      isSeatedNoOrderOverdue(
        now: DateTime.now(),
        seatedAt: widget.table.seatedAt!,
      );

  /// Null for a free table.
  Color? get _stateColor => switch (widget.table.visit) {
    TableVisitState.available => null,
    TableVisitState.seatedNoOrder =>
      _overdue ? AppColors.danger : Colors.orange,
    TableVisitState.occupied => AppColors.danger,
    TableVisitState.paidSeated => AppColors.success,
    TableVisitState.cleaning => Colors.blueGrey,
  };

  Color get _bgColor {
    if (widget.isSelected) return AppColors.primary;
    return _stateColor?.withValues(alpha: _overdue ? 0.35 : 0.15) ??
        Colors.white;
  }

  Color get _borderColor {
    if (widget.isSelected) return AppColors.primary;
    return _stateColor?.withValues(alpha: 0.6) ?? AppColors.divider;
  }

  Color get _textColor {
    if (widget.isSelected) return Colors.white;
    return _stateColor ?? AppColors.textPrimary;
  }

  IconData get _icon => switch (widget.table.visit) {
    TableVisitState.available => Icons.table_restaurant_outlined,
    TableVisitState.cleaning => Icons.cleaning_services_outlined,
    _ => Icons.people_outlined,
  };

  String get _label => switch (widget.table.visit) {
    TableVisitState.available => widget.isSelected ? 'Selected' : 'Free',
    TableVisitState.seatedNoOrder => 'No order',
    TableVisitState.occupied => 'Busy',
    TableVisitState.paidSeated => 'Paid',
    TableVisitState.cleaning => 'Cleaning',
  };

  @override
  Widget build(BuildContext context) {
    final w = widget.table.w;
    final h = widget.table.h;

    final tableBox = GestureDetector(
      onTap: widget.onTap,
      // Deltas are in canvas units, so dragging stays accurate when zoomed.
      onPanUpdate:
          widget.editMode
              ? (d) => setState(() {
                _x = (_x + d.delta.dx).clamp(0, 1000 - w);
                _y = (_y + d.delta.dy).clamp(0, 800 - h);
              })
              : null,
      onPanEnd:
          widget.editMode
              ? (_) {
                // Snap to a half-grid step so rows line up.
                setState(() {
                  _x = ((_x / 20).round() * 20.0).clamp(0, 1000 - w);
                  _y = ((_y / 20).round() * 20.0).clamp(0, 800 - h);
                });
                widget.onDragEnd(_x, _y);
              }
              : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        width: w,
        height: h,
        decoration: BoxDecoration(
          color: _bgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _borderColor, width: 2),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.06),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              _icon,
              size: 20,
              color: _textColor.withValues(alpha: 0.7),
            ),
            const SizedBox(height: 4),
            Text(
              widget.table.name,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: _textColor,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            widget.statusBuilder?.call(widget.table) ??
                Text(
                  _label,
                  style: TextStyle(
                    fontSize: 9,
                    color: _textColor.withValues(alpha: 0.7),
                  ),
                ),
          ],
        ),
      ),
    );

    return Positioned(left: _x, top: _y, child: tableBox);
  }
}

// ── Grid background painter ───────────────────────────────────────────────────

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint =
        Paint()
          ..color = AppColors.divider.withValues(alpha: 0.5)
          ..strokeWidth = 0.5;

    const step = 40.0;
    for (double x = 0; x <= size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y <= size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(_GridPainter old) => false;
}
