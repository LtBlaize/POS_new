// lib/features/orders/orders_screen.dart
import 'package:fluxpoint/shared/table_label.dart';
import 'package:flutter/material.dart';
import 'package:fluxpoint/features/auth/manager_override_dialog.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models/order.dart';
import '../../core/models/staff.dart';
import '../../core/providers/order_provider.dart';
import '../../core/providers/cart_provider.dart';
import '../../core/providers/staff_provider.dart';
import '../../core/services/feature_manager.dart';
import '../../features/auth/auth_provider.dart';
import '../../features/pos/dialogs/checkout_dialog.dart';
import '../../features/tables/table_provider.dart';
import '../../shared/widgets/app_colors.dart';
import 'widgets/void_item_dialog.dart';
import '../../core/models/cart_item.dart';
import '../../core/services/receipt_service.dart';
import '../../core/services/local_db_service.dart';
import '../../core/services/thermal_print_service.dart';
import '../../core/providers/app_context_provider.dart';
import '../pos/pos_screen.dart' show posActiveIndexProvider;
import '../tables/open_tab_provider.dart';
import '../../core/services/audit_service.dart';
import '../../core/services/samgyup_service.dart';

class OrdersScreen extends ConsumerStatefulWidget {
  final FeatureManager featureManager;
  const OrdersScreen({super.key, required this.featureManager});

  @override
  ConsumerState<OrdersScreen> createState() => _OrdersScreenState();
}

class _OrdersScreenState extends ConsumerState<OrdersScreen>
    with SingleTickerProviderStateMixin {
  late TabController _tabs;
  bool _allDates = false;
  DateTime? _pickedDate; // null = today

  DateTime? _openDate; // Open Tickets tab only; null = all dates
  List<Order>? _openSource; // set in build()

  bool get _restaurant => widget.featureManager.isRestaurantMode;
  int get _tabCount => _restaurant ? 4 : 3;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: _tabCount, vsync: this);
  }

  @override
  void didUpdateWidget(covariant OrdersScreen old) {
    super.didUpdateWidget(old);
    if (_tabs.length != _tabCount) {
      _tabs.dispose();
      _tabs = TabController(length: _tabCount, vsync: this);
    }
  }

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Today and "All" use the live stream; any other date is fetched.
    final AsyncValue<List<Order>> ordersAsync =
        (!_allDates && _pickedDate != null)
            ? ref.watch(ordersForDayProvider(_pickedDate!))
            : ref.watch(ordersStreamProvider);
    final isNarrow = MediaQuery.sizeOf(context).width < 600;

    // Open Tickets use their own source so a picked date on other tabs
    // doesn't hide older unpaid tickets.
    _openSource =
        (_openDate == null
                ? ref.watch(ordersStreamProvider)
                : ref.watch(ordersForDayProvider(_openDate!)))
            .valueOrNull;

    return Scaffold(
      backgroundColor: AppColors.surface,
      appBar: AppBar(
        title: const Text('Orders'),
        backgroundColor: Colors.black87,
        foregroundColor: Colors.white,
        titleTextStyle: TextStyle(
          fontSize: isNarrow ? 16 : 20,
          fontWeight: FontWeight.w700,
          color: Colors.white,
        ),
        bottom: TabBar(
          controller: _tabs,
          indicatorColor: Colors.white,
          labelColor: Colors.white,
          unselectedLabelColor: Colors.white54,
          labelStyle: TextStyle(
            fontSize: isNarrow ? 12 : 14,
            fontWeight: FontWeight.w600,
          ),
          tabs: [
            const Tab(text: 'All'),
            if (_restaurant) const Tab(text: 'Open Tickets'),
            const Tab(text: 'Active'),
            const Tab(text: 'Completed'),
          ],
        ),
      ),
      body: Column(children: [
        AnimatedBuilder(
          animation: _tabs,
          builder: (_, _) =>
              (_restaurant && _tabs.index == 1)
                  ? const SizedBox.shrink()
                  : _buildDateBar(),
        ),
        Expanded(child: ordersAsync.when(
        skipLoadingOnReload: true,
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) {
          final businessId = ref.read(activeBusinessIdProvider);
          if (businessId != null) {
            return FutureBuilder<List<Order>>(
              future: ref.read(localDbServiceProvider).getOrders(businessId),
              builder: (context, snap) {
                final cached = snap.data ?? [];
                if (cached.isNotEmpty) return _buildTabViews(cached);
                return Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.cloud_off_outlined,
                        size: 48,
                        color: Colors.grey,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        'Error: $e',
                        style: const TextStyle(
                          color: Colors.grey,
                          fontSize: 12,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 16),
                      ElevatedButton.icon(
                        onPressed: () => ref.invalidate(ordersStreamProvider),
                        icon: const Icon(Icons.refresh),
                        label: const Text('Retry'),
                      ),
                    ],
                  ),
                );
              },
            );
          }
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.cloud_off_outlined,
                  size: 48,
                  color: Colors.grey,
                ),
                const SizedBox(height: 12),
                const Text(
                  'Offline — no cached orders yet',
                  style: TextStyle(color: Colors.grey),
                ),
                const SizedBox(height: 16),
                ElevatedButton.icon(
                  onPressed: () => ref.invalidate(ordersStreamProvider),
                  icon: const Icon(Icons.refresh),
                  label: const Text('Retry'),
                ),
              ],
            ),
          );
        },
        data: (orders) => _buildTabViews(orders),
        )),
      ]),
    );
  }

  DateTime get _day {
    final n = DateTime.now();
    return _pickedDate ?? DateTime(n.year, n.month, n.day);
  }

  String _fmtDate(DateTime d) => '${d.day}/${d.month}/${d.year}';

  Future<void> _pickDate() async {
    final now = DateTime.now();
    final d = await showDatePicker(
      context: context,
      initialDate: _pickedDate ?? now,
      firstDate: DateTime(now.year - 2),
      lastDate: now,
    );
    if (d == null || !mounted) return;
    final day = DateTime(d.year, d.month, d.day);
    final today = DateTime(now.year, now.month, now.day);
    setState(() {
      _allDates = false;
      _pickedDate = day == today ? null : day;
      
    });
  }

  Widget _buildDateBar() {
    return Container(
      width: double.infinity,
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          ChoiceChip(
            label: const Text('Today'),
            selected: !_allDates && _pickedDate == null,
            onSelected: (_) => setState(() {
              _allDates = false;
              _pickedDate = null;
            }),
          ),
          ChoiceChip(
            avatar: const Icon(Icons.calendar_today, size: 14),
            label: Text(
              (!_allDates && _pickedDate != null)
                  ? _fmtDate(_pickedDate!)
                  : 'Pick date',
            ),
            selected: !_allDates && _pickedDate != null,
            onSelected: (_) => _pickDate(),
          ),
          ChoiceChip(
            label: const Text('All (last 30 days)'),
            selected: _allDates,
            onSelected: (_) => setState(() => _allDates = true),
          ),
        ],
      ),
    );
  }

  List<Order> _applyDate(List<Order> all) {
    if (_allDates) return all;
    final d = _day;
    return all.where((o) {
      final t = o.createdAt.toLocal();
      return t.year == d.year && t.month == d.month && t.day == d.day;
    }).toList();
  }

  Future<void> _pickOpenDate() async {
    final now = DateTime.now();
    final d = await showDatePicker(
      context: context,
      initialDate: _openDate ?? now,
      firstDate: DateTime(now.year - 2),
      lastDate: now,
    );
    if (d == null || !mounted) return;
    setState(() => _openDate = DateTime(d.year, d.month, d.day));
  }

  Widget _buildOpenFilterBar(int count) {
    return Container(
      width: double.infinity,
      color: Colors.white,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          ChoiceChip(
            label: const Text('All open'),
            selected: _openDate == null,
            onSelected: (_) => setState(() => _openDate = null),
          ),
          ChoiceChip(
            avatar: const Icon(Icons.calendar_today, size: 14),
            label: Text(
              _openDate != null ? _fmtDate(_openDate!) : 'Filter by date',
            ),
            selected: _openDate != null,
            onSelected: (_) => _pickOpenDate(),
          ),
          Text(
            '$count open',
            style: const TextStyle(fontSize: 12, color: Colors.grey),
          ),
        ],
      ),
    );
  }

  Widget _buildTabViews(List<Order> all) {
    final orders = _applyDate(all);
    final active = _filterActive(orders);
    final completed = _filterCompleted(orders);

    // Open tickets: unpaid and not cancelled, any date unless filtered.
    final open =
        (_openSource ?? all).where((o) {
          if (!o.isOpenTicket) return false;
          final d = _openDate;
          if (d == null) return true;
          final t = o.createdAt.toLocal();
          return t.year == d.year && t.month == d.month && t.day == d.day;
        }).toList();

    return TabBarView(
      controller: _tabs,
      children: [
        _OrderList(orders: orders, featureManager: widget.featureManager),
        if (_restaurant)
          Column(
            children: [
              _buildOpenFilterBar(open.length),
              Expanded(
                child: _OrderList(
                  orders: open,
                  featureManager: widget.featureManager,
                  emptyText: 'No open tickets.',
                ),
              ),
            ],
          ),
        _OrderList(orders: active, featureManager: widget.featureManager),
        _OrderList(orders: completed, featureManager: widget.featureManager),
      ],
    );
  }

  List<Order> _filterActive(List<Order> orders) =>
      orders
          .where(
            (o) =>
                o.status == OrderStatus.pending ||
                o.status == OrderStatus.preparing ||
                o.status == OrderStatus.ready ||
                (o.status == OrderStatus.completed && o.paidAt == null),
          )
          .toList();

  List<Order> _filterCompleted(List<Order> orders) =>
      orders
          .where(
            (o) =>
                (o.status == OrderStatus.completed && o.paidAt != null) ||
                o.status == OrderStatus.cancelled,
          )
          .toList();
}

// ── Order list ────────────────────────────────────────────────────────────────

class _OrderList extends StatelessWidget {
  final List<Order> orders;
  final FeatureManager featureManager;
  final String emptyText;
  const _OrderList({
    required this.orders,
    required this.featureManager,
    this.emptyText = 'No orders here.',
  });

  @override
  Widget build(BuildContext context) {
    if (orders.isEmpty) {
      return Center(
        child: Text(
          emptyText,
          style: const TextStyle(color: AppColors.textSecondary),
        ),
      );
    }

    final width = MediaQuery.sizeOf(context).width;

    if (width >= 900) {
      // Two columns, but each card sizes to its content. A fixed-aspect
      // GridView clipped the footer (Pay Now) on orders with many items.
      final rowCount = (orders.length + 1) ~/ 2;
      Widget card(int i) => _OrderCard(
        key: ValueKey('${orders[i].id}-${orders[i].status}'),
        order: orders[i],
        featureManager: featureManager,
      );
      return ListView.separated(
        padding: const EdgeInsets.all(16),
        itemCount: rowCount,
        separatorBuilder: (_, _) => const SizedBox(height: 12),
        itemBuilder: (_, row) {
          final a = row * 2;
          final b = a + 1;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: card(a)),
              const SizedBox(width: 12),
              Expanded(
                child: b < orders.length ? card(b) : const SizedBox.shrink(),
              ),
            ],
          );
        },
      );
    }

    return ListView.separated(
      padding: EdgeInsets.all(width < 600 ? 12 : 16),
      itemCount: orders.length,
      separatorBuilder: (_, _) => const SizedBox(height: 10),
      itemBuilder:
          (_, i) => _OrderCard(
            key: ValueKey('${orders[i].id}-${orders[i].status}'),
            order: orders[i],
            featureManager: featureManager,
          ),
    );
  }
}

// ── Order card ────────────────────────────────────────────────────────────────

class _OrderCard extends ConsumerWidget {
  final Order order;
  final FeatureManager featureManager;
  const _OrderCard({
    super.key,
    required this.order,
    required this.featureManager,
  });

  Color _accentColor(OrderStatus s, {bool isPaid = false}) {
    final hasKitchen = featureManager.hasFeature('kitchen');
    return switch (s) {
      OrderStatus.pending =>
        (isPaid && !hasKitchen)
            ? const Color(0xFF6B7280)
            : const Color(0xFFF59E0B),
      OrderStatus.preparing => const Color(0xFF3B82F6),
      OrderStatus.ready => const Color(0xFF10B981),
      OrderStatus.completed =>
        isPaid ? const Color(0xFF6B7280) : const Color(0xFFEF4444),
      OrderStatus.cancelled => const Color(0xFF9CA3AF),
    };
  }

  String _statusLabel(OrderStatus s, {bool isPaid = false}) {
    final hasKitchen = featureManager.hasFeature('kitchen');
    return switch (s) {
      OrderStatus.pending =>
        isPaid
            ? (hasKitchen ? 'Paid · In Queue' : 'Completed')
            : 'Unpaid · Pending',
      OrderStatus.preparing => 'Preparing',
      OrderStatus.ready => 'Ready to serve',
      OrderStatus.completed => isPaid ? 'Paid · Completed' : 'Served · Unpaid',
      OrderStatus.cancelled => 'Cancelled',
    };
  }

  /// Void item is only shown for active (unpaid, non-cancelled) orders.
  bool get _canVoid =>
      order.paidAt == null && order.status != OrderStatus.cancelled;

  /// Void entire order — same condition plus order must have items.
  bool get _canVoidOrder =>
      order.status != OrderStatus.cancelled &&
      order.paidAt == null &&
      order.items.isNotEmpty;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final accent = _accentColor(order.status, isPaid: order.paidAt != null);
    final isPaid = order.paidAt != null;
    final isNarrow = MediaQuery.sizeOf(context).width < 600;

    // Determine if current staff can void (manager / owner only)
    final activeStaff = ref.watch(activeStaffProvider);
    final canVoid =
        _canVoid &&
        featureManager.hasCoreAccess &&
        activeStaff != null &&
        (activeStaff.role == StaffRole.owner ||
            activeStaff.role == StaffRole.manager);

    // Fetch businessId for void service call
    final profile = ref.watch(profileProvider).asData?.value;
    final businessId = profile?.businessId ?? '';

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.divider),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 4,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // Accent bar
            Container(
              width: 5,
              decoration: BoxDecoration(
                color: accent,
                borderRadius: const BorderRadius.horizontal(
                  left: Radius.circular(12),
                ),
              ),
            ),

            Expanded(
              child: Padding(
                padding: EdgeInsets.all(isNarrow ? 10 : 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Header
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        Text(
                          order.customerName?.isNotEmpty == true
                              ? 'Order #${order.displayNumber} · ${order.customerName}'
                              : 'Order #${order.displayNumber}',
                          style: TextStyle(
                            fontWeight: FontWeight.w800,
                            fontSize: isNarrow ? 13 : 15,
                            color: AppColors.textPrimary,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: accent.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: accent.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Text(
                            _statusLabel(
                              order.status,
                              isPaid: order.paidAt != null,
                            ),
                            style: TextStyle(
                              fontSize: isNarrow ? 10 : 11,
                              fontWeight: FontWeight.w700,
                              color: accent,
                            ),
                          ),
                        ),
                      ],
                    ),

                    const SizedBox(height: 3),
                    Text(
                      featureManager.isRestaurantMode
                          ? '${_whereLabel(ref, order)} · ${_formatTime(order.createdAt)}'
                          : _formatTime(order.createdAt),
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppColors.textSecondary,
                      ),
                    ),

                    const SizedBox(height: 10),

                    // Items — with void button when allowed
                    if (order.notes?.trim().isNotEmpty ?? false) ...[
                      Text(
                        'Note: ${order.notes}',
                        style: const TextStyle(
                          fontSize: 11,
                          fontStyle: FontStyle.italic,
                          color: AppColors.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    if (order.items.isNotEmpty) ...[
                      ...order.items.map(
                        (item) => Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Row(
                            children: [
                              Container(
                                width: 20,
                                height: 20,
                                decoration: BoxDecoration(
                                  color: accent.withValues(alpha: 0.1),
                                  borderRadius: BorderRadius.circular(5),
                                ),
                                child: Center(
                                  child: Text(
                                    '${item.quantity}',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w800,
                                      color: accent,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  item.product.name,
                                  style: TextStyle(
                                    fontSize: isNarrow ? 12 : 13,
                                    color: AppColors.textPrimary,
                                  ),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              Text(
                                '₱${item.total.toStringAsFixed(2)}',
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: AppColors.textSecondary,
                                ),
                              ),
                              // ── Void button ───────────────────
                              // Promo lines can't be safely voided item-
                              // by-item — no clean way to isolate "this
                              // cart line" in local storage, and voiding
                              // one component out of a promo is an
                              // unresolved product question (see
                              // orders_screen notes). Void the whole
                              // order instead.
                              if (canVoid && !item.isPromo && item.lineKind == 'item') ...[
                                const SizedBox(width: 6),
                                _VoidItemButton(
                                  orderId: order.id,
                                  businessId: businessId,
                                  item: item,
                                  tableId: order.tableId,
                                  isLastItem: order.items.length == 1,
                                ),
                              ] else if (canVoid && (item.isPromo || item.lineKind != 'item')) ...[
                                const SizedBox(width: 6),
                                Tooltip(
                                  message:
                                      item.isPromo
                                          ? 'Promo items can\'t be voided individually — use "Void Order" below.'
                                          : 'Samgyup package, overtime and refill lines can\'t be voided individually.',
                                  child: Icon(
                                    Icons.lock_outline,
                                    size: 14,
                                    color: AppColors.textSecondary.withValues(
                                      alpha: 0.4,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                      const Divider(height: 14),
                    ],

                    // Footer
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            'Total: ₱${order.totalAmount.toStringAsFixed(2)}',
                            style: TextStyle(
                              fontWeight: FontWeight.w800,
                              fontSize: isNarrow ? 13 : 14,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const Spacer(),
                        if (order.isOpenTicket && order.billedOutAt != null)
                          const Padding(
                            padding: EdgeInsets.only(right: 8),
                            child: Text(
                              'For payment',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: AppColors.warning,
                              ),
                            ),
                          ),
                        if (isPaid && order.paymentMethod != null)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.check_circle,
                                size: 13,
                                color: Color(0xFF6B7280),
                              ),
                              const SizedBox(width: 4),
                              Text(
                                order.paymentMethod!.value.toUpperCase(),
                                style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF6B7280),
                                ),
                              ),
                              const SizedBox(width: 8),
                              _ReprintButton(order: order),
                            ],
                          )
                        else if (order.paidAt == null &&
                            order.status != OrderStatus.cancelled) ...[
                          if (featureManager.isRestaurantMode) ...[
                            _AddItemsButton(order: order),
                            const SizedBox(width: 8),
                          ],
                          if (order.tableId != null)
                            _PrintBillButton(order: order),
                          const SizedBox(width: 8),
                          _PayNowButton(
                            order: order,
                            featureManager: featureManager,
                          ),
                        ],
                        if (_canVoidOrder &&
                            featureManager.hasCoreAccess &&
                            activeStaff != null &&
                            (activeStaff.role == StaffRole.owner ||
                                activeStaff.role == StaffRole.manager)) ...[
                          const SizedBox(width: 8),
                          _VoidOrderButton(
                            order: order,
                            businessId: businessId,
                            staffId: activeStaff.id,
                            staffName: activeStaff.name,
                          ),
                        ],
                      ],
                    ),

                    if (isPaid &&
                        order.paymentMethod == PaymentMethod.cash &&
                        order.amountTendered != null &&
                        order.changeAmount != null) ...[
                      const SizedBox(height: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        decoration: BoxDecoration(
                          color: AppColors.surface,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          children: [
                            Flexible(
                              child: Text(
                                'Tendered: ₱${order.amountTendered!.toStringAsFixed(2)}',
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: AppColors.textSecondary,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const Spacer(),
                            Text(
                              'Change: ₱${order.changeAmount!.toStringAsFixed(2)}',
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: AppColors.textPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _whereLabel(WidgetRef ref, Order o) {
    if (o.tableId != null) {
      final n = ref.read(tableProvider).tableNameForUuid(o.tableId!);
      return n != null ? tableLabel(n) : 'Table';
    }
    final restaurant = ref.read(featureManagerProvider).isRestaurantMode;
    return switch (o.orderType) {
      OrderType.takeOut => restaurant ? 'Take out' : 'Takeout',
      OrderType.delivery => 'Delivery',
      OrderType.walkIn => restaurant ? 'Dine-in' : 'Walk-in',
    };
  }

  String _formatTime(DateTime dt) {
    final h =
        dt.hour == 0
            ? 12
            : dt.hour > 12
            ? dt.hour - 12
            : dt.hour;
    final m = dt.minute.toString().padLeft(2, '0');
    final period = dt.hour >= 12 ? 'PM' : 'AM';
    return '$h:$m $period';
  }
}

// ── Void item button ──────────────────────────────────────────────────────────

class _VoidItemButton extends ConsumerWidget {
  final String orderId;
  final String businessId;
  final CartItem item;
  final String? tableId;
  final bool isLastItem;

  const _VoidItemButton({
    required this.orderId,
    required this.businessId,
    required this.item,
    this.tableId,
    this.isLastItem = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return GestureDetector(
      onTap: () async {
        final result = await showVoidItemDialog(
          context: context,
          ref: ref,
          orderId: orderId,
          businessId: businessId,
          item: item,
        );

        final tid = tableId;
        if (result != null && isLastItem && tid != null) {
          final name = ref.read(tableProvider).tableNameForUuid(tid);
          final others = (ref.read(ordersStreamProvider).asData?.value ??
                  const <Order>[])
              .any((o) =>
                  o.id != orderId &&
                  o.tableId == tid &&
                  o.holdsTable);
          final billedOut = (ref.read(ordersStreamProvider).asData?.value ??
                  const <Order>[])
              .any((o) => o.id == orderId && o.billedOutAt != null);
          if (name != null && !others && !billedOut) {
            ref.read(tableProvider.notifier).releaseAfterVoid(name);
          }
        }
        if (result != null && context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Row(
                children: [
                  const Icon(
                    Icons.check_circle_outline,
                    color: Colors.white,
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '${item.product.name} voided — '
                      '${result.record.reason}',
                    ),
                  ),
                ],
              ),
              backgroundColor: AppColors.success,
              behavior: SnackBarBehavior.floating,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
              ),
              margin: const EdgeInsets.all(16),
            ),
          );
        }
      },
      child: Tooltip(
        message: 'Void this item',
        child: Container(
          width: 26,
          height: 26,
          decoration: BoxDecoration(
            color: AppColors.danger.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: AppColors.danger.withValues(alpha: 0.25)),
          ),
          child: Icon(
            Icons.remove_circle_outline,
            size: 14,
            color: AppColors.danger,
          ),
        ),
      ),
    );
  }
}

// ── Void Order button ─────────────────────────────────────────────────────────

class _VoidOrderButton extends ConsumerStatefulWidget {
  final Order order;
  final String businessId;
  final String staffId;
  final String staffName;

  const _VoidOrderButton({
    required this.order,
    required this.businessId,
    required this.staffId,
    required this.staffName,
  });

  @override
  ConsumerState<_VoidOrderButton> createState() => _VoidOrderButtonState();
}

class _VoidOrderButtonState extends ConsumerState<_VoidOrderButton> {
  bool _loading = false;

  Future<void> _confirmVoid() async {
    final reasonController = TextEditingController();

    final confirmed = await showDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: const Text('Void Entire Order?'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'This will cancel Order #${widget.order.displayNumber} '
                  'and reverse all inventory. This cannot be undone.',
                  style: const TextStyle(fontSize: 13),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: reasonController,
                  decoration: InputDecoration(
                    labelText: 'Reason',
                    hintText: 'e.g. Customer cancelled',
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                style: TextButton.styleFrom(foregroundColor: Colors.red),
                child: const Text('Void Order'),
              ),
            ],
          ),
    );

    if (confirmed != true || !mounted) return;

    final approver = await requireManagerOverride(
      context: context,
      ref: ref,
      action: 'Void Order #${widget.order.displayNumber}',
    );
    if (approver == null || !mounted) return;

    final reason =
        reasonController.text.trim().isEmpty
            ? 'Voided by staff'
            : reasonController.text.trim();

    setState(() => _loading = true);
    try {
      await ref
          .read(orderServiceProvider)
          .voidOrder(
            orderId: widget.order.id,
            businessId: widget.businessId,
            reason: reason,
            voidedByStaffId: approver.id,
            voidedByStaffName: approver.name,
            items: widget.order.items,
          );
      await ref
          .read(auditServiceProvider)
          .log(
            actionType: AuditAction.voidOrder,
            entityType: 'order',
            entityId: widget.order.id,
            description:
                'Voided Order #${widget.order.displayNumber} — reason: $reason',
            metadata: {
              'order_id': widget.order.id,
              'order_number': widget.order.orderNumber,
              'total': widget.order.totalAmount,
              'customer_name': widget.order.customerName,
              'reason': reason,
            },
          );

      await ref
          .read(samgyupServiceProvider)
          .cancelForVoidedOrder(widget.order.id);

      // Release the table if nothing else is open on it.
      final tableId = widget.order.tableId;
      if (tableId != null) {
        final name = ref.read(tableProvider).tableNameForUuid(tableId);
        final others = (ref.read(ordersStreamProvider).asData?.value ??
                const <Order>[])
            .any(
              (o) =>
                  o.id != widget.order.id &&
                  o.tableId == tableId &&
                  o.holdsTable,
            );
        if (name != null && !others && widget.order.billedOutAt == null) {
          ref.read(tableProvider.notifier).releaseAfterVoid(name);
        }
      }

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Order #${widget.order.displayNumber} voided'),
            backgroundColor: Colors.red.shade600,
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            margin: const EdgeInsets.all(16),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SizedBox(
        width: 20,
        height: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    return GestureDetector(
      onTap: _confirmVoid,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        decoration: BoxDecoration(
          color: Colors.red.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.red.withValues(alpha: 0.25)),
        ),
        child: const Text(
          'Void Order',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: Colors.red,
          ),
        ),
      ),
    );
  }
}

// ── Reprint button ────────────────────────────────────────────────────────────

class _ReprintButton extends ConsumerStatefulWidget {
  final Order order;
  const _ReprintButton({required this.order});

  @override
  ConsumerState<_ReprintButton> createState() => _ReprintButtonState();
}

class _ReprintButtonState extends ConsumerState<_ReprintButton> {
  bool _loading = false;

  Future<void> _reprint() async {
    setState(() => _loading = true);
    try {
      final receiptService = ref.read(receiptServiceProvider);
      final receipt = await receiptService.fetchReceiptForOrder(
        widget.order.id,
      );

      if (!mounted) return;

      if (receipt == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('No receipt found for this order.'),
            backgroundColor: Colors.orange,
          ),
        );
        return;
      }

      // Show receipt preview dialog
      await showDialog(
        context: context,
        builder:
            (ctx) => _ReceiptPreviewDialog(
              receipt: receipt,
              order: widget.order,
              onPrint: () async {
                // Same receipt as after payment: combined items, the table,
                // and the amounts saved on the receipt when it was paid.
                final o = widget.order;
                final tableName = o.tableId == null
                    ? null
                    : ref.read(tableProvider).tableNameForUuid(o.tableId!);
                final savedName = (receipt['business_name'] as String?)?.trim();
                final business =
                    ref.read(profileProvider).asData?.value?.business;
                await ThermalPrintService.printReceipt(
                  order: o.copyWith(
                    items: mergeForReceipt(o.items),
                    referenceNumber:
                        o.referenceNumber ??
                        receipt['reference_number'] as String?,
                  ),
                  tendered:
                      (receipt['amount_tendered'] as num?)?.toDouble() ??
                      o.amountTendered ??
                      o.totalAmount,
                  change:
                      (receipt['change_amount'] as num?)?.toDouble() ??
                      o.changeAmount ??
                      0.0,
                  businessName:
                      (savedName?.isNotEmpty ?? false)
                          ? savedName!
                          : (business?.name ?? 'My Business'),
                  tableNumber: tableName,
                );
                await receiptService.markReprinted(receipt['id'] as String);
              },
            ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SizedBox(
        width: 16,
        height: 16,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    return Tooltip(
      message: 'Reprint receipt',
      child: GestureDetector(
        onTap: _reprint,
        child: Container(
          padding: const EdgeInsets.all(5),
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.circular(6),
            border: Border.all(color: AppColors.divider),
          ),
          child: const Icon(
            Icons.receipt_outlined,
            size: 14,
            color: AppColors.textSecondary,
          ),
        ),
      ),
    );
  }
}

// ── Receipt preview dialog ────────────────────────────────────────────────────

class _ReceiptPreviewDialog extends StatelessWidget {
  final Map<String, dynamic> receipt;
  final Order order;
  final Future<void> Function() onPrint;

  const _ReceiptPreviewDialog({
    required this.receipt,
    required this.order,
    required this.onPrint,
  });

  @override
  Widget build(BuildContext context) {
    final reprintCount = receipt['reprint_count'] as int? ?? 0;
    final issuedAt =
        receipt['issued_at'] != null
            ? DateTime.parse(receipt['issued_at'] as String).toLocal()
            : order.createdAt;

    String fmt(DateTime dt) {
      final h =
          dt.hour > 12
              ? dt.hour - 12
              : dt.hour == 0
              ? 12
              : dt.hour;
      final m = dt.minute.toString().padLeft(2, '0');
      final period = dt.hour >= 12 ? 'PM' : 'AM';
      return '${dt.month}/${dt.day}/${dt.year} $h:$m $period';
    }

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Title bar
            Container(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 16),
              decoration: const BoxDecoration(
                color: Color(0xFF1F2937),
                borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.receipt_outlined,
                    color: Colors.white,
                    size: 18,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      receipt['receipt_number'] as String? ?? 'Receipt',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  if (reprintCount > 0)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.orange.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        'Reprint #$reprintCount',
                        style: const TextStyle(
                          color: Colors.orange,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  const SizedBox(width: 8),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(
                      Icons.close,
                      color: Colors.white70,
                      size: 18,
                    ),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ],
              ),
            ),

            // Receipt body
            Flexible(child: SingleChildScrollView(child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Business name
                  Center(
                    child: Text(
                      receipt['business_name'] as String? ?? 'My Business',
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  if (receipt['business_address'] != null) ...[
                    const SizedBox(height: 2),
                    Center(
                      child: Text(
                        receipt['business_address'] as String,
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppColors.textSecondary,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                  const Divider(),
                  const SizedBox(height: 8),

                  // Order info
                  _ReceiptLine('Order #', order.displayNumber),
                  _ReceiptLine('Date', fmt(issuedAt)),
                  if (order.paymentMethod != null)
                    _ReceiptLine(
                      'Payment',
                      order.paymentMethod!.value.toUpperCase(),
                    ),
                  if (receipt['reference_number'] != null)
                    _ReceiptLine(
                      'Ref #',
                      receipt['reference_number'] as String,
                    ),
                  const SizedBox(height: 8),
                  const Divider(),
                  const SizedBox(height: 8),

                  // Items
                  ...order.items.where((i) => i.lineKind != 'refill').map(
                    (item) => Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Row(
                        children: [
                          Text(
                            '${item.quantity}×',
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppColors.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              item.product.name,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          Text(
                            '₱${item.total.toStringAsFixed(2)}',
                            style: const TextStyle(fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Divider(),
                  const SizedBox(height: 8),

                  // Totals
                  if (order.discountAmount > 0)
                    _ReceiptLine(
                      'Discount',
                      '−₱${order.discountAmount.toStringAsFixed(2)}',
                    ),
                  if (order.taxAmount > 0)
                    _ReceiptLine(
                      'Tax',
                      '₱${order.taxAmount.toStringAsFixed(2)}',
                    ),
                  _ReceiptLine(
                    'Total',
                    '₱${order.totalAmount.toStringAsFixed(2)}',
                    bold: true,
                  ),
                  if (order.amountTendered != null)
                    _ReceiptLine(
                      'Tendered',
                      '₱${order.amountTendered!.toStringAsFixed(2)}',
                    ),
                  if (order.changeAmount != null)
                    _ReceiptLine(
                      'Change',
                      '₱${order.changeAmount!.toStringAsFixed(2)}',
                    ),

                  if (receipt['footer_text'] != null) ...[
                    const SizedBox(height: 12),
                    Center(
                      child: Text(
                        receipt['footer_text'] as String,
                        style: const TextStyle(
                          fontSize: 11,
                          color: AppColors.textSecondary,
                        ),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ],
                ],
              ),
            ))),

            // Actions
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
              child: Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: () => Navigator.pop(context),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: const Text('Close'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: () async {
                        final nav = Navigator.of(context);
                        final messenger = ScaffoldMessenger.of(context);
                        await onPrint();
                        nav.pop();
                        messenger.showSnackBar(
                          const SnackBar(
                            content: Text('Receipt sent to printer'),
                            backgroundColor: Color(0xFF10B981),
                          ),
                        );
                      },
                      icon: const Icon(Icons.print_outlined, size: 16),
                      label: const Text('Print'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF1F2937),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReceiptLine extends StatelessWidget {
  final String label;
  final String value;
  final bool bold;

  const _ReceiptLine(this.label, this.value, {this.bold = false});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: bold ? AppColors.textPrimary : AppColors.textSecondary,
              fontWeight: bold ? FontWeight.w700 : FontWeight.normal,
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 12,
              fontWeight: bold ? FontWeight.w800 : FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

// ── Print Bill button ─────────────────────────────────────────────────────────

class _PrintBillButton extends ConsumerStatefulWidget {
  final Order order;
  const _PrintBillButton({required this.order});

  @override
  ConsumerState<_PrintBillButton> createState() => _PrintBillButtonState();
}

class _PrintBillButtonState extends ConsumerState<_PrintBillButton> {
  bool _loading = false;

  Future<void> _printBill() async {
    setState(() => _loading = true);
    try {
      final profile = ref.read(profileProvider).asData?.value;
      final business = profile?.business;
      final o = widget.order;

      await ThermalPrintService.printBill(
        order: o.copyWith(items: mergeForReceipt(o.items)),
        businessName: business?.name ?? 'My Business',
        businessAddress: business?.address,
        tableNumber: o.tableId == null
            ? null
            : ref.read(tableProvider).tableNameForUuid(o.tableId!),
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Row(
              children: [
                Icon(Icons.print_outlined, color: Colors.white, size: 16),
                SizedBox(width: 8),
                Text('Bill sent to printer'),
              ],
            ),
            backgroundColor: const Color(0xFF1F2937),
            behavior: SnackBarBehavior.floating,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            margin: const EdgeInsets.all(16),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Print failed: $e'),
            backgroundColor: Colors.red,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SizedBox(
        width: 20,
        height: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }
    return Tooltip(
      message: 'Print bill',
      child: GestureDetector(
        onTap: _printBill,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xFF1F2937).withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: const Color(0xFF1F2937).withValues(alpha: 0.25),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: const [
              Icon(
                Icons.receipt_long_outlined,
                size: 13,
                color: Color(0xFF1F2937),
              ),
              SizedBox(width: 5),
              Text(
                'Bill',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF1F2937),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Pay Now button (unchanged from original) ──────────────────────────────────
class _PayNowButton extends ConsumerStatefulWidget {
  final Order order;
  final FeatureManager featureManager;
  const _PayNowButton({required this.order, required this.featureManager});

  @override
  ConsumerState<_PayNowButton> createState() => _PayNowButtonState();
}

class _PayNowButtonState extends ConsumerState<_PayNowButton> {
  bool _loading = false;

  Future<void> _openCheckout() async {
    setState(() => _loading = true);
    try {
      Order order = widget.order;
      if (order.items.isEmpty) {
        order = await ref
            .read(orderServiceProvider)
            .fetchOrderWithItems(order.id);
      }

      if (!mounted) return;

      if (ref.read(cartProvider).isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Send or hold the current cart first.')),
        );
        return;
      }
      final cartNotifier = ref.read(cartProvider.notifier);
      cartNotifier.loadItems(
        order.items,
        orderDiscountAmount: order.discountAmount,
        orderDiscountType: DiscountType.fixed,
        tipAmount: order.tipAmount,
      );

      final tableNotifier = ref.read(tableProvider.notifier);
      // A billed-out bill's table may already have new customers, so it is
      // never selected.
      final tableName =
          order.tableId == null || order.billedOutAt != null
              ? null
              : ref.read(tableProvider).tableNameForUuid(order.tableId!);
      if (tableName != null) {
        if (ref.read(tableProvider).selectedTableName != tableName) {
          tableNotifier.selectTable(tableName);
        }
      } else {
        // Table-less ticket: don't leave another table selected, or it
        // could be freed after payment.
        tableNotifier.clearSelection();
      }

      if (!mounted) return;

      final paid = await showDialog<Order>(
        context: context,
        barrierDismissible: false,
        builder:
            (_) => CheckoutDialog(
              featureManager: widget.featureManager,
              existingOrderId: order.id,
              existingOrder: order, // enables Print Bill
            ),
      );
      // Cancelled: don't leave the ticket's lines sitting in the cart.
      if (paid == null) cartNotifier.clear();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e'), backgroundColor: Colors.red),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const SizedBox(
        width: 20,
        height: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }

    return GestureDetector(
      onTap: _openCheckout,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: const Color(0xFF10B981),
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Text(
          'Pay Now',
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: Colors.white,
          ),
        ),
      ),
    );
  }
}

// ── Add Items (open ticket) ───────────────────────────────────────────────────
class _AddItemsButton extends ConsumerWidget {
  final Order order;
  const _AddItemsButton({required this.order});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    const amber = Color(0xFFF59E0B);
    return Tooltip(
      message: 'Add items to this ticket',
      child: GestureDetector(
        onTap: () {
          if (ref.read(cartProvider).isNotEmpty) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text('Send or hold the current cart first.'),
              ),
            );
            return;
          }
          if (order.billedOutAt != null) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  'This bill is with the cashier. Undo bill out to add to it, '
                  'or start a new order.',
                ),
              ),
            );
            return;
          }
          final tables = ref.read(tableProvider);
          final tableName =
              order.tableId == null
                  ? null
                  : tables.tableNameForUuid(order.tableId!);
          ref.read(openTabProvider.notifier).state = OpenTab(
            orderId: order.id,
            orderNumber: order.orderNumber,
            tableName: tableName,
            customerName: order.customerName,
            existingTotal: order.totalAmount,
          );
          final notifier = ref.read(tableProvider.notifier);
          if (tableName != null) {
            if (tables.selectedTableName != tableName) {
              notifier.selectTable(tableName);
            }
          } else {
            notifier.clearSelection();
          }
          ref.read(posActiveIndexProvider.notifier).state = 0; // POS tab
        },
        child: Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: amber.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: amber.withValues(alpha: 0.4)),
          ),
          child: const Icon(Icons.add_shopping_cart, size: 15, color: amber),
        ),
      ),
    );
  }
}
