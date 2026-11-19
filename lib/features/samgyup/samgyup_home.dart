//lib/features/samgyup/samgyup_home.dart
import 'package:flutter/material.dart';
import '../tables/floor_plan_view.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models/samgyup.dart';
import '../../core/providers/app_context_provider.dart';
import '../../core/services/local_db_service.dart';
import '../../core/services/samgyup_repository.dart';
import '../../core/services/samgyup_service.dart';
import '../tables/table_provider.dart';
import '../../core/services/samgyup_sync_service.dart';

/// TEMPORARY test bar. Delete when the real Samgyup UI exists.
class SamgyupDevBar extends ConsumerWidget {
  const SamgyupDevBar({super.key});

  static bool _busy = false;

  Future<void> _run(BuildContext c, Future<String> Function() job) async {
    if (_busy) return;
    _busy = true;
    final m = ScaffoldMessenger.of(c);
    try {
      m.showSnackBar(SnackBar(content: Text(await job())));
    } catch (e) {
      m.showSnackBar(SnackBar(content: Text('$e'), backgroundColor: Colors.red));
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final svc = ref.read(samgyupServiceProvider);
    final repo = ref.read(samgyupRepositoryProvider);

    Future<SamgyupSession> openSession() async {
      final t = ref.read(tableProvider);
      final id = t.selectedTableName == null
          ? null
          : t.uuidForTable(t.selectedTableName!);
      final bySel = id == null ? null : await repo.openSessionForTable(id);
      if (bySel != null) return bySel;
      final all = await repo.openSessions(ref.read(activeBusinessIdProvider)!);
      if (all.isEmpty) {
        throw const SamgyupException('No open session.');
      }
      return all.last; // newest open session
    }

    return Wrap(spacing: 8, children: [
      ElevatedButton(
        onPressed: () => _run(context, () async {
          final table = ref.read(tableProvider).selectedTableName;
          if (table == null) throw const SamgyupException('Select a table first.');
          final biz = ref.read(activeBusinessIdProvider)!;
          final pkgs = await repo.getPackages(biz);
          if (pkgs.isEmpty) throw const SamgyupException('No packages in local DB.');
          await svc.startSession(
            tableName: table,
            guests: [GuestSelection(package: pkgs.first, type: GuestType.adult, headCount: 2)],
          );
          return 'Started at $table (2 adults)';
        }),
        child: const Text('Start 2 adults'),
      ),
      ElevatedButton(
        onPressed: () => _run(context, () async {
          final s = await openSession();
          final guests = await repo.guestPackages(s.id);
          final items = await repo.getPackageItems(guests.first.packageId);
          if (items.isEmpty) throw const SamgyupException('Package has no items.');
          final products = await ref.read(localDbServiceProvider).getProducts(s.businessId);
          final p = products.firstWhere((x) => x.id == items.first.productId);
          await svc.refill(sessionId: s.id, product: p);
          return 'Refilled 1 x ${p.name}';
        }),
        child: const Text('Refill 1'),
      ),
      ElevatedButton(
        onPressed: () => _run(context, () async {
          final s = await openSession();
          final r = await svc.stopAndBill(s.id);
          return 'Stopped. Overtime cents: ${r.overtimeCents}';
        }),
        child: const Text('Stop & bill'),
      ),
    ]);
  }
}

class SamgyupHome extends ConsumerStatefulWidget {
  final Widget quickSale;
  const SamgyupHome({super.key, required this.quickSale});

  @override
  ConsumerState<SamgyupHome> createState() => _SamgyupHomeState();
}

class _SamgyupHomeState extends ConsumerState<SamgyupHome> {
  bool _quick = false;

  @override
  Widget build(BuildContext context) {
    ref.watch(samgyupSyncProvider); // starts pull + realtime
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Row(
            children: [
              Text(
                _quick ? 'Quick sale' : 'Tables',
                style: const TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const Spacer(),
              OutlinedButton.icon(
                onPressed: () => setState(() => _quick = !_quick),
                icon: Icon(
                  _quick ? Icons.table_restaurant : Icons.shopping_bag_outlined,
                  size: 16,
                ),
                label: Text(_quick ? 'Back to tables' : 'Quick sale'),
              ),
            ],
          ),
        ),
        if (!_quick) const Padding(padding: EdgeInsets.all(8), child: SamgyupDevBar()),        
        Expanded(child: _quick ? widget.quickSale : const FloorPlanView()),
      ],
    );
  }
}