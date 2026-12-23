import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/features.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/host_scaffold.dart';
import '../helpers/test_app.dart';

TrackerInfo _tracker({
  String rule = 'Match',
  String rulePayload = '',
  List<String> chains = const ['Proxy'],
}) => TrackerInfo(
  id: 1,
  start: DateTime.utc(2026, 12, 19, 8),
  metadata: const Metadata(network: 'tcp', host: 'example.com'),
  chains: chains,
  rule: rule,
  rulePayload: rulePayload,
);

Future<void> _pump(WidgetTester tester, TrackerInfo trackerInfo) async {
  await tester.pumpWidget(
    TestApp(
      locale: const Locale('zh'),
      homeBuilder: (child) => HostScaffold(body: child),
      child: TrackerInfoItem(trackerInfo: trackerInfo, detailTitle: 'detail'),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('a reject outbound is red and an adblocked row carries its own '
      'warning marker', (tester) async {
    await _pump(tester, _tracker(chains: const ['REJECT']));
    final reject = tester
        .widgetList<RecordLabel>(find.byType(RecordLabel))
        .firstWhere((label) => label.label == 'REJECT');
    expect(reject.tone, RecordTone.error);

    await _pump(
      tester,
      _tracker(
        chains: const ['REJECT'],
        rule: 'RuleSet',
        rulePayload: 'flclash_ad_block',
      ),
    );
    final labels = tester.widgetList<RecordLabel>(find.byType(RecordLabel));
    expect(
      labels.firstWhere((label) => label.label == 'REJECT').tone,
      RecordTone.error,
    );
    expect(
      labels.firstWhere((label) => label.label == '广告过滤').tone,
      RecordTone.warning,
    );
  });

  test('a suffixed ad block provider still reads as the ad block rule set', () {
    expect(
      isAdBlockedTracker(
        _tracker(rule: 'RuleSet', rulePayload: 'flclash_ad_block_2'),
      ),
      isTrue,
    );
    expect(
      isAdBlockedTracker(_tracker(rule: 'RuleSet', rulePayload: 'other')),
      isFalse,
    );
  });
}
