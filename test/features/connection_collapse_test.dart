import 'package:fl_clash/features/features.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/views/connection/requests_connections.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/host_scaffold.dart';
import '../helpers/test_app.dart';

final _start = DateTime.utc(2026, 12, 19, 8);

TrackerInfo _connection(
  int id, {
  int second = 0,
  String host = 'example.com',
}) => TrackerInfo(
  id: id,
  start: _start.add(Duration(seconds: second)),
  metadata: Metadata(network: 'tcp', host: host),
  chains: const ['Proxy'],
  rule: 'Match',
  rulePayload: 'Proxy',
);

Finder _rowOf(int id) => find.byWidgetPredicate(
  (widget) => widget is TrackerInfoItem && widget.trackerInfo.id == id,
);

class _FakeRulesAction extends RulesAction {
  @override
  Set<String> build() => const {};
}

class _FakeAdBlockAction extends AdBlockAction {
  @override
  AdBlockStatus build() => (updatedAt: null, error: null, sources: const []);

  @override
  Set<String> get extras => const {};
}

class _CollapseHarness extends ConsumerStatefulWidget {
  const _CollapseHarness();

  @override
  ConsumerState<_CollapseHarness> createState() => _CollapseHarnessState();
}

class _CollapseHarnessState extends ConsumerState<_CollapseHarness> {
  late final ConnectionsSegmentController _controller;

  @override
  void initState() {
    super.initState();
    _controller = ConnectionsSegmentController(
      ref: ref,
      entry: null,
      isMounted: () => mounted,
      isShowing: () => true,
      updateWhenRouteSettled: (callback) => callback(),
      onSelectionGone: () {},
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TrackerMenuScope(
      actions: _controller.menuActions,
      child: ListenableBuilder(
        listenable: _controller.rows,
        builder: (context, _) {
          final rows = _controller.rows;
          final ids = <int>[];
          for (var index = 0; index < rows.length; index++) {
            if (rows.rowAt(index) case MinuteRecord(:final item)) {
              ids.add(item);
            }
          }
          return TrackerRepeats(
            counts: rows.repeats,
            child: ListView(
              children: [
                for (final id in ids)
                  TrackerInfoItem(
                    key: ValueKey(id),
                    trackerInfo: rows.infoOf(id),
                    detailTitle: 'detail',
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

PopupMenuItem _menuItem(WidgetTester tester, String label) => tester
    .widget<PopupMenu>(find.byType(PopupMenu))
    .items
    .firstWhere((item) => item.label == label);

Future<void> _dismissMenu(WidgetTester tester) async {
  await tester.tapAt(const Offset(1, 1));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('collapsing a row merges its repeats, and the menu then offers '
      'to uncollapse them', (tester) async {
    final log = ConnectionLog(10).open([
      _connection(1),
      _connection(2, second: 1),
      _connection(3, second: 2, host: 'other.test'),
    ]);
    await tester.pumpWidget(
      TestApp(
        overrides: [
          requestsProvider.overrideWithValue(log),
          rulesActionProvider.overrideWith(_FakeRulesAction.new),
          adBlockActionProvider.overrideWith(_FakeAdBlockAction.new),
        ],
        locale: const Locale('zh'),
        homeBuilder: (child) => HostScaffold(body: child),
        child: const _CollapseHarness(),
      ),
    );
    await tester.pump();

    expect(find.byType(TrackerInfoItem), findsNWidgets(3));
    expect(find.text('×2'), findsNothing);

    await tester.longPress(_rowOf(2));
    await tester.pumpAndSettle();
    final collapse = _menuItem(tester, '折叠同类');
    expect(collapse.onPressed, isNotNull);
    collapse.onPressed!();
    await tester.pumpAndSettle();
    await _dismissMenu(tester);

    expect(find.byType(TrackerInfoItem), findsNWidgets(2));
    expect(find.widgetWithText(TonalChip, '×2'), findsOneWidget);

    await tester.longPress(_rowOf(2));
    await tester.pumpAndSettle();
    final uncollapse = _menuItem(tester, '取消折叠');
    expect(uncollapse.onPressed, isNotNull);
    uncollapse.onPressed!();
    await tester.pumpAndSettle();
    await _dismissMenu(tester);

    expect(find.byType(TrackerInfoItem), findsNWidgets(3));
    expect(find.text('×2'), findsNothing);
  });
}
