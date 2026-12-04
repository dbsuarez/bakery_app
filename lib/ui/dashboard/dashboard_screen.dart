import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../analytics/batch_calculations.dart';
import '../../analytics/dashboard_analytics.dart';
import '../../app_state.dart';
import '../../build_info.dart';
import '../../celebration/celebration_controller.dart';
import '../../models/batch.dart';
import '../../models/customer.dart';
import '../../models/product_reservation.dart';
import '../../models/sale.dart';
import '../../repository/bakery_repository.dart';
import '../../utils/app_date_format.dart';
import '../../utils/guarded_action.dart';
import '../../utils/money.dart';
import '../../utils/segment_label.dart';
import '../batch_add_transactions/batch_add_transactions_screen.dart';
import '../batches/batch_detail_screen.dart';
import '../batches/batch_form_screen.dart';
import '../batches/batches_list_screen.dart';
import '../batches/reservations_screen.dart';
import '../customers/customer_ledger_screen.dart';
import '../expenses/expenses_screen.dart';
import '../single_sale/single_sale_screen.dart';
import '../widgets/product_avatar.dart';
import 'personal_activity_screen.dart';
import 'end_of_day_screen.dart';
import 'recent_activity_screen.dart';

final _currency = NumberFormat.currency(symbol: '₱', decimalDigits: 2);

/// Single-letter weekday abbreviation, except Thursday ("Th") and Sunday
/// ("Su") - both would otherwise collide with Tuesday ("T") and Saturday
/// ("S") respectively.
String _dayLetter(DateTime day) {
  const letters = ['M', 'T', 'W', 'Th', 'F', 'S', 'Su'];
  return letters[day.weekday - 1];
}

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  static const _kCelebratedDayKey = 'celebrated_best_day_revenue';
  static const _kCelebratedWeekKey = 'celebrated_best_week_revenue';
  _MoneyFilter _moneyFilter = _MoneyFilter.baking;

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();
    final data = computeDashboard(
      products: appState.products,
      customers: appState.customers,
      batches: appState.batches,
      sales: appState.sales,
      salePayments: appState.salePayments,
      cashAdvances: appState.cashAdvances,
      cashAdvancePayments: appState.cashAdvancePayments,
      expenses: appState.expenses,
    );

    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _checkPersonalBest(data),
    );

    return Scaffold(
      appBar: AppBar(
        title: Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            const Text('Dashboard'),
            const Spacer(),
            Text(
              'build: $buildTime',
              style: Theme.of(context).textTheme.labelSmall,
            ),
          ],
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _QuickActions(),
          _OpenReservations(appState: appState),
          _FavoritesInStock(appState: appState),
          const SizedBox(height: 16),
          _SectionTitle('Money'),
          _MoneyCards(
            data: data,
            filter: _moneyFilter,
            onFilterChanged: (f) => setState(() => _moneyFilter = f),
          ),
          const SizedBox(height: 16),
          _SectionTitle('Revenue trend'),
          _TrendChart(data: data, moneyFilter: _moneyFilter),
          const SizedBox(height: 16),
          _ResponsiveSections(data: data),
          if (data.personalUnsoldValue > 0 ||
              data.personalActiveBatches.isNotEmpty ||
              data.personalUnsoldWatchlist.isNotEmpty) ...[
            const SizedBox(height: 24),
            const Divider(),
            const SizedBox(height: 8),
            _PersonalGroup(data: data),
          ],
        ],
      ),
    );
  }

  // Meaningful confetti (spec section 12): a new personal-best revenue day
  // or week. Persisted via SharedPreferences so it only fires once per new
  // record, not on every 10-second dashboard refresh.
  Future<void> _checkPersonalBest(DashboardData data) async {
    final prefs = await SharedPreferences.getInstance();
    final celebratedDay =
        prefs.getDouble(_kCelebratedDayKey) ?? data.bestPriorDayRevenue;
    final celebratedWeek =
        prefs.getDouble(_kCelebratedWeekKey) ?? data.bestPriorWeekRevenue;

    var shouldCelebrate = false;
    if (data.todayRevenue > 0 &&
        data.todayRevenue > data.bestPriorDayRevenue &&
        data.todayRevenue > celebratedDay) {
      await prefs.setDouble(_kCelebratedDayKey, data.todayRevenue);
      shouldCelebrate = true;
    }
    if (data.thisWeekRevenue > 0 &&
        data.thisWeekRevenue > data.bestPriorWeekRevenue &&
        data.thisWeekRevenue > celebratedWeek) {
      await prefs.setDouble(_kCelebratedWeekKey, data.thisWeekRevenue);
      shouldCelebrate = true;
    }
    if (shouldCelebrate && mounted) {
      context.read<CelebrationController>().celebrate();
    }
  }
}

/// One row in [_OpenReservations]: either a ticked sale reservation or a
/// public-page lead, normalised so they can be sorted together by age.
class _OpenReservation {
  final String title;
  final String subtitle;
  final DateTime since;
  final bool isLead;
  final VoidCallback onTap;
  const _OpenReservation({
    required this.title,
    required this.subtitle,
    required this.since,
    required this.isLead,
    required this.onTap,
  });
}

/// Reminder card for reservations that haven't been fulfilled yet, so they
/// can't be forgotten. Sale reservations stay here until "Reservation" is
/// unticked on the transaction; leads stay until marked fulfilled/cancelled.
class _OpenReservations extends StatelessWidget {
  final AppState appState;
  const _OpenReservations({required this.appState});

  static const _maxShown = 6;

  @override
  Widget build(BuildContext context) {
    final items = <_OpenReservation>[];

    for (final sale in appState.sales) {
      if (!sale.isReservation ||
          sale.isDeleted ||
          sale.saleType != SaleType.customerSale) {
        continue;
      }
      final batch = appState.batchById(sale.batchId);
      // A locked batch can't be edited, so its reservation could never be
      // cleared - don't nag about it.
      if (batch == null || batch.locked) continue;
      final product = appState.productById(batch.productId);
      items.add(
        _OpenReservation(
          title:
              appState.customerById(sale.customerId)?.name ??
              'Unknown customer',
          subtitle:
              '${sale.quantity} x ${product?.title ?? 'Batch'} · '
              'batch ${appDateFormat.format(batch.batchDate)}',
          since: sale.saleDate,
          isLead: false,
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => BatchDetailScreen(
                batchId: sale.batchId,
                highlightSaleId: sale.id,
              ),
            ),
          ),
        ),
      );
    }

    for (final r in appState.productReservations) {
      if (r.isDeleted ||
          (r.status != ReservationStatus.pending &&
              r.status != ReservationStatus.contacted)) {
        continue;
      }
      items.add(
        _OpenReservation(
          title: r.customerName,
          subtitle:
              '${r.quantity} x ${r.productTitle} · request'
              '${r.status == ReservationStatus.contacted ? ' (contacted)' : ''}',
          since: r.createdAt,
          isLead: true,
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => ReservationsScreen(highlightId: r.id),
            ),
          ),
        ),
      );
    }

    if (items.isEmpty) return const SizedBox.shrink();
    items.sort((a, b) => a.since.compareTo(b.since));
    final today = DateTime.now();
    final scheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Card(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                child: Row(
                  children: [
                    const Icon(Icons.bookmark_outline),
                    const SizedBox(width: 8),
                    Text(
                      'Open reservations (${items.length})',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                  ],
                ),
              ),
              for (final item in items.take(_maxShown))
                Builder(
                  builder: (context) {
                    final days = DateTime(today.year, today.month, today.day)
                        .difference(
                          DateTime(
                            item.since.year,
                            item.since.month,
                            item.since.day,
                          ),
                        )
                        .inDays;
                    final color = days >= 7
                        ? scheme.error
                        : (days >= 3 ? Colors.orange.shade800 : null);
                    return ListTile(
                      dense: true,
                      leading: Icon(
                        item.isLead ? Icons.hourglass_empty : Icons.bookmark,
                        color: color ?? scheme.primary,
                      ),
                      title: Text(item.title),
                      subtitle: Text(item.subtitle),
                      trailing: Text(
                        days <= 0 ? 'today' : '${days}d',
                        style: TextStyle(
                          color: color,
                          fontWeight: color == null ? null : FontWeight.bold,
                        ),
                      ),
                      onTap: item.onTap,
                    );
                  },
                ),
              if (items.length > _maxShown)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                  child: Text(
                    '+ ${items.length - _maxShown} more (oldest shown first)',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  final String title;
  const _SectionTitle(this.title);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(title, style: Theme.of(context).textTheme.titleLarge),
    );
  }
}

/// Lays the Customers/Products/Operations sections out in multiple columns
/// on wide screens (tablet/desktop) instead of one long vertical stack.
class _ResponsiveSections extends StatelessWidget {
  final DashboardData data;
  const _ResponsiveSections({required this.data});

  @override
  Widget build(BuildContext context) {
    final sections = [
      _Section('Customers', _CustomerCards(data: data)),
      _Section('Products', _ProductCards(data: data)),
      _Section('Operations', _OperationsCards(data: data)),
    ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final columns = width >= 1100 ? 3 : (width >= 700 ? 2 : 1);
        if (columns == 1) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final section in sections) ...[
                _SectionTitle(section.title),
                section.child,
                const SizedBox(height: 16),
              ],
            ],
          );
        }
        const spacing = 16.0;
        final columnWidth = (width - spacing * (columns - 1)) / columns;
        return Wrap(
          spacing: spacing,
          runSpacing: 16,
          children: [
            for (final section in sections)
              SizedBox(
                width: columnWidth,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [_SectionTitle(section.title), section.child],
                ),
              ),
          ],
        );
      },
    );
  }
}

class _Section {
  final String title;
  final Widget child;
  const _Section(this.title, this.child);
}

class _QuickActions extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final actions = [
      _HomeAction(
        label: 'New sale',
        icon: Icons.point_of_sale_outlined,
        prominent: true,
        onTap: () => _open(context, const SingleSaleScreen()),
      ),
      _HomeAction(
        label: 'Batch sales',
        icon: Icons.groups_outlined,
        prominent: true,
        onTap: () => _open(context, const BatchAddTransactionsScreen()),
      ),
      _HomeAction(
        label: 'Add batch',
        icon: Icons.add_box_outlined,
        onTap: () => _open(context, const BatchFormScreen()),
      ),
      _HomeAction(
        label: 'Expense',
        icon: Icons.receipt_long_outlined,
        onTap: () => _open(context, const ExpensesScreen()),
      ),
      _HomeAction(
        label: 'Activity',
        icon: Icons.history,
        onTap: () => _open(context, const RecentActivityScreen()),
      ),
      _HomeAction(
        label: 'Daily summary',
        icon: Icons.calendar_month_outlined,
        onTap: () => _open(context, const EndOfDayScreen()),
      ),
    ];

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 14, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Text(
                'Quick actions',
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (context, constraints) {
                final columns = constraints.maxWidth >= 760 ? 6 : 3;
                const gap = 8.0;
                final width =
                    (constraints.maxWidth - gap * (columns - 1)) / columns;
                return Wrap(
                  spacing: gap,
                  runSpacing: gap,
                  children: [
                    for (final action in actions)
                      SizedBox(
                        width: width,
                        height: 82,
                        child: _HomeActionTile(action: action),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }

  void _open(BuildContext context, Widget screen) =>
      Navigator.of(context).push(MaterialPageRoute(builder: (_) => screen));
}

class _HomeAction {
  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool prominent;

  const _HomeAction({
    required this.label,
    required this.icon,
    required this.onTap,
    this.prominent = false,
  });
}

class _HomeActionTile extends StatelessWidget {
  final _HomeAction action;
  const _HomeActionTile({required this.action});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final background = action.prominent
        ? colors.primaryContainer
        : colors.surfaceContainerHighest;
    final foreground = action.prominent
        ? colors.onPrimaryContainer
        : colors.onSurfaceVariant;

    return Material(
      color: background,
      borderRadius: BorderRadius.circular(12),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: action.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(action.icon, color: foreground, size: 24),
              const SizedBox(height: 6),
              Text(
                action.label,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: foreground,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FavoritesInStock extends StatelessWidget {
  final AppState appState;
  const _FavoritesInStock({required this.appState});

  @override
  Widget build(BuildContext context) {
    final entries =
        <({int batchId, String productTitle, List<Customer> fans})>[];
    for (final batch in appState.batches) {
      if (batch.isDeleted) continue;
      if (remainingQuantity(batch, appState.sales) <= 0) continue;
      final dismissedCustomerIds = appState.favoriteDismissals
          .where((d) => d.batchId == batch.id)
          .map((d) => d.customerId)
          .toSet();
      final fans = appState
          .customersFavoriting(batch.productId)
          .where((c) => !dismissedCustomerIds.contains(c.id))
          .toList();
      if (fans.isEmpty) continue;
      final product = appState.productById(batch.productId);
      entries.add((
        batchId: batch.id,
        productTitle: product?.title ?? '?',
        fans: fans,
      ));
    }
    if (entries.isEmpty) return const SizedBox.shrink();

    // Card color is fixed (light amber) regardless of light/dark theme, so
    // text/icon colors must be pinned too - otherwise dark mode's default
    // (light) text color lands on this light background and is unreadable.
    const onCard = Color(0xFF5C3D00);
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Card(
        color: Colors.amber.shade50,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: DefaultTextStyle(
            style: const TextStyle(color: onCard),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.favorite, color: Colors.red.shade400, size: 20),
                    const SizedBox(width: 8),
                    Text(
                      'Favorites in stock',
                      style: Theme.of(
                        context,
                      ).textTheme.titleMedium?.copyWith(color: onCard),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                for (final e in entries)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '${e.productTitle} - '
                            '${e.fans.map((c) => c.name).join(', ')}',
                          ),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(foregroundColor: onCard),
                          onPressed: () => runGuarded(context, () async {
                            final repo = context.read<BakeryRepository>();
                            for (final c in e.fans) {
                              await repo.dismissFavorite(c.id, e.batchId);
                            }
                          }),
                          child: const Text('Fulfilled'),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _StatTile extends StatelessWidget {
  final String label;
  final String value;
  final String? description;
  final VoidCallback? onTap;
  const _StatTile({
    required this.label,
    required this.value,
    this.description,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                  if (description != null) ...[
                    const SizedBox(width: 4),
                    Tooltip(
                      message: description!,
                      triggerMode: TooltipTriggerMode.tap,
                      showDuration: const Duration(seconds: 5),
                      preferBelow: false,
                      child: Icon(
                        Icons.info_outline,
                        size: 17,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 4),
              Text(
                value,
                textAlign: TextAlign.right,
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _MoneyFilter { baking, personal, all }

class _MoneyCards extends StatelessWidget {
  final DashboardData data;
  final _MoneyFilter filter;
  final ValueChanged<_MoneyFilter> onFilterChanged;
  const _MoneyCards({
    required this.data,
    required this.filter,
    required this.onFilterChanged,
  });

  List<Widget> _bakingTiles(BuildContext context) {
    final trend = data.thisWeekRevenue - data.lastWeekRevenue;
    void goToBatches(BatchFilter filter) => Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => BatchesListScreen(initialFilter: filter),
      ),
    );

    return <Widget>[
      _StatTile(
        label: 'Batches created (all time)',
        value: '${data.batchCount}',
        description: 'Total batches recorded, business + personal',
        onTap: () => goToBatches(BatchFilter.all),
      ),
      _StatTile(
        label: 'Outstanding receivables',
        value: _currency.format(data.outstandingReceivables),
        description:
            'Unpaid bakery sales; excludes personal batches and cash advances',
      ),
      if (data.frontedAmount > 0)
        _StatTile(
          label: 'Fronted (remitted, uncollected)',
          value: _currency.format(data.frontedAmount),
          description:
              'Unpaid sales on batches already remitted - money you fronted',
        ),
      if (data.unsoldValue > 0)
        _StatTile(
          label: 'Unsold value',
          value: _currency.format(data.unsoldValue),
          description: 'Remaining stock on remitted batches, at unit price',
          onTap: () => goToBatches(BatchFilter.remitted),
        ),
      _StatTile(
        label: 'Pending remittance',
        value: _currency.format(data.pendingRemittance),
        description: 'Revenue from batches not yet remitted',
        onTap: () => goToBatches(BatchFilter.awaiting),
      ),
      _StatTile(
        label: 'This week revenue',
        value: _currency.format(data.thisWeekRevenue),
        description: 'Business sales, Monday to today',
      ),
      _StatTile(
        label: 'Last week (${trend >= 0 ? '+' : ''}${_currency.format(trend)})',
        value: _currency.format(data.lastWeekRevenue),
        description: 'Prior full week, vs. this week',
      ),
      _StatTile(
        label: 'This month revenue',
        value: _currency.format(data.thisMonthRevenue),
        description: 'Business sales, 1st of month to today',
      ),
      _StatTile(
        label: 'Est. profit (this month)',
        value: data.thisMonthEstimatedProfit == null
            ? '-'
            : _currency.format(data.thisMonthEstimatedProfit),
        description: data.thisMonthEstimatedProfit == null
            ? 'Set a unit cost on a batch to see this'
            : 'Revenue minus cost, batches produced this month',
      ),
      if (data.thisMonthExpenses > 0)
        _StatTile(
          label: 'Expenses (this month)',
          value: _currency.format(data.thisMonthExpenses),
          description: 'Standalone business expenses this month',
          onTap: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const ExpensesScreen())),
        ),
      _StatTile(
        label: 'Net profit (this month)',
        value: data.thisMonthNetProfit == null
            ? '-'
            : _currency.format(data.thisMonthNetProfit),
        description: data.thisMonthNetProfit == null
            ? 'Set a unit cost on a batch to see this'
            : 'Est. profit minus expenses, this month',
      ),
      _StatTile(
        label: 'All-time revenue',
        value: _currency.format(data.allTimeRevenue),
        description: 'All business sales ever recorded',
      ),
      _StatTile(
        label: 'Est. profit (all time)',
        value: data.allTimeEstimatedProfit == null
            ? '-'
            : _currency.format(data.allTimeEstimatedProfit),
        description: data.allTimeEstimatedProfit == null
            ? 'Set a unit cost on a batch to see this'
            : 'Revenue minus cost, across every batch',
      ),
      if (data.allTimeExpenses > 0)
        _StatTile(
          label: 'Expenses (all time)',
          value: _currency.format(data.allTimeExpenses),
          description: 'All standalone business expenses ever recorded',
          onTap: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const ExpensesScreen())),
        ),
      _StatTile(
        label: 'Net profit (all time)',
        value: data.allTimeNetProfit == null
            ? '-'
            : _currency.format(data.allTimeNetProfit),
        description: data.allTimeNetProfit == null
            ? 'Set a unit cost on a batch to see this'
            : 'Est. profit minus expenses',
      ),
      if (data.averageOrderValue > 0)
        _StatTile(
          label: 'Average order value',
          value: _currency.format(data.averageOrderValue),
          description: 'Average amount per customer sale',
        ),
      if (data.salesStreak > 0)
        _StatTile(
          label: 'Sales streak',
          value: '🔥 ${data.salesStreak}-day',
          description: 'Consecutive days with at least one sale',
        ),
    ];
  }

  List<Widget> _personalTiles(BuildContext context) {
    return <Widget>[
      _StatTile(
        label: 'Personal batches (all time)',
        value: '${data.personalBatchCount}',
        description: 'Batches made for your own use',
      ),
      if (data.personalOutstandingReceivables > 0)
        _StatTile(
          label: 'Personal outstanding receivables',
          value: _currency.format(data.personalOutstandingReceivables),
          description: 'Unpaid personal-batch sales and cash advances',
        ),
      _StatTile(
        label: 'Personal unsold value',
        value: _currency.format(data.personalUnsoldValue),
        description: 'Remaining personal stock, at unit price',
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) =>
                const BatchesListScreen(initialFilter: BatchFilter.personal),
          ),
        ),
      ),
      _StatTile(
        label: 'Personal value produced (all time)',
        value: _currency.format(data.personalTotalValueProduced),
        description: 'Notional value of everything made for yourself',
      ),
      if (data.personalRevenue > 0)
        _StatTile(
          label: 'Personal revenue (all time)',
          value: _currency.format(data.personalRevenue),
          description: 'Real money from actual sales off a personal batch',
        ),
      _StatTile(
        label: 'Personal cost (all time)',
        value: data.personalTotalCost == null
            ? '-'
            : _currency.format(data.personalTotalCost),
        description: data.personalTotalCost == null
            ? 'Set a unit cost on a personal batch to see this'
            : 'Cost of everything made for yourself',
      ),
      _StatTile(
        label: 'Personal est. profit (this month)',
        value: data.personalThisMonthEstimatedProfit == null
            ? '-'
            : _currency.format(data.personalThisMonthEstimatedProfit),
        description: data.personalThisMonthEstimatedProfit == null
            ? 'Set a unit cost on a personal batch to see this'
            : 'Value produced minus cost, this month',
      ),
      _StatTile(
        label: 'Personal est. profit (all time)',
        value: data.personalEstimatedProfit == null
            ? '-'
            : _currency.format(data.personalEstimatedProfit),
        description: data.personalEstimatedProfit == null
            ? 'Set a unit cost on a personal batch to see this'
            : 'Value produced minus cost',
      ),
      _StatTile(
        label: 'Personal units used',
        value: '${data.personalUnitsConsumed}',
        description: 'Units consumed or given away from personal batches',
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const PersonalActivityScreen()),
        ),
      ),
    ];
  }

  static double? _sumNullable(double? a, double? b) =>
      a == null && b == null ? null : (a ?? 0) + (b ?? 0);

  List<Widget> _allTiles(BuildContext context) {
    void goToBatches(BatchFilter filter) => Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => BatchesListScreen(initialFilter: filter),
      ),
    );
    final unsoldValue = data.unsoldValue + data.personalUnsoldValue;
    final allTimeRevenue = data.allTimeRevenue + data.personalRevenue;
    final thisMonthProfit = _sumNullable(
      data.thisMonthEstimatedProfit,
      data.personalThisMonthEstimatedProfit,
    );
    final allTimeProfit = _sumNullable(
      data.allTimeEstimatedProfit,
      data.personalEstimatedProfit,
    );
    // Expenses aren't split business/personal - a single running total.
    final thisMonthNetProfitAll = thisMonthProfit == null
        ? null
        : subtractMoney(thisMonthProfit, data.thisMonthExpenses);
    final allTimeNetProfitAll = allTimeProfit == null
        ? null
        : subtractMoney(allTimeProfit, data.allTimeExpenses);
    final receivables =
        data.outstandingReceivables + data.personalOutstandingReceivables;
    // Personal batches rarely carry real sale revenue, so - same as the
    // trend chart's "All" - these use personal value *produced* in the
    // period as the personal contribution, not personal sale revenue.
    final personalWeekly = data.personalWeeklyTrend;
    final thisWeekAll = data.thisWeekRevenue + personalWeekly.last.revenue;
    final lastWeekAll =
        data.lastWeekRevenue +
        personalWeekly[personalWeekly.length - 2].revenue;
    final trend = thisWeekAll - lastWeekAll;
    final thisMonthAll =
        data.thisMonthRevenue + data.personalMonthlyTrend.last.revenue;
    String splitMoney(double bakery, double personal) =>
        'Bakery: ${_currency.format(bakery)} · '
        'Personal: ${_currency.format(personal)}';
    String splitCount(int bakery, int personal) =>
        'Bakery: $bakery · Personal: $personal';
    String splitNullable(double? bakery, double? personal) =>
        bakery == null || personal == null
        ? 'Set unit costs in both Bakery and Personal to see the split'
        : splitMoney(bakery, personal);

    return <Widget>[
      _StatTile(
        label: 'Batches created (all time)',
        value: '${data.batchCount}',
        description: splitCount(
          data.batchCount - data.personalBatchCount,
          data.personalBatchCount,
        ),
        onTap: () => goToBatches(BatchFilter.all),
      ),
      _StatTile(
        label: 'Outstanding receivables',
        value: _currency.format(receivables),
        description: splitMoney(
          data.outstandingReceivables,
          data.personalOutstandingReceivables,
        ),
      ),
      if (data.frontedAmount > 0)
        _StatTile(
          label: 'Fronted (remitted, uncollected)',
          value: _currency.format(data.frontedAmount),
          description:
              'Unpaid sales on batches already remitted - money you fronted',
        ),
      if (unsoldValue > 0)
        _StatTile(
          label: 'Unsold value',
          value: _currency.format(unsoldValue),
          description: splitMoney(data.unsoldValue, data.personalUnsoldValue),
          onTap: () => goToBatches(BatchFilter.all),
        ),
      _StatTile(
        label: 'Pending remittance',
        value: _currency.format(data.pendingRemittance),
        description: 'Revenue from batches not yet remitted',
        onTap: () => goToBatches(BatchFilter.awaiting),
      ),
      _StatTile(
        label: 'This week revenue',
        value: _currency.format(thisWeekAll),
        description: splitMoney(
          data.thisWeekRevenue,
          personalWeekly.last.revenue,
        ),
      ),
      _StatTile(
        label: 'Last week (${trend >= 0 ? '+' : ''}${_currency.format(trend)})',
        value: _currency.format(lastWeekAll),
        description: splitMoney(
          data.lastWeekRevenue,
          personalWeekly[personalWeekly.length - 2].revenue,
        ),
      ),
      _StatTile(
        label: 'This month revenue',
        value: _currency.format(thisMonthAll),
        description: splitMoney(
          data.thisMonthRevenue,
          data.personalMonthlyTrend.last.revenue,
        ),
      ),
      _StatTile(
        label: 'Est. profit (this month)',
        value: thisMonthProfit == null
            ? '-'
            : _currency.format(thisMonthProfit),
        description: splitNullable(
          data.thisMonthEstimatedProfit,
          data.personalThisMonthEstimatedProfit,
        ),
      ),
      if (data.thisMonthExpenses > 0)
        _StatTile(
          label: 'Expenses (this month)',
          value: _currency.format(data.thisMonthExpenses),
          description: 'Standalone business expenses this month',
          onTap: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const ExpensesScreen())),
        ),
      _StatTile(
        label: 'Net profit (this month)',
        value: thisMonthNetProfitAll == null
            ? '-'
            : _currency.format(thisMonthNetProfitAll),
        description: splitNullable(
          data.thisMonthNetProfit,
          data.personalThisMonthEstimatedProfit,
        ),
      ),
      _StatTile(
        label: 'All-time revenue',
        value: _currency.format(allTimeRevenue),
        description: splitMoney(data.allTimeRevenue, data.personalRevenue),
      ),
      _StatTile(
        label: 'Est. profit (all time)',
        value: allTimeProfit == null ? '-' : _currency.format(allTimeProfit),
        description: splitNullable(
          data.allTimeEstimatedProfit,
          data.personalEstimatedProfit,
        ),
      ),
      if (data.allTimeExpenses > 0)
        _StatTile(
          label: 'Expenses (all time)',
          value: _currency.format(data.allTimeExpenses),
          description: 'All standalone business expenses ever recorded',
          onTap: () => Navigator.of(
            context,
          ).push(MaterialPageRoute(builder: (_) => const ExpensesScreen())),
        ),
      _StatTile(
        label: 'Net profit (all time)',
        value: allTimeNetProfitAll == null
            ? '-'
            : _currency.format(allTimeNetProfitAll),
        description: splitNullable(
          data.allTimeNetProfit,
          data.personalEstimatedProfit,
        ),
      ),
      if (data.averageOrderValue > 0)
        _StatTile(
          label: 'Average order value',
          value: _currency.format(data.averageOrderValue),
          description: 'Average amount per customer sale',
        ),
      if (data.salesStreak > 0)
        _StatTile(
          label: 'Sales streak',
          value: '🔥 ${data.salesStreak}-day',
          description: 'Consecutive days with at least one sale',
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final tiles = switch (filter) {
      _MoneyFilter.baking => _bakingTiles(context),
      _MoneyFilter.personal => _personalTiles(context),
      _MoneyFilter.all => _allTiles(context),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SegmentedButton<_MoneyFilter>(
          segments: [
            ButtonSegment(
              value: _MoneyFilter.all,
              icon: const Icon(Icons.apps),
              label: compactLabel('All'),
              tooltip: 'All',
            ),
            ButtonSegment(
              value: _MoneyFilter.baking,
              icon: const Icon(Icons.bakery_dining_outlined),
              label: compactLabel('Baking'),
              tooltip: 'Baking',
            ),
            ButtonSegment(
              value: _MoneyFilter.personal,
              icon: const Icon(Icons.person_outline),
              label: compactLabel('Personal'),
              tooltip: 'Personal',
            ),
          ],
          selected: {filter},
          onSelectionChanged: (s) => onFilterChanged(s.first),
        ),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            final columns = width >= 900 ? 4 : (width >= 320 ? 2 : 1);
            return _EqualHeightCardGrid(tiles: tiles, columns: columns);
          },
        ),
      ],
    );
  }
}

/// Sizes each dashboard row to its tallest card, then stretches the other
/// cards in that row to match. A final incomplete row keeps the same columns
/// instead of making its cards unexpectedly wider.
class _EqualHeightCardGrid extends StatelessWidget {
  final List<Widget> tiles;
  final int columns;
  const _EqualHeightCardGrid({required this.tiles, required this.columns});

  @override
  Widget build(BuildContext context) {
    const spacing = 8.0;
    final rows = (tiles.length / columns).ceil();
    return Column(
      children: [
        for (var row = 0; row < rows; row++) ...[
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var column = 0; column < columns; column++) ...[
                  if (column > 0) const SizedBox(width: spacing),
                  Expanded(
                    child: row * columns + column < tiles.length
                        ? tiles[row * columns + column]
                        : const SizedBox.shrink(),
                  ),
                ],
              ],
            ),
          ),
          if (row < rows - 1) const SizedBox(height: spacing),
        ],
      ],
    );
  }
}

enum _TrendPeriod { daily, weekly, monthly }

class _TrendChart extends StatefulWidget {
  final DashboardData data;
  final _MoneyFilter moneyFilter;
  const _TrendChart({required this.data, required this.moneyFilter});

  @override
  State<_TrendChart> createState() => _TrendChartState();
}

class _TrendChartState extends State<_TrendChart> {
  _TrendPeriod _period = _TrendPeriod.weekly;

  @override
  Widget build(BuildContext context) {
    final data = widget.data;
    final includeBaking = widget.moneyFilter != _MoneyFilter.personal;
    final includePersonal = widget.moneyFilter != _MoneyFilter.baking;

    final List<double> values;
    final List<String> labels;
    switch (_period) {
      case _TrendPeriod.daily:
        values = [
          for (var i = 0; i < data.dailyTrend.length; i++)
            (includeBaking ? data.dailyTrend[i].revenue : 0) +
                (includePersonal ? data.personalDailyTrend[i].revenue : 0),
        ];
        labels = [for (final d in data.dailyTrend) _dayLetter(d.day)];
        break;
      case _TrendPeriod.weekly:
        values = [
          for (var i = 0; i < data.eightWeekTrend.length; i++)
            (includeBaking ? data.eightWeekTrend[i].revenue : 0) +
                (includePersonal ? data.personalWeeklyTrend[i].revenue : 0),
        ];
        labels = [
          for (final w in data.eightWeekTrend)
            DateFormat('M/d').format(w.weekStart),
        ];
        break;
      case _TrendPeriod.monthly:
        values = [
          for (var i = 0; i < data.monthlyTrend.length; i++)
            (includeBaking ? data.monthlyTrend[i].revenue : 0) +
                (includePersonal ? data.personalMonthlyTrend[i].revenue : 0),
        ];
        labels = [
          for (final m in data.monthlyTrend)
            DateFormat('MMM').format(m.monthStart),
        ];
        break;
    }
    final maxY = values.fold<double>(1, (m, v) => v > m ? v : m);

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 12, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: Text(switch (widget.moneyFilter) {
                _MoneyFilter.baking => 'Showing: Baking',
                _MoneyFilter.personal => 'Showing: Personal',
                _MoneyFilter.all => 'Showing: All',
              }, style: Theme.of(context).textTheme.labelSmall),
            ),
            const SizedBox(height: 4),
            SegmentedButton<_TrendPeriod>(
              segments: [
                ButtonSegment(
                  value: _TrendPeriod.daily,
                  icon: const Icon(Icons.calendar_view_day),
                  label: compactLabel('Daily'),
                  tooltip: 'Daily',
                ),
                ButtonSegment(
                  value: _TrendPeriod.weekly,
                  icon: const Icon(Icons.calendar_view_week),
                  label: compactLabel('Weekly'),
                  tooltip: 'Weekly',
                ),
                ButtonSegment(
                  value: _TrendPeriod.monthly,
                  icon: const Icon(Icons.calendar_view_month),
                  label: compactLabel('Monthly'),
                  tooltip: 'Monthly',
                ),
              ],
              selected: {_period},
              onSelectionChanged: (s) => setState(() => _period = s.first),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: 180,
              width: double.infinity,
              child: BarChart(
                BarChartData(
                  maxY: maxY * 1.2,
                  titlesData: FlTitlesData(
                    topTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    rightTitles: const AxisTitles(
                      sideTitles: SideTitles(showTitles: false),
                    ),
                    bottomTitles: AxisTitles(
                      sideTitles: SideTitles(
                        showTitles: true,
                        reservedSize: 24,
                        getTitlesWidget: (value, meta) {
                          final i = value.toInt();
                          if (i < 0 || i >= labels.length) {
                            return const SizedBox.shrink();
                          }
                          return Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              labels[i],
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  borderData: FlBorderData(show: false),
                  gridData: const FlGridData(show: false),
                  barGroups: [
                    for (var i = 0; i < values.length; i++)
                      BarChartGroupData(
                        x: i,
                        barRods: [
                          BarChartRodData(
                            toY: values[i],
                            color: Theme.of(context).colorScheme.primary,
                            width: _period == _TrendPeriod.daily ? 10 : 16,
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ],
                      ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CustomerCards extends StatelessWidget {
  final DashboardData data;
  const _CustomerCards({required this.data});

  void _openLedger(BuildContext context, int customerId) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => CustomerLedgerScreen(customerId: customerId),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (data.monthlyCustomerWinners.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.calendar_month_outlined),
            title: const Text('Customer of the Month'),
            subtitle: Text(
              data.customerOfTheMonth?.name ?? 'View previous winners',
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) => _MonthlyCustomerWinnersScreen(
                  winners: data.monthlyCustomerWinners,
                ),
              ),
            ),
          ),
        if (data.customerOfAllTime != null)
          ListTile(
            leading: const Icon(Icons.emoji_events_outlined),
            title: const Text('Customer of All Time'),
            subtitle: Text(data.customerOfAllTime!.name),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => _openLedger(context, data.customerOfAllTime!.id),
          ),
        _NamedList('Most loyal', [
          for (final s in data.mostLoyal)
            _Entry(
              '${s.customer.name} (${s.value.toInt()} orders)',
              onTap: () => _openLedger(context, s.customer.id),
            ),
        ]),
        _NamedList('Top spenders', [
          for (final s in data.topSpenders)
            _Entry(
              '${s.customer.name} (${_currency.format(s.value)})',
              onTap: () => _openLedger(context, s.customer.id),
            ),
        ]),
        _NamedList('Top unpaid balances', [
          for (final s in data.topUnpaidBalances)
            _Entry(
              '${s.customer.name} (${_currency.format(s.value)})',
              onTap: () => _openLedger(context, s.customer.id),
            ),
        ]),
      ],
    );
  }
}

class _MonthlyCustomerWinnersScreen extends StatelessWidget {
  final List<CustomerMonthWinner> winners;
  const _MonthlyCustomerWinnersScreen({required this.winners});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Monthly Customer Winners')),
      body: ListView.separated(
        padding: const EdgeInsets.symmetric(vertical: 8),
        itemCount: winners.length,
        separatorBuilder: (_, _) => const Divider(indent: 72),
        itemBuilder: (context, index) {
          final winner = winners[index];
          return ListTile(
            leading: CircleAvatar(
              child: Text(winner.customer.name.characters.first.toUpperCase()),
            ),
            title: Text(winner.customer.name),
            subtitle: Text(DateFormat.yMMMM().format(winner.monthStart)),
            trailing: Text(
              _currency.format(winner.amount),
              style: Theme.of(context).textTheme.titleSmall,
            ),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (_) =>
                    CustomerLedgerScreen(customerId: winner.customer.id),
              ),
            ),
          );
        },
      ),
    );
  }
}

class _ProductCards extends StatelessWidget {
  final DashboardData data;
  const _ProductCards({required this.data});

  void _openBatchesForProduct(BuildContext context, String title) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => BatchesListScreen(initialSearch: title),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _NamedList('Best-seller by units', [
          for (final s in data.bestSellerByUnits)
            _Entry(
              '${s.product.title} (${s.value.toInt()} units)',
              imageUrl: s.product.imageUrl,
              onTap: () => _openBatchesForProduct(context, s.product.title),
            ),
        ]),
        _NamedList('Best-seller by revenue', [
          for (final s in data.bestSellerByRevenue)
            _Entry(
              '${s.product.title} (${_currency.format(s.value)})',
              imageUrl: s.product.imageUrl,
              onTap: () => _openBatchesForProduct(context, s.product.title),
            ),
        ]),
        _NamedList('Best profit per piece', [
          for (final s in data.bestProfitPerPiece)
            _Entry(
              '${s.product.title} (${_currency.format(s.value)}/pc)',
              imageUrl: s.product.imageUrl,
              onTap: () => _openBatchesForProduct(context, s.product.title),
            ),
        ]),
        _NamedList('Bakery unsold watchlist', [
          for (final s in data.unsoldWatchlist)
            _Entry(
              '${s.product.title} (${s.value.toInt()} unsold)',
              imageUrl: s.product.imageUrl,
              onTap: () => _openBatchesForProduct(context, s.product.title),
            ),
        ]),
      ],
    );
  }
}

class _OperationsCards extends StatelessWidget {
  final DashboardData data;
  const _OperationsCards({required this.data});

  void _openBatch(BuildContext context, int batchId) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => BatchDetailScreen(batchId: batchId)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();
    String label(Batch b) {
      final title =
          appState.productById(b.productId)?.title ?? 'Unknown product';
      return '$title - ${appDateFormat.format(b.batchDate)}';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _NamedList('Batches awaiting remittance', [
          for (final b in data.batchesAwaitingRemittance)
            _Entry(
              label(b),
              imageUrl: appState.productById(b.productId)?.imageUrl,
              onTap: () => _openBatch(context, b.id),
            ),
        ]),
        _NamedList('Active batches with remaining quantity', [
          for (final b in data.activeBatches)
            _Entry(
              label(b),
              imageUrl: appState.productById(b.productId)?.imageUrl,
              onTap: () => _openBatch(context, b.id),
            ),
        ]),
      ],
    );
  }
}

/// Personal batches (spec: `Batch.isPersonal`) are kept out of every business
/// figure elsewhere on the dashboard, so this group is visually set apart
/// (own tinted container, own heading) rather than sitting as just another
/// column next to Customers/Products/Operations.
class _PersonalGroup extends StatelessWidget {
  final DashboardData data;
  const _PersonalGroup({required this.data});

  void _openBatch(BuildContext context, int batchId) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => BatchDetailScreen(batchId: batchId)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final appState = context.watch<AppState>();
    String label(Batch b) {
      final title =
          appState.productById(b.productId)?.title ?? 'Unknown product';
      return '$title - ${appDateFormat.format(b.batchDate)}';
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Theme.of(
          context,
        ).colorScheme.secondaryContainer.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.person,
                size: 18,
                color: Theme.of(context).colorScheme.onSecondaryContainer,
              ),
              const SizedBox(width: 8),
              Text('Personal', style: Theme.of(context).textTheme.titleLarge),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(left: 26, top: 2, bottom: 12),
            child: Text(
              "For your own use - see the Money section's Personal/All filter for figures",
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          _NamedList('Personal batches with remaining stock', [
            for (final b in data.personalActiveBatches)
              _Entry(
                label(b),
                imageUrl: appState.productById(b.productId)?.imageUrl,
                onTap: () => _openBatch(context, b.id),
              ),
          ]),
          _NamedList('Personal unsold watchlist', [
            for (final s in data.personalUnsoldWatchlist)
              _Entry(
                '${s.product.title} (${s.value.toInt()} unsold)',
                imageUrl: s.product.imageUrl,
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) =>
                        BatchesListScreen(initialSearch: s.product.title),
                  ),
                ),
              ),
          ]),
        ],
      ),
    );
  }
}

class _Entry {
  final String label;
  final VoidCallback? onTap;
  final String? imageUrl;
  const _Entry(this.label, {this.onTap, this.imageUrl});
}

class _NamedList extends StatelessWidget {
  final String title;
  final List<_Entry> items;
  const _NamedList(this.title, this.items);

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Card(
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
              child: Text(title, style: Theme.of(context).textTheme.titleSmall),
            ),
            for (final item in items)
              InkWell(
                onTap: item.onTap,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      if (item.imageUrl != null) ...[
                        ProductAvatar(imageUrl: item.imageUrl, radius: 10),
                        const SizedBox(width: 8),
                      ] else
                        const Text('• '),
                      Expanded(child: Text(item.label)),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 6),
          ],
        ),
      ),
    );
  }
}
