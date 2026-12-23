import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/l10n/l10n.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'connection_filters.dart';
import 'dns_query_detail.dart';
import 'record_feed.dart';

enum DnsStatus { all, failed, cached }

extension DnsStatusExt on DnsStatus {
  bool holds(DnsQuery dnsQuery) => switch (this) {
    DnsStatus.all => true,
    DnsStatus.failed => dnsQuery.isFailed,
    DnsStatus.cached => dnsQuery.cached,
  };

  String get label => switch (this) {
    DnsStatus.all => currentAppLocalizations.connectionsAll,
    DnsStatus.failed => currentAppLocalizations.connectionsFailed,
    DnsStatus.cached => currentAppLocalizations.cache,
  };

  String emptyLabel(AppLocalizations appLocalizations) => switch (this) {
    DnsStatus.all => appLocalizations.nullTip(appLocalizations.dnsQueries),
    DnsStatus.failed => appLocalizations.noFailedDnsQueries,
    DnsStatus.cached => appLocalizations.noCachedDnsQueries,
  };
}

/// Holds the shown queries still, but for the oldest, while not following.
class DnsQueryFeed extends RecordFeed<DnsQuery> {
  DnsQueryFeed() : super((dnsQuery) => dnsQuery.searchFields);

  List<DnsQuery>? _waiting;

  void offer(List<DnsQuery> dnsQueries) {
    if (holdsNew) {
      _waiting = dnsQueries;
      return;
    }
    _waiting = null;
    items = following
        ? dnsQueries
        : retainTrimmedHead(items, dnsQueries, pausedMaxDnsQueriesLength);
  }

  @override
  void release() {
    if (_waiting case final waiting?) {
      offer(waiting);
    }
  }
}

typedef DnsRepeatKey = (String, String, String, bool, String, String);

DnsRepeatKey dnsRepeatKeyOf(DnsQuery dnsQuery) => (
  dnsQuery.type,
  dnsQuery.domain,
  dnsQuery.initiator?.name ?? '',
  dnsQuery.cached,
  dnsQuery.rcode,
  dnsQuery.error,
);

String dnsRepeatKeyIdOf(DnsQuery dnsQuery) {
  final (type, domain, initiator, cached, rcode, error) = dnsRepeatKeyOf(
    dnsQuery,
  );
  return [type, domain, initiator, cached ? '1' : '0', rcode, error].join(
    '\u0000',
  );
}

class DnsFilterController
    extends ConditionFilterController<DnsQuery, DnsStatus> {
  final _collapsed = <String>{};

  DnsFilterController()
    : super(
        facets: dnsQueryFacets,
        statuses: DnsStatus.values,
        fields: DnsField.values,
        labelOf: (status) => status.label,
        statusHolds: (status, item) => status.holds(item),
        showsText: (count) => currentAppLocalizations.dnsConditionShows(count),
        valuesInText: (field) =>
            currentAppLocalizations.dnsConditionValuesIn(field),
        conditionTip: () => currentAppLocalizations.dnsConditionTip,
        fieldOf: (kind) => switch (kind) {
          RecordFacetKind.type => DnsField.type,
          RecordFacetKind.initiator => DnsField.initiator,
          _ => null,
        },
      );

  bool get collapses => _collapsed.isNotEmpty;

  bool isCollapsed(DnsQuery dnsQuery) =>
      _collapsed.contains(dnsRepeatKeyIdOf(dnsQuery));

  void collapse(DnsQuery dnsQuery) {
    if (_collapsed.add(dnsRepeatKeyIdOf(dnsQuery))) {
      notifyListeners();
    }
  }

  void uncollapse(DnsQuery dnsQuery) {
    if (_collapsed.remove(dnsRepeatKeyIdOf(dnsQuery))) {
      notifyListeners();
    }
  }
}

DnsFilterController dnsFilters() => DnsFilterController();

/// Keeps one row per collapsed key, the newest, and how many it stands for.
({List<DnsQuery> rows, Map<String, int> repeats}) collapseDnsQueries(
  List<DnsQuery> queries,
  DnsFilterController filters,
) {
  if (!filters.collapses) {
    return (rows: queries, repeats: const {});
  }
  final counts = <String, int>{};
  final newest = <String, DnsQuery>{};
  for (final query in queries) {
    if (!filters.isCollapsed(query)) {
      continue;
    }
    final key = dnsRepeatKeyIdOf(query);
    counts[key] = (counts[key] ?? 0) + 1;
    newest[key] = query;
  }
  final rows = <DnsQuery>[];
  for (final query in queries) {
    if (!filters.isCollapsed(query)) {
      rows.add(query);
      continue;
    }
    if (identical(newest[dnsRepeatKeyIdOf(query)], query)) {
      rows.add(query);
    }
  }
  return (rows: rows, repeats: counts);
}

/// The DNS queries in [feed] under the minute they were made in, following
/// the newest.
class DnsQueryList extends StatelessWidget {
  final DnsQueryFeed feed;
  final DnsFilterController filters;
  final ScrollController scrollController;
  final ValueListenable<DnsQuery?> selected;
  final ValueChanged<DnsQuery> onSelect;
  final VoidCallback onFollow;
  final ValueChanged<String>? onAddRule;
  final ValueChanged<String>? onAddAdBlock;
  final ValueChanged<String>? onRemoveRule;
  final ValueChanged<String>? onRemoveAdBlock;

  const DnsQueryList({
    super.key,
    required this.feed,
    required this.filters,
    required this.scrollController,
    required this.selected,
    required this.onSelect,
    required this.onFollow,
    this.onAddRule,
    this.onAddAdBlock,
    this.onRemoveRule,
    this.onRemoveAdBlock,
  });

  void _onlyDomain(String domain) => filters.onlyCondition(
    RecordCondition(DnsField.domain, domain, match: ConditionMatch.equals),
  );

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    return ListenableBuilder(
      listenable: Listenable.merge([feed, filters]),
      builder: (context, _) {
        final dnsQueries = filters.apply(feed.shown);
        final collapsed = collapseDnsQueries(dnsQueries, filters);
        final rows = collapsed.rows;
        return RecordFeedView<DnsQuery>(
          rows: GroupedMinuteRows(
            recordMinuteGroups(
              rows,
              (dnsQuery) => dnsQuery.time,
              DateTime.now(),
            ),
            ObjectKey.new,
          ),
          isEmpty: rows.isEmpty,
          isSearching: feed.isSearching || filters.narrowsPastStatus,
          nullStatus: NullStatus(
            label: filters.status.emptyLabel(appLocalizations),
            illustration: NullStatusIllustration.dns,
          ),
          controller: scrollController,
          hintAt: (fraction) =>
              recordAtFraction(rows, fraction).time.showFull,
          following: feed.following,
          onStopFollowing: () => feed.following = false,
          onFollow: onFollow,
          onHover: (hovered) => feed.hovered = hovered,
          itemBuilder: (dnsQuery) {
            final collapsedRow = filters.isCollapsed(dnsQuery);
            final repeatCount = collapsedRow
                ? collapsed.repeats[dnsRepeatKeyIdOf(dnsQuery)] ?? 1
                : 1;
            return MemoBuilder(
              inputs: [
                dnsQuery,
                selected,
                onSelect,
                onAddRule,
                onAddAdBlock,
                onRemoveRule,
                onRemoveAdBlock,
                collapsedRow,
                repeatCount,
              ],
              builder: (_) => RecordSelected(
                selected: selected,
                holds: (selected) => identical(selected, dnsQuery),
                builder: (context, selected) => DnsQueryRow(
                  dnsQuery: dnsQuery,
                  selected: selected,
                  onPressed: () => onSelect(dnsQuery),
                  onOnlyDomain: _onlyDomain,
                  onAddRule: onAddRule,
                  onAddAdBlock: onAddAdBlock,
                  onRemoveRule: onRemoveRule,
                  onRemoveAdBlock: onRemoveAdBlock,
                  collapsed: collapsedRow,
                  repeatCount: repeatCount,
                  onCollapse: () => filters.collapse(dnsQuery),
                  onUncollapse: () => filters.uncollapse(dnsQuery),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class DnsQueryRow extends StatelessWidget {
  final DnsQuery dnsQuery;
  final bool selected;
  final VoidCallback onPressed;
  final ValueChanged<String>? onOnlyDomain;
  final ValueChanged<String>? onAddRule;
  final ValueChanged<String>? onAddAdBlock;
  final ValueChanged<String>? onRemoveRule;
  final ValueChanged<String>? onRemoveAdBlock;
  final bool collapsed;
  final int repeatCount;
  final VoidCallback? onCollapse;
  final VoidCallback? onUncollapse;

  const DnsQueryRow({
    super.key,
    required this.dnsQuery,
    required this.onPressed,
    this.selected = false,
    this.onOnlyDomain,
    this.onAddRule,
    this.onAddAdBlock,
    this.onRemoveRule,
    this.onRemoveAdBlock,
    this.collapsed = false,
    this.repeatCount = 1,
    this.onCollapse,
    this.onUncollapse,
  });

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final colorScheme = context.colorScheme;
    final secondary = colorScheme.onSurfaceVariant;
    final failed = dnsQuery.isFailed;
    final initiator = dnsQuery.initiator;
    final row = DecorationListItem(
      isSelected: selected,
      leading: LabelWell(label: dnsQuery.type),
      title: Text(
        dnsQuery.domain,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: AppTextStyle.subheadline.of(context),
      ),
      subtitle: DefaultTextStyle.merge(
        style: AppTextStyle.caption1
            .of(context)
            .toTabular
            .copyWith(color: secondary),
        child: RecordLabelLine(
          underTitle: true,
          text: failed ? '' : dnsQuery.summary,
          labels: [
            if (failed)
              RecordLabel(
                label: dnsFailureTitle(appLocalizations, dnsQuery),
                tone: RecordTone.error,
              ),
            if (initiator != null) RecordLabel(label: initiator.label),
            if (dnsQuery.cached) RecordLabel(label: appLocalizations.cache),
            if (repeatCount > 1) RecordLabel(label: '×$repeatCount'),
          ],
        ),
      ),
      trailing: Text(
        '${dnsQuery.delay} ms',
        style: AppTextStyle.footnote
            .of(context)
            .toTabular
            .copyWith(color: secondary),
      ),
      onPressed: onPressed,
    );
    return ContextMenuRegion(
      menuBuilder: (context) => dnsQueryMenuItems(
        context,
        dnsQuery,
        onOnlyDomain: onOnlyDomain,
        onAddRule: onAddRule,
        onAddAdBlock: onAddAdBlock,
        onRemoveRule: onRemoveRule,
        onRemoveAdBlock: onRemoveAdBlock,
        collapsed: collapsed,
        onCollapse: onCollapse,
        onUncollapse: onUncollapse,
      ),
      child: selected ? RecordSelectedRow(child: row) : row,
    );
  }
}
