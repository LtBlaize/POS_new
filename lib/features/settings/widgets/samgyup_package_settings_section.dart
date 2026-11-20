// lib/features/settings/widgets/samgyup_package_settings_section.dart
//
// Manager-only editor for Samgyup packages and the products each one
// includes. Writes go straight to Supabase (needs a connection, like the
// table settings), then a pull refreshes the local copy on this device;
// other devices pick the change up through realtime or their next pull.
// Nothing is ever deleted: removing a product or package sets is_active =
// false, and sessions already running keep their price snapshot.
//
// Source is ASCII-only on purpose (peso sign is \u20B1).

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../core/models/product.dart';
import '../../../core/models/samgyup.dart';
import '../../../core/providers/app_context_provider.dart';
import '../../../core/services/connectivity_service.dart';
import '../../../core/services/local_db_service.dart';
import '../../../core/services/samgyup_repository.dart';
import '../../../core/services/samgyup_sync_service.dart';
import '../../../core/utils/money.dart';
import '../../../shared/widgets/app_colors.dart';
import '../../auth/auth_provider.dart';

const _peso = '\u20B1';

String _money(int? cents) =>
    cents == null ? '-' : '$_peso${Money(cents).toPesosString()}';

final _packagesProvider = FutureProvider.autoDispose<List<SamgyupPackage>>((
  ref,
) async {
  ref.watch(samgyupRevisionProvider);
  final biz = ref.watch(activeBusinessIdProvider);
  if (biz == null) return const [];
  return ref.read(samgyupRepositoryProvider).getPackages(biz, activeOnly: false);
});

class SamgyupPackageSettingsSection extends ConsumerWidget {
  const SamgyupPackageSettingsSection({super.key});

  Future<void> _edit(
    BuildContext context,
    WidgetRef ref, [
    SamgyupPackage? pkg,
  ]) async {
    final saved = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _PackageEditor(existing: pkg),
    );
    if (saved == true) ref.invalidate(_packagesProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final packages = ref.watch(_packagesProvider).value;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(
              Icons.restaurant_menu_outlined,
              size: 18,
              color: AppColors.primary,
            ),
            const SizedBox(width: 8),
            const Text(
              'Samgyup packages',
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w700,
                color: AppColors.textPrimary,
              ),
            ),
            const Spacer(),
            TextButton.icon(
              onPressed: () => _edit(context, ref),
              icon: const Icon(Icons.add, size: 16),
              label: const Text('Add package'),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (packages == null)
          const Padding(
            padding: EdgeInsets.all(12),
            child: Center(child: CircularProgressIndicator()),
          )
        else if (packages.isEmpty)
          const Text(
            'No packages yet. Add one to start taking Samgyup tables.',
            style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
          )
        else
          for (final p in packages)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: AppColors.divider),
              ),
              child: ListTile(
                dense: true,
                onTap: () => _edit(context, ref, p),
                title: Text(
                  p.name,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color:
                        p.isActive
                            ? AppColors.textPrimary
                            : AppColors.textSecondary,
                  ),
                ),
                subtitle: Text(
                  'Adult ${_money(p.priceAdultCents)}  '
                  'Child ${_money(p.priceChildCents)}  '
                  'Senior ${_money(p.priceSeniorCents)}\n'
                  '${p.timeLimitMinutes} min'
                  '${p.overtimeFeeCents > 0 ? '  overtime ${_money(p.overtimeFeeCents)} per ${p.overtimeBlockMinutes} min' : ''}',
                  style: const TextStyle(fontSize: 11),
                ),
                isThreeLine: true,
                trailing:
                    p.isActive
                        ? const Icon(Icons.chevron_right)
                        : const Text(
                          'Inactive',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.textSecondary,
                          ),
                        ),
              ),
            ),
      ],
    );
  }
}

// ── Editor dialog ────────────────────────────────────────────────────────────

class _ItemDraft {
  final String productId;
  final String name;
  final TextEditingController max; // empty = unlimited
  _ItemDraft({required this.productId, required this.name, int? maxPerHead})
    : max = TextEditingController(text: maxPerHead?.toString() ?? '');
}

class _PackageEditor extends ConsumerStatefulWidget {
  final SamgyupPackage? existing;
  const _PackageEditor({this.existing});

  @override
  ConsumerState<_PackageEditor> createState() => _PackageEditorState();
}

class _PackageEditorState extends ConsumerState<_PackageEditor> {
  late final TextEditingController _name;
  late final TextEditingController _desc;
  late final TextEditingController _adult;
  late final TextEditingController _child;
  late final TextEditingController _senior;
  late final TextEditingController _limit;
  late final TextEditingController _grace;
  late final TextEditingController _otFee;
  late final TextEditingController _otBlock;
  bool _active = true;

  final _items = <_ItemDraft>[];
  List<SamgyupPackageItem> _existingItems = const [];
  List<Product> _products = const [];
  bool _loading = true;
  bool _saving = false;
  String? _error;

  String _pesos(int? cents) =>
      cents == null ? '' : Money(cents).toPesosString();

  @override
  void initState() {
    super.initState();
    final p = widget.existing;
    _name = TextEditingController(text: p?.name ?? '');
    _desc = TextEditingController(text: p?.description ?? '');
    _adult = TextEditingController(text: _pesos(p?.priceAdultCents));
    _child = TextEditingController(text: _pesos(p?.priceChildCents));
    _senior = TextEditingController(text: _pesos(p?.priceSeniorCents));
    _limit = TextEditingController(text: '${p?.timeLimitMinutes ?? 90}');
    _grace = TextEditingController(text: '${p?.graceMinutes ?? 0}');
    _otFee = TextEditingController(
      text: p == null || p.overtimeFeeCents == 0 ? '' : _pesos(p.overtimeFeeCents),
    );
    _otBlock = TextEditingController(text: '${p?.overtimeBlockMinutes ?? 30}');
    _active = p?.isActive ?? true;
    _load();
  }

  @override
  void dispose() {
    for (final c in [
      _name, _desc, _adult, _child, _senior, _limit, _grace, _otFee, _otBlock,
    ]) {
      c.dispose();
    }
    for (final i in _items) {
      i.max.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    final biz = ref.read(activeBusinessIdProvider);
    try {
      if (biz != null) {
        _products = await ref.read(localDbServiceProvider).getProducts(biz);
      }
      final p = widget.existing;
      if (p != null) {
        _existingItems = await ref
            .read(samgyupRepositoryProvider)
            .getPackageItems(p.id, activeOnly: false);
        for (final i in _existingItems.where((i) => i.isActive)) {
          _items.add(
            _ItemDraft(
              productId: i.productId,
              name: i.productName,
              maxPerHead: i.maxPerHead,
            ),
          );
        }
      }
    } catch (e) {
      _error = 'Could not load products: $e';
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _addProduct() async {
    final taken = _items.map((i) => i.productId).toSet();
    final choices = _products.where((p) => !taken.contains(p.id)).toList();
    final picked = await showDialog<Product>(
      context: context,
      builder: (_) => _ProductPicker(products: choices),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _items.add(_ItemDraft(productId: picked.id, name: picked.name));
    });
  }

  int? _centsOrNull(TextEditingController c) {
    final t = c.text.trim();
    return t.isEmpty ? null : Money.parse(t).centavos;
  }

  Future<void> _save() async {
    if (_saving) return;
    final biz = ref.read(activeBusinessIdProvider);
    if (biz == null) return;
    if (!ref.read(isOnlineProvider)) {
      setState(() => _error = 'Package changes need an internet connection.');
      return;
    }

    final String name = _name.text.trim();
    final int? adult;
    final int? child;
    final int? senior;
    final int? otFee;
    try {
      adult = _centsOrNull(_adult);
      child = _centsOrNull(_child);
      senior = _centsOrNull(_senior);
      otFee = _centsOrNull(_otFee);
    } on FormatException catch (e) {
      setState(() => _error = e.message);
      return;
    }
    final limit = int.tryParse(_limit.text.trim());
    final grace = int.tryParse(_grace.text.trim());
    final block = int.tryParse(_otBlock.text.trim());

    if (name.isEmpty) {
      setState(() => _error = 'Enter a package name.');
      return;
    }
    if (adult == null || adult < 0) {
      setState(() => _error = 'Enter the adult price.');
      return;
    }
    if (limit == null || limit <= 0) {
      setState(() => _error = 'Time limit must be at least 1 minute.');
      return;
    }
    if (grace == null || grace < 0) {
      setState(() => _error = 'Grace minutes must be 0 or more.');
      return;
    }
    if (block == null || block <= 0) {
      setState(() => _error = 'Overtime block must be at least 1 minute.');
      return;
    }

    final maxes = <String, int?>{};
    for (final i in _items) {
      final t = i.max.text.trim();
      if (t.isEmpty) {
        maxes[i.productId] = null;
        continue;
      }
      final v = int.tryParse(t);
      if (v == null || v <= 0) {
        setState(() => _error = 'Max per head for ${i.name} must be 1 or more.');
        return;
      }
      maxes[i.productId] = v;
    }

    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final client = ref.read(supabaseClientProvider);
      final id = widget.existing?.id ?? const Uuid().v4();

      await client.from('samgyup_packages').upsert({
        'id': id,
        'business_id': biz,
        'name': name,
        'description': _desc.text.trim().isEmpty ? null : _desc.text.trim(),
        'price_adult_cents': adult,
        'price_child_cents': child,
        'price_senior_cents': senior,
        'time_limit_minutes': limit,
        'grace_minutes': grace,
        'overtime_fee_cents': otFee ?? 0,
        'overtime_block_minutes': block,
        'is_active': _active,
      }, onConflict: 'id');

      // Reuse an old row for a product that was removed earlier, so the
      // (package, product) pair never gets a second row.
      final oldByProduct = {for (final i in _existingItems) i.productId: i};
      final rows = [
        for (final i in _items)
          {
            'id': oldByProduct[i.productId]?.id ?? const Uuid().v4(),
            'business_id': biz,
            'package_id': id,
            'product_id': i.productId,
            'product_name': i.name,
            'max_per_head': maxes[i.productId],
            'is_active': true,
          },
      ];
      if (rows.isNotEmpty) {
        await client
            .from('samgyup_package_items')
            .upsert(rows, onConflict: 'id');
      }
      final keep = _items.map((i) => i.productId).toSet();
      final removed = [
        for (final i in _existingItems)
          if (i.isActive && !keep.contains(i.productId)) i.id,
      ];
      if (removed.isNotEmpty) {
        await client
            .from('samgyup_package_items')
            .update({'is_active': false})
            .inFilter('id', removed);
      }

      await ref.read(samgyupSyncProvider).pull();
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = 'Could not save: $e';
        });
      }
    }
  }

  Widget _field(
    TextEditingController c,
    String label, {
    String? hint,
    bool number = false,
    int maxLines = 1,
  }) {
    return TextField(
      controller: c,
      maxLines: maxLines,
      keyboardType:
          number
              ? const TextInputType.numberWithOptions(decimal: true)
              : TextInputType.text,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        isDense: true,
        border: const OutlineInputBorder(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final editing = widget.existing != null;
    return AlertDialog(
      title: Text(editing ? 'Edit package' : 'New package'),
      content: SizedBox(
        width: 480,
        child:
            _loading
                ? const SizedBox(
                  height: 100,
                  child: Center(child: CircularProgressIndicator()),
                )
                : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _field(_name, 'Name', hint: 'e.g. Unli Pork'),
                      const SizedBox(height: 10),
                      _field(_desc, 'Description (optional)'),
                      const SizedBox(height: 14),
                      const Text(
                        'Price per guest (leave blank if not offered)',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(child: _field(_adult, 'Adult', number: true)),
                          const SizedBox(width: 8),
                          Expanded(child: _field(_child, 'Child', number: true)),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _field(_senior, 'Senior', number: true),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        'Time',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: _field(_limit, 'Limit (min)', number: true),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _field(_grace, 'Grace (min)', number: true),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: _field(
                              _otFee,
                              'Overtime fee per guest',
                              hint: 'blank = none',
                              number: true,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _field(
                              _otBlock,
                              'Per block (min)',
                              number: true,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Included products (free refills)',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: _addProduct,
                            icon: const Icon(Icons.add, size: 16),
                            label: const Text('Add'),
                          ),
                        ],
                      ),
                      if (_items.isEmpty)
                        const Text(
                          'None yet. Guests can still order these items, '
                          'but they will be charged.',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.textSecondary,
                          ),
                        ),
                      for (var i = 0; i < _items.length; i++)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Row(
                            children: [
                              Expanded(
                                child: Text(
                                  _items[i].name,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 13),
                                ),
                              ),
                              SizedBox(
                                width: 120,
                                child: _field(
                                  _items[i].max,
                                  'Max / guest',
                                  hint: 'unlimited',
                                  number: true,
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                onPressed: () {
                                  setState(() {
                                    _items.removeAt(i).max.dispose();
                                  });
                                },
                              ),
                            ],
                          ),
                        ),
                      const SizedBox(height: 8),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        title: const Text('Active'),
                        subtitle: const Text(
                          'Inactive packages cannot be chosen for new tables.',
                          style: TextStyle(fontSize: 11),
                        ),
                        value: _active,
                        onChanged: (v) => setState(() => _active = v),
                      ),
                      if (_error != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            _error!,
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppColors.danger,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: (_saving || _loading) ? null : _save,
          child:
              _saving
                  ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                  : const Text('Save'),
        ),
      ],
    );
  }
}

class _ProductPicker extends StatefulWidget {
  final List<Product> products;
  const _ProductPicker({required this.products});

  @override
  State<_ProductPicker> createState() => _ProductPickerState();
}

class _ProductPickerState extends State<_ProductPicker> {
  String _q = '';

  @override
  Widget build(BuildContext context) {
    final list =
        widget.products
            .where((p) => p.name.toLowerCase().contains(_q.toLowerCase()))
            .toList();
    return AlertDialog(
      title: const Text('Add product'),
      content: SizedBox(
        width: 400,
        height: 400,
        child: Column(
          children: [
            TextField(
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'Search',
                prefixIcon: Icon(Icons.search),
                isDense: true,
              ),
              onChanged: (v) => setState(() => _q = v),
            ),
            const SizedBox(height: 8),
            Expanded(
              child:
                  list.isEmpty
                      ? const Center(child: Text('No products found.'))
                      : ListView.builder(
                        itemCount: list.length,
                        itemBuilder:
                            (_, i) => ListTile(
                              dense: true,
                              title: Text(list[i].name),
                              onTap: () => Navigator.pop(context, list[i]),
                            ),
                      ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}