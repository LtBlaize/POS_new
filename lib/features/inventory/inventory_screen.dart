// lib/features/inventory/inventory_screen.dart
import '../auth/auth_provider.dart';
import 'package:flutter/material.dart';
import '../settings/widgets/samgyup_package_settings_section.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'inventory_service.dart';
import 'inventory_import_service.dart';
import 'inventory_export_service.dart';
import 'widgets/import_preview_dialog.dart';
import '../../shared/widgets/app_colors.dart';
import 'widgets/add_product_dialog.dart';
import 'widgets/inventory_shared.dart';
import 'widgets/inventory_filter.dart';
import 'widgets/inventory_row.dart';
import 'widgets/category_management_dialog.dart';
import 'widgets/promo_settings_section.dart';
import '../../core/models/staff.dart';
import '../../core/providers/staff_provider.dart';
// ── Filter state provider ─────────────────────────────────────────────────────

final _filterProvider = StateProvider<InventoryFilterState>(
  (ref) => const InventoryFilterState(),
);

final _showRemovedProvider = StateProvider<bool>((ref) => false);

// ── Screen ────────────────────────────────────────────────────────────────────

class InventoryScreen extends ConsumerWidget {
  const InventoryScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isOwner = ref.watch(activeStaffProvider)?.role == StaffRole.owner;
    if (!isOwner) return const _ProductsTab();

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        backgroundColor: AppColors.surface,
        body: Column(
          children: [
            Material(
              color: Colors.white,
              child: Align(
                alignment: Alignment.centerLeft,
                child: TabBar(
                  isScrollable: true,
                  labelColor: AppColors.primary,
                  unselectedLabelColor: AppColors.textSecondary,
                  indicatorColor: AppColors.primary,
                  dividerColor: AppColors.divider,
                  labelStyle: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                  tabs: const [
                    Tab(text: 'Products'),
                    Tab(text: 'Promos & Packages'),
                  ],
                ),
              ),
            ),
            const Expanded(
              child: TabBarView(
                physics: NeverScrollableScrollPhysics(),
                children: [_ProductsTab(), _PromosTab()],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PromosTab extends StatelessWidget {
  const _PromosTab();

  @override
  Widget build(BuildContext context) {
    final isPhone = inventoryLayoutOf(context) == InventoryLayout.phone;
    return Scaffold(
      backgroundColor: AppColors.surface,
      body: ListView(
        padding: EdgeInsets.all(isPhone ? 12 : 24),
        children: [
          Container(
            padding: EdgeInsets.all(isPhone ? 14 : 20),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: AppColors.divider),
            ),
            child: const PromoSettingsSection(),
          ),
          Consumer(
            builder: (context, ref, _) {
              final samgyup = ref.watch(featureManagerProvider).isSamgyupMode;
              if (!samgyup) return const SizedBox.shrink();
              return Container(
                margin: const EdgeInsets.only(top: 16),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: AppColors.divider),
                ),
                child: const SamgyupPackageSettingsSection(),
              );
            },
          ),
        ],
      ),
    );
  }
}

// ── Products tab (the original inventory screen) ─────────────────────────────

class _ProductsTab extends ConsumerWidget {
  const _ProductsTab();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final inventoryState = ref.watch(inventoryProvider);
    final filter = ref.watch(_filterProvider);
    final layout = inventoryLayoutOf(context);
    final isOwnerUser = ref.watch(activeStaffProvider)?.role == StaffRole.owner;
    final showRemoved = isOwnerUser && ref.watch(_showRemovedProvider);

    // Full-page spinner only on the first load. Background refreshes (after a
    // stock change) keep the list on screen, so the scroll position stays.
    if (inventoryState.loading && inventoryState.entries.isEmpty) {
      return const Scaffold(
        backgroundColor: AppColors.surface,
        body: Center(child: CircularProgressIndicator()),
      );
    }

    if (inventoryState.error != null && inventoryState.entries.isEmpty) {
      return Scaffold(
        backgroundColor: AppColors.surface,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.cloud_off_outlined,
                size: 48,
                color: AppColors.danger,
              ),
              const SizedBox(height: 12),
              const Text(
                'Offline — no cached inventory yet',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.grey),
              ),
              const SizedBox(height: 16),
              ElevatedButton.icon(
                onPressed: () => ref.read(inventoryProvider.notifier).refresh(),
                icon: const Icon(Icons.refresh),
                label: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }

    final entries = inventoryState.entries;
    final lowCount = inventoryState.lowStockItems.length;

    final categories =
        entries.map((e) => e.product.category).toSet().toList()..sort();

    final filtered = _applyFilters(entries, filter);

    return Scaffold(
      backgroundColor: AppColors.surface,
      body: Column(
        children: [
          SizedBox(
            height: 2,
            child:
                inventoryState.loading
                    ? const LinearProgressIndicator(minHeight: 2)
                    : null,
          ),
          // ── Header ────────────────────────────────────────────────
          Container(
            color: Colors.white,
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (layout == InventoryLayout.phone) ...[
                  // ── Phone: row 1 — title + stats ──────────────
                  Row(
                    children: [
                      const Text(
                        'Inventory',
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: AppColors.textPrimary,
                          letterSpacing: -0.5,
                        ),
                      ),
                      const Spacer(),
                      StatPill(
                        label: 'SKUs',
                        value: '${entries.length}',
                        color: AppColors.primary,
                      ),
                      if (lowCount > 0) ...[
                        const SizedBox(width: 6),
                        StatPill(
                          label: 'Low',
                          value: '$lowCount',
                          color: AppColors.danger,
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 10),
                  // ── Phone: row 2 — add + import + export + refresh ──
                  Row(
                    children: [
                      Expanded(
                        child: ElevatedButton.icon(
                          onPressed:
                              () => showDialog(
                                context: context,
                                barrierDismissible: false,
                                builder: (_) => const AddProductDialog(),
                              ),
                          icon: const Icon(Icons.add, size: 16),
                          label: const Text(
                            'Add Product',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: AppColors.primary,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 10,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        onPressed: () => showCategoryManagementDialog(context),
                        icon: const Icon(
                          Icons.category_outlined,
                          size: 18,
                          color: AppColors.primary,
                        ),
                        tooltip: 'Manage Categories',
                        style: IconButton.styleFrom(
                          backgroundColor: AppColors.primary.withValues(
                            alpha: 0.08,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      _ImportButton(),
                      const SizedBox(width: 4),
                      _ExportButton(),
                      const SizedBox(width: 4),
                      IconButton(
                        onPressed:
                            () =>
                                ref.read(inventoryProvider.notifier).refresh(),
                        icon: const Icon(
                          Icons.refresh,
                          size: 18,
                          color: AppColors.textSecondary,
                        ),
                        tooltip: 'Refresh',
                        style: IconButton.styleFrom(
                          backgroundColor: AppColors.surface,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    ],
                  ),
                ] else ...[
                  // ── Tablet/desktop: single row ─────────────────
                  Row(
                    children: [
                      const Text(
                        'Inventory',
                        style: TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          color: AppColors.textPrimary,
                          letterSpacing: -0.5,
                        ),
                      ),
                      const Spacer(),
                      StatPill(
                        label: 'Total SKUs',
                        value: '${entries.length}',
                        color: AppColors.primary,
                      ),
                      const SizedBox(width: 8),
                      if (lowCount > 0) ...[
                        StatPill(
                          label: 'Low Stock',
                          value: '$lowCount',
                          color: AppColors.danger,
                        ),
                        const SizedBox(width: 8),
                      ],
                      ElevatedButton.icon(
                        onPressed:
                            () => showDialog(
                              context: context,
                              barrierDismissible: false,
                              builder: (_) => const AddProductDialog(),
                            ),
                        icon: const Icon(Icons.add, size: 16),
                        label: const Text(
                          'Add Product',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      OutlinedButton.icon(
                        onPressed: () => showCategoryManagementDialog(context),
                        icon: const Icon(Icons.category_outlined, size: 15),
                        label: const Text(
                          'Categories',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.primary,
                          side: const BorderSide(color: AppColors.primary),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _ImportButton(),
                      const SizedBox(width: 4),
                      _ExportButton(),
                      const SizedBox(width: 4),
                      IconButton(
                        onPressed:
                            () =>
                                ref.read(inventoryProvider.notifier).refresh(),
                        icon: const Icon(
                          Icons.refresh,
                          size: 18,
                          color: AppColors.textSecondary,
                        ),
                        tooltip: 'Refresh',
                        style: IconButton.styleFrom(
                          backgroundColor: AppColors.surface,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],

                const SizedBox(height: 16),

                // Search + filter row
                Row(
                  children: [
                    Expanded(
                      child: Container(
                        height: 40,
                        decoration: BoxDecoration(
                          color: AppColors.surface,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: AppColors.divider),
                        ),
                        child: Row(
                          children: [
                            const SizedBox(width: 12),
                            const Icon(
                              Icons.search,
                              size: 16,
                              color: AppColors.textSecondary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: TextField(
                                onChanged:
                                    (v) =>
                                        ref
                                            .read(_filterProvider.notifier)
                                            .state = ref
                                            .read(_filterProvider)
                                            .copyWith(search: v),
                                style: const TextStyle(fontSize: 13),
                                decoration: InputDecoration(
                                  hintText:
                                      'Search by name, category or barcode…',
                                  hintStyle: TextStyle(
                                    color: AppColors.textSecondary.withValues(
                                      alpha: 0.6,
                                    ),
                                    fontSize: 13,
                                  ),
                                  border: InputBorder.none,
                                  isDense: true,
                                  contentPadding: EdgeInsets.zero,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilterButton(
                      filter: filter,
                      categories: categories,
                      entries: entries,
                      onChanged:
                          (f) => ref.read(_filterProvider.notifier).state = f,
                    ),
                    const SizedBox(width: 8),
                    if (isOwnerUser) ...[
                      Tooltip(
                        message:
                            showRemoved ? 'Back to products' : 'Show removed',
                        child: IconButton(
                          onPressed:
                              () =>
                                  ref
                                      .read(_showRemovedProvider.notifier)
                                      .state = !showRemoved,
                          icon: Icon(
                            showRemoved
                                ? Icons.inventory_2_outlined
                                : Icons.delete_sweep_outlined,
                            size: 18,
                            color:
                                showRemoved
                                    ? AppColors.primary
                                    : AppColors.textSecondary,
                          ),
                          style: IconButton.styleFrom(
                            backgroundColor:
                                showRemoved
                                    ? AppColors.primary.withValues(alpha: 0.08)
                                    : AppColors.surface,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                    SortButton(
                      sort: filter.sort,
                      onChanged:
                          (s) =>
                              ref.read(_filterProvider.notifier).state = filter
                                  .copyWith(sort: s),
                    ),
                    if (filter.hasActiveFilters) ...[
                      const SizedBox(width: 8),
                      Tooltip(
                        message: 'Clear all filters',
                        child: IconButton(
                          onPressed:
                              () =>
                                  ref.read(_filterProvider.notifier).state =
                                      const InventoryFilterState(),
                          icon: const Icon(
                            Icons.filter_alt_off_outlined,
                            size: 18,
                            color: AppColors.danger,
                          ),
                          style: IconButton.styleFrom(
                            backgroundColor: AppColors.danger.withValues(
                              alpha: 0.07,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 10),

                ActiveFilterChips(
                  filter: filter,
                  onChanged:
                      (f) => ref.read(_filterProvider.notifier).state = f,
                ),

                const SizedBox(height: 8),
                // Table header only on tablet/desktop
                if (layout != InventoryLayout.phone)
                  const InventoryTableHeader(),
              ],
            ),
          ),

          // ── Low stock banner ───────────────────────────────────────
          if (lowCount > 0)
            Container(
              color: AppColors.danger.withValues(alpha: 0.06),
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
              child: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: AppColors.danger.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Icon(
                      Icons.warning_amber_rounded,
                      color: AppColors.danger,
                      size: 16,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '$lowCount item${lowCount > 1 ? 's' : ''} running low — reorder soon.',
                    style: const TextStyle(
                      color: AppColors.danger,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),

          if (inventoryState.error != null)
            Container(
              color: AppColors.danger.withValues(alpha: 0.08),
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
              child: Row(
                children: [
                  const Icon(
                    Icons.error_outline,
                    color: AppColors.danger,
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      inventoryState.error!,
                      style: const TextStyle(
                        color: AppColors.danger,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  TextButton(
                    onPressed:
                        () => ref.read(inventoryProvider.notifier).refresh(),
                    child: const Text(
                      'Retry',
                      style: TextStyle(color: AppColors.danger),
                    ),
                  ),
                ],
              ),
            ),

          // ── Results count ─────────────────────────────────────────
          if (filter.hasActiveFilters)
            Container(
              color: AppColors.primary.withValues(alpha: 0.04),
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 6),
              child: Row(
                children: [
                  Icon(
                    Icons.filter_list_rounded,
                    size: 14,
                    color: AppColors.primary.withValues(alpha: 0.7),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Showing ${filtered.length} of ${entries.length} products',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.primary.withValues(alpha: 0.7),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),

          // ── List ──────────────────────────────────────────────────
          Expanded(
            child:
                showRemoved
                    ? const _RemovedList()
                    : filtered.isEmpty
                    ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.inventory_2_outlined,
                            size: 48,
                            color: AppColors.textSecondary.withValues(
                              alpha: 0.3,
                            ),
                          ),
                          const SizedBox(height: 12),
                          Text(
                            filter.hasActiveFilters
                                ? 'No products match the current filters'
                                : 'No products found',
                            style: const TextStyle(
                              color: AppColors.textSecondary,
                              fontSize: 14,
                            ),
                          ),
                          if (filter.hasActiveFilters) ...[
                            const SizedBox(height: 8),
                            TextButton(
                              onPressed:
                                  () =>
                                      ref.read(_filterProvider.notifier).state =
                                          const InventoryFilterState(),
                              child: const Text('Clear filters'),
                            ),
                          ],
                        ],
                      ),
                    )
                    : ListView.separated(
                      itemCount: filtered.length,
                      separatorBuilder:
                          (_, _) =>
                              layout == InventoryLayout.phone
                                  ? const SizedBox.shrink()
                                  : const Divider(
                                    height: 1,
                                    indent: 24,
                                    endIndent: 24,
                                  ),
                      itemBuilder:
                          (context, index) => InventoryRow(
                            entry: filtered[index],
                            layout: layout,
                          ),
                    ),
          ),
        ],
      ),
    );
  }
}

// ── Removed products (restore) ───────────────────────────────────────────────

class _RemovedList extends ConsumerWidget {
  const _RemovedList();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final async = ref.watch(removedProductsProvider);
    return async.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error:
          (e, _) => const Center(
            child: Text(
              'Could not load removed products',
              style: TextStyle(color: AppColors.textSecondary),
            ),
          ),
      data: (list) {
        if (list.isEmpty) {
          return const Center(
            child: Text(
              'No removed products',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 14),
            ),
          );
        }
        return ListView.separated(
          itemCount: list.length,
          separatorBuilder:
              (_, _) => const Divider(height: 1, indent: 24, endIndent: 24),
          itemBuilder: (context, i) {
            final p = list[i];
            return ListTile(
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 24,
                vertical: 4,
              ),
              title: Text(
                p.name,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppColors.textPrimary,
                ),
              ),
              subtitle: Text(
                '${p.category.isEmpty ? 'Uncategorized' : p.category}'
                ' · ₱${p.price.toStringAsFixed(0)}',
                style: const TextStyle(
                  fontSize: 12,
                  color: AppColors.textSecondary,
                ),
              ),
              trailing: OutlinedButton.icon(
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  await ref
                      .read(inventoryProvider.notifier)
                      .restoreProduct(p.id);
                  messenger.showSnackBar(
                    SnackBar(
                      content: Text('"${p.name}" restored'),
                      backgroundColor: AppColors.success,
                    ),
                  );
                },
                icon: const Icon(Icons.restore_rounded, size: 16),
                label: const Text('Restore'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.primary,
                  side: const BorderSide(color: AppColors.primary),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

// ── Filter logic (pure, no widgets) ──────────────────────────────────────────

List<InventoryEntry> _applyFilters(
  List<InventoryEntry> entries,
  InventoryFilterState f,
) {
  var list =
      entries.where((e) {
        if (f.search.isNotEmpty) {
          final q = f.search.toLowerCase();
          final match =
              e.product.name.toLowerCase().contains(q) ||
              e.product.category.toLowerCase().contains(q) ||
              (e.product.barcode?.contains(q) ?? false);
          if (!match) return false;
        }

        if (f.category != null && e.product.category != f.category) {
          return false;
        }

        switch (f.stockFilter) {
          case StockFilter.out:
            if (e.stock > 0) return false;
          case StockFilter.low:
            if (!e.isLowStock || e.stock == 0) return false;
          case StockFilter.ok:
            if (e.isLowStock || e.stock == 0) return false;
          case StockFilter.all:
            break;
        }

        if (f.minPrice != null && e.product.price < f.minPrice!) return false;
        if (f.maxPrice != null && e.product.price > f.maxPrice!) return false;

        return true;
      }).toList();

  list.sort(
    (a, b) => switch (f.sort) {
      SortOrder.nameAsc => a.product.name.compareTo(b.product.name),
      SortOrder.nameDesc => b.product.name.compareTo(a.product.name),
      SortOrder.priceAsc => a.product.price.compareTo(b.product.price),
      SortOrder.priceDesc => b.product.price.compareTo(a.product.price),
      SortOrder.stockAsc => a.stock.compareTo(b.stock),
      SortOrder.stockDesc => b.stock.compareTo(a.stock),
    },
  );

  return list;
}

// ── Import button ─────────────────────────────────────────────────────────────

class _ImportButton extends ConsumerStatefulWidget {
  const _ImportButton();
  @override
  ConsumerState<_ImportButton> createState() => _ImportButtonState();
}

class _ImportButtonState extends ConsumerState<_ImportButton> {
  bool _busy = false;

  Future<void> _onPressed() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final service = ref.read(importServiceProvider);
      final preview = await service.pickAndPreview();
      if (preview == null || !mounted) return;

      await showDialog(
        context: context,
        barrierDismissible: false,
        builder:
            (_) => ImportPreviewDialog(
              preview: preview,
              onConfirm: () => _commit(preview),
            ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Import failed: $e'),
            backgroundColor: AppColors.danger,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _commit(ImportPreview preview) async {
    final service = ref.read(importServiceProvider);
    final messenger = ScaffoldMessenger.of(context);

    messenger.showSnackBar(
      const SnackBar(
        content: Text('Importing…'),
        duration: Duration(seconds: 60),
      ),
    );

    final result = await service.commit(preview);

    if (!mounted) return;
    messenger.hideCurrentSnackBar();

    if (result.success) {
      await ref.read(inventoryProvider.notifier).refresh();
      if (!mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            '✓ ${result.inserted} added, ${result.updated} updated',
          ),
          backgroundColor: AppColors.success,
        ),
      );
    } else {
      messenger.showSnackBar(
        SnackBar(
          content: Text('Import error: ${result.error}'),
          backgroundColor: AppColors.danger,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Import from CSV',
      child: IconButton(
        onPressed: _busy ? null : _onPressed,
        icon:
            _busy
                ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
                : const Icon(
                  Icons.upload_outlined,
                  size: 18,
                  color: AppColors.textSecondary,
                ),
        style: IconButton.styleFrom(
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
    );
  }
}

// ── Export button ─────────────────────────────────────────────────────────────

class _ExportButton extends ConsumerStatefulWidget {
  const _ExportButton();
  @override
  ConsumerState<_ExportButton> createState() => _ExportButtonState();
}

class _ExportButtonState extends ConsumerState<_ExportButton> {
  bool _busy = false;

  Future<void> _onPressed() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await ref.read(exportServiceProvider).exportToCsv();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Inventory exported to CSV'),
            backgroundColor: AppColors.success,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Export failed: $e'),
            backgroundColor: AppColors.danger,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportStock({required bool outOfStock}) async {
    if (_busy) return;
    setState(() => _busy = true);
    final label = outOfStock ? 'Out of stock' : 'Low stock';
    try {
      final result = await ref
          .read(exportServiceProvider)
          .exportStockReport(outOfStock: outOfStock);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              result.count == 0
                  ? '$label: no items, nothing to download'
                  : result.savedTo == null
                  ? '$label list ready (${result.count})'
                  : '$label list (${result.count}) saved: ${result.savedTo}',
            ),
            backgroundColor: AppColors.success,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Export failed: $e'),
            backgroundColor: AppColors.danger,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isRetail = ref.watch(businessTypeProvider)?.isRetail ?? false;
    if (isRetail) {
      return PopupMenuButton<String>(
        tooltip: 'Download',
        enabled: !_busy,
        icon:
            _busy
                ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
                : const Icon(
                  Icons.download_outlined,
                  size: 18,
                  color: AppColors.textSecondary,
                ),
        onSelected: (value) {
          switch (value) {
            case 'all':
              _onPressed();
            case 'low':
              _exportStock(outOfStock: false);
            case 'out':
              _exportStock(outOfStock: true);
          }
        },
        itemBuilder:
            (_) => const [
              PopupMenuItem(value: 'all', child: Text('All products')),
              PopupMenuItem(value: 'low', child: Text('Low stock list')),
              PopupMenuItem(value: 'out', child: Text('Out of stock list')),
            ],
      );
    }

    return Tooltip(
      message: 'Export to CSV',
      child: IconButton(
        onPressed: _busy ? null : _onPressed,
        icon:
            _busy
                ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
                : const Icon(
                  Icons.download_outlined,
                  size: 18,
                  color: AppColors.textSecondary,
                ),
        style: IconButton.styleFrom(
          backgroundColor: AppColors.surface,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
      ),
    );
  }
}
