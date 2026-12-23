import 'package:fl_clash/features/features.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/ui/ui.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart' show Override;

import '../helpers/test_app.dart';

final _time = DateTime.utc(2026, 12, 19, 8);

TrackerInfo _connection({
  String host = 'ads.example.com',
  String ip = '1.2.3.4',
}) => TrackerInfo(
  id: 1,
  start: _time,
  metadata: Metadata(network: 'tcp', host: host, destinationIP: ip),
  chains: const ['Proxy'],
  rule: 'Match',
  rulePayload: 'Proxy',
);

DnsQuery _query(String domain) =>
    DnsQuery(domain: domain, type: 'A', time: _time);

class _FakeRulesAction extends RulesAction {
  final Set<String> rules;

  _FakeRulesAction(this.rules);

  @override
  Set<String> build() => rules;
}

class _FakeAdBlockAction extends AdBlockAction {
  final Set<String> domains;

  _FakeAdBlockAction(this.domains);

  @override
  AdBlockStatus build() => (updatedAt: null, error: null, sources: const []);

  @override
  Set<String> get extras => domains;
}

List<Override> _providers({
  Set<String> rules = const {},
  Set<String> extras = const {},
}) => [
  rulesActionProvider.overrideWith(() => _FakeRulesAction(rules)),
  adBlockActionProvider.overrideWith(() => _FakeAdBlockAction(extras)),
];

Future<BuildContext> _pumpMenu(
  WidgetTester tester,
  TrackerMenuActions actions, {
  List<Override> overrides = const [],
}) async {
  late BuildContext captured;
  await tester.pumpWidget(
    ProviderScope(
      overrides: overrides,
      child: TestApp(
        child: TrackerMenuScope(
          actions: actions,
          child: Builder(
            builder: (context) {
              captured = context;
              return const SizedBox();
            },
          ),
        ),
      ),
    ),
  );
  return captured;
}

void main() {
  testWidgets('the connection menu adds a block rule and an ad block entry', (
    tester,
  ) async {
    final ruled = <TrackerInfo>[];
    final blocked = <TrackerInfo>[];
    final context = await _pumpMenu(
      tester,
      TrackerMenuActions(addRule: ruled.add, addAdBlock: blocked.add),
      overrides: _providers(),
    );
    final connection = _connection();

    final items = trackerInfoMenuItems(context, connection);
    final labels = items.map((item) => item.label).toList();
    expect(labels, contains('Add to rules'));
    expect(labels, contains('Add to ad block'));

    items.firstWhere((item) => item.label == 'Add to rules').onPressed!();
    items.firstWhere((item) => item.label == 'Add to ad block').onPressed!();
    expect(ruled, [connection]);
    expect(blocked, [connection]);
  });

  testWidgets('the connection menu offers no ad block entry for an address', (
    tester,
  ) async {
    final context = await _pumpMenu(
      tester,
      TrackerMenuActions(addRule: (_) {}, addAdBlock: (_) {}),
      overrides: _providers(),
    );

    final labels = trackerInfoMenuItems(
      context,
      _connection(host: '1.2.3.4'),
    ).map((item) => item.label).toList();
    expect(labels, contains('Add to rules'));
    expect(labels, isNot(contains('Add to ad block')));
  });

  testWidgets('the connection menu shows the rule each add item writes', (
    tester,
  ) async {
    final context = await _pumpMenu(
      tester,
      TrackerMenuActions(addRule: (_) {}, addAdBlock: (_) {}),
      overrides: _providers(),
    );

    final items = trackerInfoMenuItems(context, _connection());
    expect(
      items.firstWhere((item) => item.label == 'Add to rules').subtitle,
      'DOMAIN-SUFFIX,ads.example.com,REJECT',
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to ad block').subtitle,
      'flclash_ad_block → REJECT',
    );

    final ipItem = trackerInfoMenuItems(
      context,
      _connection(host: '', ip: '1.2.3.4'),
    ).firstWhere((item) => item.label == 'Add to rules');
    expect(ipItem.subtitle, 'IP-CIDR,1.2.3.4/32,REJECT');
  });

  testWidgets('the connection menu renders the rule each add item writes', (
    tester,
  ) async {
    late PopupOpen open;
    await tester.pumpWidget(
      ProviderScope(
        overrides: _providers(),
        child: TestApp(
          child: TrackerMenuScope(
            actions: TrackerMenuActions(addRule: (_) {}, addAdBlock: (_) {}),
            child: Builder(
              builder: (context) => Center(
                child: PopupAnchor(
                  targetBuilder: (value) {
                    open = value;
                    return const SizedBox(width: 40, height: 40);
                  },
                  popupBuilder: (_) => PopupMenu(
                    items: trackerInfoMenuItems(context, _connection()),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    open();
    await tester.pumpAndSettle();

    expect(find.text('DOMAIN-SUFFIX,ads.example.com,REJECT'), findsOneWidget);
    expect(find.text('flclash_ad_block → REJECT'), findsOneWidget);
  });

  testWidgets('the connection menu marks and removes added items', (
    tester,
  ) async {
    final removedRules = <TrackerInfo>[];
    final removedAdBlock = <TrackerInfo>[];
    final context = await _pumpMenu(
      tester,
      TrackerMenuActions(
        addRule: (_) {},
        addAdBlock: (_) {},
        removeRule: removedRules.add,
        removeAdBlock: removedAdBlock.add,
      ),
      overrides: _providers(
        rules: {'DOMAIN-SUFFIX,ads.example.com,REJECT'},
        extras: {'ads.example.com'},
      ),
    );
    final connection = _connection();

    final items = trackerInfoMenuItems(context, connection);
    expect(
      items.firstWhere((item) => item.label == 'Add to rules').checked,
      isTrue,
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to ad block').checked,
      isTrue,
    );
    items.firstWhere((item) => item.label == 'Remove rule').onPressed!();
    items
        .firstWhere((item) => item.label == 'Remove from ad block')
        .onPressed!();
    expect(removedRules, [connection]);
    expect(removedAdBlock, [connection]);
  });

  testWidgets('the connection menu hides removal for unadded items', (
    tester,
  ) async {
    final context = await _pumpMenu(
      tester,
      TrackerMenuActions(
        addRule: (_) {},
        addAdBlock: (_) {},
        removeRule: (_) {},
        removeAdBlock: (_) {},
      ),
      overrides: _providers(),
    );

    final items = trackerInfoMenuItems(context, _connection());
    expect(
      items.firstWhere((item) => item.label == 'Add to rules').checked,
      isNot(isTrue),
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to ad block').checked,
      isNot(isTrue),
    );
    expect(items.map((item) => item.label), isNot(contains('Remove rule')));
    expect(
      items.map((item) => item.label),
      isNot(contains('Remove from ad block')),
    );
  });

  testWidgets('the DNS query menu adds a block rule and an ad block entry', (
    tester,
  ) async {
    final ruled = <String>[];
    final blocked = <String>[];
    final context = await _pumpMenu(
      tester,
      TrackerMenuActions(addRule: (_) {}, addAdBlock: (_) {}),
      overrides: _providers(),
    );

    final items = dnsQueryMenuItems(
      context,
      _query('ads.example.com'),
      onAddRule: ruled.add,
      onAddAdBlock: blocked.add,
    );
    final labels = items.map((item) => item.label).toList();
    expect(labels, contains('Add to rules'));
    expect(labels, contains('Add to ad block'));

    items.firstWhere((item) => item.label == 'Add to rules').onPressed!();
    items.firstWhere((item) => item.label == 'Add to ad block').onPressed!();
    expect(ruled, ['ads.example.com']);
    expect(blocked, ['ads.example.com']);
  });

  testWidgets('the DNS query menu shows the rule each add item writes', (
    tester,
  ) async {
    final context = await _pumpMenu(
      tester,
      const TrackerMenuActions(),
      overrides: _providers(),
    );

    final items = dnsQueryMenuItems(
      context,
      _query('ads.example.com'),
      onAddRule: (_) {},
      onAddAdBlock: (_) {},
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to rules').subtitle,
      'DOMAIN-SUFFIX,ads.example.com,REJECT',
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to ad block').subtitle,
      'flclash_ad_block → REJECT',
    );
  });

  testWidgets('the DNS query menu marks and removes added items', (
    tester,
  ) async {
    final removedRules = <String>[];
    final removedAdBlock = <String>[];
    final context = await _pumpMenu(
      tester,
      const TrackerMenuActions(),
      overrides: _providers(
        rules: {'DOMAIN-SUFFIX,ads.example.com,REJECT'},
        extras: {'ads.example.com'},
      ),
    );

    final items = dnsQueryMenuItems(
      context,
      _query('ads.example.com'),
      onAddRule: (_) {},
      onAddAdBlock: (_) {},
      onRemoveRule: removedRules.add,
      onRemoveAdBlock: removedAdBlock.add,
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to rules').checked,
      isTrue,
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to ad block').checked,
      isTrue,
    );
    items.firstWhere((item) => item.label == 'Remove rule').onPressed!();
    items
        .firstWhere((item) => item.label == 'Remove from ad block')
        .onPressed!();
    expect(removedRules, ['ads.example.com']);
    expect(removedAdBlock, ['ads.example.com']);
  });

  testWidgets('the DNS query menu hides removal for unadded items', (
    tester,
  ) async {
    final context = await _pumpMenu(
      tester,
      const TrackerMenuActions(),
      overrides: _providers(),
    );

    final items = dnsQueryMenuItems(
      context,
      _query('ads.example.com'),
      onAddRule: (_) {},
      onAddAdBlock: (_) {},
      onRemoveRule: (_) {},
      onRemoveAdBlock: (_) {},
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to rules').checked,
      isNot(isTrue),
    );
    expect(
      items.firstWhere((item) => item.label == 'Add to ad block').checked,
      isNot(isTrue),
    );
    expect(items.map((item) => item.label), isNot(contains('Remove rule')));
    expect(
      items.map((item) => item.label),
      isNot(contains('Remove from ad block')),
    );
  });

  testWidgets('the menus keep their old items when no callback is given', (
    tester,
  ) async {
    final context = await _pumpMenu(tester, const TrackerMenuActions());

    final labels = trackerInfoMenuItems(
      context,
      _connection(),
    ).map((item) => item.label).toList();
    expect(labels, isNot(contains('Add to rules')));
    expect(labels, isNot(contains('Add to ad block')));
  });
}
