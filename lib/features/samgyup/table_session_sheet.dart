// lib/features/samgyup/table_session_sheet.dart
//
// The real Samgyup table UI. Two entry points:
//   showStartSessionSheet  free table  -> choose packages + guests -> session
//   showTableSessionSheet  busy table  -> live timer, refills, late guests,
//                                         pause/resume/extend, stop & bill
//
// All business rules stay in SamgyupService; this file only collects input
// and shows state. Source is ASCII-only on purpose (peso sign is \u20B1).

import 'package:fluxpoint/shared/table_label.dart';
import 'dart:async';


import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/product.dart';
import '../../core/models/samgyup.dart';
import '../../core/models/staff.dart';
import '../../core/providers/app_context_provider.dart';
import '../../core/providers/staff_provider.dart';
import '../../core/services/local_db_service.dart';
import '../../core/services/samgyup_repository.dart';
import '../../core/services/samgyup_service.dart';
import '../../core/utils/money.dart';
import '../../core/utils/samgyup_clock.dart';
import '../../core/utils/trusted_clock.dart';
import '../../shared/widgets/app_colors.dart';
import '../auth/manager_override_dialog.dart';

const _peso = '\u20B1';

String _money(int cents) => '$_peso${Money(cents).toPesosString()}';

String _clockText(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

String _typeLabel(GuestType t) => switch (t) {
  GuestType.adult => 'Adult',
  GuestType.child => 'Child',
  GuestType.senior => 'Senior',
};

// ── Data for the session sheet ───────────────────────────────────────────────

class _RefillOption {
  final SamgyupPackageItem item;
  final RefillAllowance allowance;
  const _RefillOption(this.item, this.allowance);
}

class _SessionData {
  final SamgyupSession session;
  final List<GuestPackage> guests;
  final List<ClockEvent> events;
  final List<_RefillOption> options;
  final SessionBillSummary bills;
  const _SessionData({
    required this.session,
    required this.guests,
    required this.events,
    required this.options,
    required this.bills,
  });
}

/// Re-queries whenever a local Samgyup write or a pull-merge bumps the
/// revision, so the sheet follows changes made on other devices too.
final _sessionDataProvider = FutureProvider.autoDispose
    .family<_SessionData?, String>((ref, sessionId) async {
      ref.watch(samgyupRevisionProvider);
      final repo = ref.read(samgyupRepositoryProvider);
      final svc = ref.read(samgyupServiceProvider);

      final session = await repo.sessionById(sessionId);
      if (session == null) return null;
      final guests =
          (await repo.guestPackages(sessionId)).where((g) => g.isActive).toList();
      final events = await repo.clockEvents(sessionId);

      final byProduct = <String, SamgyupPackageItem>{};
      for (final g in guests) {
        for (final i in await repo.getPackageItems(g.packageId)) {
          byProduct.putIfAbsent(i.productId, () => i);
        }
      }
      final options = <_RefillOption>[];
      for (final i in byProduct.values) {
        options.add(_RefillOption(i, await svc.allowance(sessionId, i.productId)));
      }
      options.sort((a, b) => a.item.productName.compareTo(b.item.productName));

      return _SessionData(
        session: session,
        guests: guests,
        events: events,
        options: options,
        bills: await svc.billSummary(session),
      );
    });

final _productsProvider = FutureProvider.autoDispose
    .family<List<Product>, String>(
      (ref, businessId) =>
          ref.read(localDbServiceProvider).getProducts(businessId),
    );

// ── Shared guest-line editor ─────────────────────────────────────────────────

class _GuestDraft {
  SamgyupPackage? package;
  GuestType type = GuestType.adult;
  int count = 1;

  int get lineCents => (package?.priceFor(type) ?? 0) * count;
}

class _GuestLineEditor extends StatelessWidget {
  final _GuestDraft draft;
  final List<SamgyupPackage> packages;
  final VoidCallback onChanged;
  final VoidCallback? onRemove;

  const _GuestLineEditor({
    required this.draft,
    required this.packages,
    required this.onChanged,
    this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final pkg = draft.package;
    final types =
        pkg == null
            ? const <GuestType>[]
            : GuestType.values.where((t) => pkg.priceFor(t) != null).toList();

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: DropdownButton<String>(
                  isExpanded: true,
                  hint: const Text('Choose package'),
                  value: pkg?.id,
                  items: [
                    for (final p in packages)
                      DropdownMenuItem(
                        value: p.id,
                        child: Text(p.name, overflow: TextOverflow.ellipsis),
                      ),
                  ],
                  onChanged: (id) {
                    if (id == null) return;
                    final p = packages.firstWhere((x) => x.id == id);
                    draft.package = p;
                    if (p.priceFor(draft.type) == null) {
                      draft.type = GuestType.values.firstWhere(
                        (t) => p.priceFor(t) != null,
                        orElse: () => GuestType.adult,
                      );
                    }
                    onChanged();
                  },
                ),
              ),
              if (onRemove != null)
                IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: onRemove,
                ),
            ],
          ),
          if (pkg != null) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final t in types)
                  ChoiceChip(
                    label: Text('${_typeLabel(t)}  ${_money(pkg.priceFor(t)!)}'),
                    selected: draft.type == t,
                    onSelected: (_) {
                      draft.type = t;
                      onChanged();
                    },
                  ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          Row(
            children: [
              const Text(
                'Guests',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.remove_circle_outline),
                onPressed:
                    draft.count > 1
                        ? () {
                          draft.count--;
                          onChanged();
                        }
                        : null,
              ),
              SizedBox(
                width: 32,
                child: Text(
                  '${draft.count}',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.add_circle_outline),
                onPressed: () {
                  draft.count++;
                  onChanged();
                },
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _InlineMessage extends StatelessWidget {
  final String text;
  final bool error;
  const _InlineMessage(this.text, {required this.error});

  @override
  Widget build(BuildContext context) {
    final c = error ? AppColors.danger : AppColors.success;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: c.withValues(alpha: 0.4)),
      ),
      child: Text(text, style: TextStyle(fontSize: 12, color: c)),
    );
  }
}

// ── Start a session ──────────────────────────────────────────────────────────

/// Returns the started session, or null if cancelled.
Future<SamgyupSession?> showStartSessionSheet(
  BuildContext context,
  String tableName,
) {
  return showModalBottomSheet<SamgyupSession>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 640),
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => _StartSessionSheet(tableName: tableName),
  );
}

class _StartSessionSheet extends ConsumerStatefulWidget {
  final String tableName;
  const _StartSessionSheet({required this.tableName});

  @override
  ConsumerState<_StartSessionSheet> createState() => _StartSessionSheetState();
}

class _StartSessionSheetState extends ConsumerState<_StartSessionSheet> {
  List<SamgyupPackage>? _packages;
  final _drafts = <_GuestDraft>[_GuestDraft()];
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final biz = ref.read(activeBusinessIdProvider);
    final list =
        biz == null
            ? <SamgyupPackage>[]
            : await ref.read(samgyupRepositoryProvider).getPackages(biz);
    if (!mounted) return;
    setState(() {
      _packages = list;
      if (list.length == 1) _drafts.first.package = list.first;
    });
  }

  int get _total => _drafts.fold(0, (s, d) => s + d.lineCents);
  int get _heads => _drafts.fold(0, (s, d) => s + d.count);

  Future<void> _start() async {
    if (_drafts.any((d) => d.package == null)) {
      setState(() => _error = 'Choose a package for every guest group.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final session = await ref
          .read(samgyupServiceProvider)
          .startSession(
            tableName: widget.tableName,
            guests: [
              for (final d in _drafts)
                GuestSelection(
                  package: d.package!,
                  type: d.type,
                  headCount: d.count,
                ),
            ],
          );
      if (mounted) Navigator.pop(context, session);
    } on SamgyupException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final packages = _packages;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        16,
        16,
        16 + MediaQuery.of(context).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Start ${tableLabel(widget.tableName)}',
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 12),
            if (packages == null)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (packages.isEmpty)
              const _InlineMessage(
                'No packages yet. A manager can add them in Settings, '
                'Samgyup packages.',
                error: true,
              )
            else ...[
              for (var i = 0; i < _drafts.length; i++)
                _GuestLineEditor(
                  draft: _drafts[i],
                  packages: packages,
                  onChanged: () => setState(() {}),
                  onRemove:
                      _drafts.length > 1
                          ? () => setState(() => _drafts.removeAt(i))
                          : null,
                ),
              TextButton.icon(
                onPressed: () => setState(() => _drafts.add(_GuestDraft())),
                icon: const Icon(Icons.add, size: 18),
                label: const Text('Another package'),
              ),
              const Divider(height: 24),
              Row(
                children: [
                  Text(
                    '$_heads guest${_heads == 1 ? '' : 's'}',
                    style: const TextStyle(color: AppColors.textSecondary),
                  ),
                  const Spacer(),
                  Text(
                    _money(_total),
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (_error != null) _InlineMessage(_error!, error: true),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  onPressed: _busy ? null : _start,
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.primary,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  child:
                      _busy
                          ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                          : const Text('Start timer and open bill'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ── Busy table: live session ─────────────────────────────────────────────────

/// Returns 'pay' or 'add' when the caller should continue into the normal
/// payment / add-items flow, otherwise null.
Future<String?> showTableSessionSheet(
  BuildContext context, {
  required SamgyupSession session,
  required String tableName,
}) {
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 640),
    backgroundColor: Colors.white,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
    ),
    builder: (_) => _TableSessionSheet(
      sessionId: session.id,
      tableName: tableName,
    ),
  );
}

class _TableSessionSheet extends ConsumerStatefulWidget {
  final String sessionId;
  final String tableName;
  const _TableSessionSheet({required this.sessionId, required this.tableName});

  @override
  ConsumerState<_TableSessionSheet> createState() => _TableSessionSheetState();
}

class _TableSessionSheetState extends ConsumerState<_TableSessionSheet> {
  Timer? _tick;
  bool _busy = false;
  String? _msg;
  bool _msgIsError = false;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  SamgyupService get _svc => ref.read(samgyupServiceProvider);

  /// Runs [job]; its return value is shown as a success message.
  Future<void> _run(Future<String?> Function() job) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _msg = null;
    });
    try {
      final ok = await job();
      if (mounted) {
        setState(() {
          _msg = ok;
          _msgIsError = false;
        });
      }
    } on SamgyupException catch (e) {
      if (mounted) {
        setState(() {
          _msg = e.message;
          _msgIsError = true;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _msg = '$e';
          _msgIsError = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _extend() async {
    final minutes = await showDialog<int>(
      context: context,
      builder:
          (ctx) => SimpleDialog(
            title: const Text('Extend time'),
            children: [
              for (final m in const [15, 30, 45, 60])
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(ctx, m),
                  child: Text('+ $m minutes'),
                ),
            ],
          ),
    );
    if (minutes == null || !mounted) return;
    await _run(() async {
      await _svc.extend(widget.sessionId, minutes);
      return 'Added $minutes minutes.';
    });
  }

  Future<void> _addGuests() async {
    final added = await showDialog<bool>(
      context: context,
      builder: (_) => _AddGuestsDialog(sessionId: widget.sessionId),
    );
    if (added == true && mounted) {
      setState(() {
        _msg = 'Guests added to the bill.';
        _msgIsError = false;
      });
    }
  }

  Future<StaffMember?> _approver() async {
    final staff = ref.read(activeStaffProvider);
    if (staff != null &&
        (staff.role == StaffRole.owner || staff.role == StaffRole.manager)) {
      return staff;
    }
    return requireManagerOverride(
      context: context,
      ref: ref,
      action: 'Waive Samgyup overtime',
    );
  }

  Future<void> _stopAndBill(_SessionData d) async {
    final clock = computeClock(d.events, TrustedClock.now().toUtc());
    final overtime = sessionOvertimeCents(d.guests, clock);

    var waive = false;
    StaffMember? approver;

    final choice = await showDialog<String>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: Text(overtime > 0 ? 'Overtime ${_money(overtime)}' : 'Stop timer?'),
            content: Text(
              overtime > 0
                  ? 'The table is past its time. Charge the overtime, or '
                      'waive it with a manager.'
                  : 'This stops the timer and closes the time part of the '
                      'bill. You can then take payment.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              if (overtime > 0)
                TextButton(
                  onPressed: () => Navigator.pop(ctx, 'waive'),
                  child: const Text('Waive (manager)'),
                ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, 'charge'),
                child: Text(overtime > 0 ? 'Charge overtime' : 'Stop & bill'),
              ),
            ],
          ),
    );
    if (choice == null || !mounted) return;

    if (choice == 'waive') {
      approver = await _approver();
      if (approver == null || !mounted) return;
      waive = true;
    }

    await _run(() async {
      final r = await _svc.stopAndBill(
        widget.sessionId,
        waiveOvertime: waive,
        waiveReason: waive ? 'Waived by ${approver!.name}' : null,
        authorisedBy: approver,
      );
      if (r.overtimeCents == 0) return 'Timer stopped. No overtime.';
      return r.waived
          ? 'Timer stopped. Overtime ${_money(r.overtimeCents)} waived.'
          : 'Timer stopped. Overtime ${_money(r.overtimeCents)} added.';
    });
  }

  /// Nothing is owed and the timer is stopped: close the session, free the table.
  Future<void> _endDining() async {
    final ok = await showDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: const Text('End dining?'),
            content: const Text(
              'Everything is paid. This closes the session and frees the table.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('End dining'),
              ),
            ],
          ),
    );
    if (ok != true || !mounted) return;
    await _run(() async {
      await _svc.endDining(widget.sessionId);
      return 'Dining ended. Table is free.';
    });
  }

  final Map<String, int> _basket = {}; // productId -> quantity

  void _addToBasket(_RefillOption o, int qty) {
    setState(() {
      _basket[o.item.productId] = (_basket[o.item.productId] ?? 0) + qty;
    });
  }

  Future<void> _sendBasket(List<Product> products) => _run(() async {
    final lines = <RefillLine>[];
    for (final e in _basket.entries) {
      final p = products.where((x) => x.id == e.key).firstOrNull;
      if (p == null) {
        throw const SamgyupException('A product is not in the local menu.');
      }
      lines.add(RefillLine(product: p, quantity: e.value));
    }
    await _svc.refillBatch(sessionId: widget.sessionId, lines: lines);
    final n = lines.fold<int>(0, (s, l) => s + l.quantity);
    if (mounted) setState(() => _basket.clear());
    return 'Sent $n item(s) to the kitchen as one round';
  });

  @override
  Widget build(BuildContext context) {
    final async = ref.watch(_sessionDataProvider(widget.sessionId));
    final d = async.value;

    if (d == null) {
      return SizedBox(
        height: 220,
        child: Center(
          child:
              async.isLoading
                  ? const CircularProgressIndicator()
                  : const Text('Session not found on this device.'),
        ),
      );
    }

    final products =
        ref.watch(_productsProvider(d.session.businessId)).value ??
        const <Product>[];
    final clock = computeClock(d.events, TrustedClock.now().toUtc());
    final open = d.session.isOpen;

    final String status;
    final Color statusColor;
    if (!open) {
      status = 'Closed';
      statusColor = AppColors.textSecondary;
    } else if (clock.stopped) {
      status = 'Stopped';
      statusColor = AppColors.danger;
    } else if (clock.paused) {
      status = 'Paused';
      statusColor = AppColors.warning;
    } else if (clock.running) {
      status = 'Running';
      statusColor = AppColors.success;
    } else {
      status = 'Not started';
      statusColor = AppColors.textSecondary;
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  tableLabel(widget.tableName),
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: statusColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Text(
                  status,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: statusColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            d.session.staffName == null
                ? 'Started by staff'
                : 'Started by ${d.session.staffName}',
            style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
          ),
          const SizedBox(height: 14),

          // Elapsed time
          Center(
            child: Column(
              children: [
                Text(
                  _clockText(clock.active),
                  style: const TextStyle(
                    fontSize: 44,
                    fontWeight: FontWeight.w800,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
                const Text(
                  'time used',
                  style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
                if (clock.extensionMinutes > 0)
                  Text(
                    '+${clock.extensionMinutes} min extended',
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppColors.info,
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 12),

          // One row per guest package
          for (final g in d.guests) _GuestRow(guest: g, clock: clock),

          const SizedBox(height: 12),
          if (_msg != null) _InlineMessage(_msg!, error: _msgIsError),

          if (!open)
            const _InlineMessage(
              'This session is closed. Payment was taken or the order was voided.',
              error: false,
            )
          else ...[
            // Actions
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (!clock.stopped) ...[
                  if (clock.running)
                    OutlinedButton.icon(
                      onPressed:
                          _busy
                              ? null
                              : () => _run(() async {
                                await _svc.pause(widget.sessionId);
                                return 'Timer paused.';
                              }),
                      icon: const Icon(Icons.pause, size: 18),
                      label: const Text('Pause'),
                    ),
                  if (clock.paused)
                    OutlinedButton.icon(
                      onPressed:
                          _busy
                              ? null
                              : () => _run(() async {
                                await _svc.resume(widget.sessionId);
                                return 'Timer resumed.';
                              }),
                      icon: const Icon(Icons.play_arrow, size: 18),
                      label: const Text('Resume'),
                    ),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _extend,
                    icon: const Icon(Icons.more_time, size: 18),
                    label: const Text('Extend'),
                  ),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _addGuests,
                    icon: const Icon(Icons.person_add_alt, size: 18),
                    label: const Text('Add guests'),
                  ),
                ],
                OutlinedButton.icon(
                  onPressed:
                      _busy ? null : () => Navigator.pop(context, 'add'),
                  icon: const Icon(Icons.add_shopping_cart, size: 18),
                  label: const Text('Add items'),
                ),
              ],
            ),
            const SizedBox(height: 12),

            if (d.bills.paidCents > 0)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  'Paid so far ${_money(d.bills.paidCents)}'
                  '${d.bills.dueCents > 0 ? ' · Still to pay ${_money(d.bills.dueCents)}' : ''}',
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w700,
                    color: AppColors.textSecondary,
                  ),
                ),
              ),

            if (!clock.stopped) ...[
              // Prepayment: pay what is on the bill now, keep the table and
              // the timer running. Refills and add-ons go on a new bill.
              if (d.bills.dueCents > 0) ...[
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed:
                        _busy ? null : () => Navigator.pop(context, 'pay'),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppColors.success,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                    ),
                    icon: const Icon(Icons.payments_outlined),
                    label: Text(
                      'Pay now, keep dining (${_money(d.bills.dueCents)})',
                    ),
                  ),
                ),
                const SizedBox(height: 8),
              ],
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _busy ? null : () => _stopAndBill(d),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.danger,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  icon: const Icon(Icons.stop_circle_outlined),
                  label: const Text('Stop & bill'),
                ),
              ),
            ] else if (d.bills.dueCents > 0)
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _busy ? null : () => Navigator.pop(context, 'pay'),
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.success,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  icon: const Icon(Icons.payments_outlined),
                  label: Text('Take payment (${_money(d.bills.dueCents)})'),
                ),
              )
            else
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: _busy ? null : _endDining,
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.success,
                    padding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                  icon: const Icon(Icons.event_available_outlined),
                  label: const Text('End dining & free table'),
                ),
              ),

            // Refills
            if (!clock.stopped && d.options.isNotEmpty) ...[
              const SizedBox(height: 18),
              const Text(
                'Refills (included in the package)',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              if (_basket.isNotEmpty)
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: AppColors.divider),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'To send to kitchen',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      for (final e in _basket.entries)
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                '${e.value} x ${d.options.where((o) => o.item.productId == e.key).firstOrNull?.item.productName ?? 'Item'}',
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Remove',
                              icon: const Icon(Icons.close, size: 18),
                              onPressed: _busy
                                  ? null
                                  : () => setState(() => _basket.remove(e.key)),
                            ),
                          ],
                        ),
                      Row(
                        children: [
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => setState(_basket.clear),
                            child: const Text('Clear'),
                          ),
                          const Spacer(),
                          FilledButton.icon(
                            onPressed: _busy ? null : () => _sendBasket(products),
                            icon: const Icon(Icons.send, size: 16),
                            label: const Text('Send to kitchen'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              for (final o in d.options)
                _RefillTile(
                  option: o,
                  busy: _busy,
                  inBasket: _basket[o.item.productId] ?? 0,
                  onRefill: (qty) => _addToBasket(o, qty),
                ),
            ],
          ],
        ],
      ),
    );
  }
}

class _GuestRow extends StatelessWidget {
  final GuestPackage guest;
  final ClockState clock;
  const _GuestRow({required this.guest, required this.clock});

  @override
  Widget build(BuildContext context) {
    final left = remainingFor(guest, clock);
    final blocks = overtimeBlocks(guest, clock);
    final over = left == Duration.zero && clock.startedAt != null && blocks > 0;
    final overCents = overtimeCentsFor(guest, clock);

    return Container(
      margin: const EdgeInsets.only(bottom: 6),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: over ? AppColors.danger.withValues(alpha: 0.08) : AppColors.surface,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: over ? AppColors.danger.withValues(alpha: 0.4) : AppColors.divider,
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${guest.headCount} x ${guest.packageName}',
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  '${_typeLabel(guest.guestType)}  ${_money(guest.lineCents)}',
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppColors.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          if (clock.startedAt != null)
            Text(
              over
                  ? 'Overtime ${_money(overCents)}'
                  : '${_clockText(left)} left',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w800,
                color: over ? AppColors.danger : AppColors.textPrimary,
              ),
            ),
        ],
      ),
    );
  }
}

class _RefillTile extends StatefulWidget {
  final _RefillOption option;
  final bool busy;
  final int inBasket;
  final void Function(int qty) onRefill;
  const _RefillTile({
    required this.option,
    required this.busy,
    required this.inBasket,
    required this.onRefill,
  });

  @override
  State<_RefillTile> createState() => _RefillTileState();
}

class _RefillTileState extends State<_RefillTile> {
  int _qty = 1;

  @override
  Widget build(BuildContext context) {
    final a = widget.option.allowance;
    final rawRemaining = a.remaining; // null = unlimited
    final remaining = rawRemaining == null ? null : rawRemaining - widget.inBasket;
    final exhausted = remaining != null && remaining <= 0;
    final maxQty = remaining == null ? 99 : (remaining < 1 ? 1 : remaining);
    final qty = _qty.clamp(1, maxQty);
    final String sub =
        a.unlimited
            ? 'Unlimited  (${a.used} served)'
            : '${a.used} of ${a.allowed} used';
    final canAct = !(widget.busy || exhausted);

    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(
        widget.option.item.productName,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
      subtitle: Text(
        exhausted ? 'Limit reached' : sub,
        style: TextStyle(
          fontSize: 11,
          color: exhausted ? AppColors.danger : AppColors.textSecondary,
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Less',
            icon: const Icon(Icons.remove_circle_outline),
            onPressed: canAct && qty > 1
                ? () => setState(() => _qty = qty - 1)
                : null,
          ),
          SizedBox(
            width: 28,
            child: Text(
              '$qty',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
            ),
          ),
          IconButton(
            tooltip: 'More',
            icon: const Icon(Icons.add_circle_outline),
            onPressed: canAct && qty < maxQty
                ? () => setState(() => _qty = qty + 1)
                : null,
          ),
          TextButton(
            onPressed: canAct && qty + 5 <= maxQty
                ? () => setState(() => _qty = qty + 5)
                : null,
            child: const Text('+5'),
          ),
          const SizedBox(width: 4),
          FilledButton(
            onPressed: canAct
                ? () {
                    widget.onRefill(qty);
                    setState(() => _qty = 1);
                  }
                : null,
            child: const Text('Add'),
          ),
        ],
      ),
    );
  }
}

// ── Late arrivals ────────────────────────────────────────────────────────────

class _AddGuestsDialog extends ConsumerStatefulWidget {
  final String sessionId;
  const _AddGuestsDialog({required this.sessionId});

  @override
  ConsumerState<_AddGuestsDialog> createState() => _AddGuestsDialogState();
}

class _AddGuestsDialogState extends ConsumerState<_AddGuestsDialog> {
  List<SamgyupPackage>? _packages;
  final _draft = _GuestDraft();
  bool _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final biz = ref.read(activeBusinessIdProvider);
    final list =
        biz == null
            ? <SamgyupPackage>[]
            : await ref.read(samgyupRepositoryProvider).getPackages(biz);
    // Default to the package this table is already on: the active guest
    // package with the most heads (ties: the one listed last, i.e. latest).
    SamgyupPackage? current;
    try {
      final gps = await ref
          .read(samgyupRepositoryProvider)
          .guestPackages(widget.sessionId);
      GuestPackage? best;
      for (final g in gps.where((g) => g.isActive)) {
        if (best == null || g.headCount >= best.headCount) best = g;
      }
      if (best != null) {
        current = list.where((p) => p.id == best!.packageId).firstOrNull;
      }
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _packages = list;
      if (current != null) {
        _draft.package = current;
      } else if (list.length == 1) {
        _draft.package = list.first;
      }
    });
  }

  Future<void> _add() async {
    final p = _draft.package;
    if (p == null) {
      setState(() => _error = 'Choose a package.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref
          .read(samgyupServiceProvider)
          .addGuestPackage(
            sessionId: widget.sessionId,
            package: p,
            type: _draft.type,
            headCount: _draft.count,
          );
      if (mounted) Navigator.pop(context, true);
    } on SamgyupException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final packages = _packages;
    return AlertDialog(
      title: const Text('Add guests'),
      content: SizedBox(
        width: 420,
        child:
            packages == null
                ? const SizedBox(
                  height: 80,
                  child: Center(child: CircularProgressIndicator()),
                )
                : packages.isEmpty
                ? const Text('No packages set up yet.')
                : SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _GuestLineEditor(
                        draft: _draft,
                        packages: packages,
                        onChanged: () => setState(() {}),
                      ),
                      if (_draft.package != null)
                        Align(
                          alignment: Alignment.centerRight,
                          child: Text(
                            _money(_draft.lineCents),
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      if (_error != null) ...[
                        const SizedBox(height: 8),
                        _InlineMessage(_error!, error: true),
                      ],
                    ],
                  ),
                ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: (_busy || packages == null || packages.isEmpty) ? null : _add,
          child: const Text('Add to bill'),
        ),
      ],
    );
  }
}
