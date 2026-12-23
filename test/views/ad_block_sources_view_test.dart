import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/config/ad_block.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/switch.dart';

import '../helpers/test_app.dart';

class _TestAdBlockAction extends AdBlockAction {
  _TestAdBlockAction(this.initial, {this.domains = const {}});

  final AdBlockStatus initial;
  final Map<String, List<String>> domains;
  final enabledCalls = <({String id, bool enabled})>[];

  @override
  AdBlockStatus build() => initial;

  @override
  Future<bool> setSourceEnabled(String sourceId, bool enabled) async {
    enabledCalls.add((id: sourceId, enabled: enabled));
    state = (
      updatedAt: state.updatedAt,
      error: state.error,
      sources: [
        for (final source in state.sources)
          source.id == sourceId ? source.copyWith(enabled: enabled) : source,
      ],
    );
    return true;
  }

  @override
  Future<List<String>> domainsOfSource(String sourceId) async =>
      domains[sourceId] ?? const [];
}

Future<ProviderContainer> _pump(
  WidgetTester tester,
  _TestAdBlockAction action,
) async {
  const size = Size(1400, 1000);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final container = ProviderContainer(
    overrides: [adBlockActionProvider.overrideWith(() => action)],
  );
  addTearDown(container.dispose);
  globalState.container = container;
  container.read(viewSizeProvider.notifier).update((_) => size);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: const TestApp(child: AdBlockSourcesView()),
    ),
  );
  await tester.pump();
  return container;
}

void main() {
  setUpAll(() => loadAppLocalizations(const Locale('en')));

  AdBlockStatus sources() => (
    updatedAt: null,
    error: null,
    sources: [
      adBlockBuiltinSource.copyWith(count: 2),
      adBlockExtraSource.copyWith(count: 1),
    ],
  );

  testWidgets(
    'lists the built-in list, quick-added domains and source actions',
    (tester) async {
      final container = await _pump(tester, _TestAdBlockAction(sources()));

      expect(container.read(adBlockActionProvider).sources, hasLength(2));
      expect(find.text('Ad blocking sources'), findsOneWidget);
      expect(find.text('AdGuard DNS filter'), findsOneWidget);
      expect(find.text('Quick-added domains'), findsOneWidget);
      expect(find.text('2 rules'), findsOneWidget);
      expect(find.text('1 rule'), findsOneWidget);
      expect(find.text('Add subscription'), findsOneWidget);
      expect(find.text('Import local rule file'), findsOneWidget);
      expect(find.text('Export backup'), findsOneWidget);
      expect(find.text('Restore backup'), findsOneWidget);
    },
  );

  testWidgets('toggles a source', (tester) async {
    final action = _TestAdBlockAction(sources());
    final container = await _pump(tester, action);

    final switches = find.byType(Switch);
    expect(switches, findsNWidgets(2));
    await tester.tap(switches.last);
    await tester.pump();

    expect(action.enabledCalls, [(id: adBlockExtraSourceId, enabled: false)]);
    expect(container.read(adBlockActionProvider).sources.last.enabled, isFalse);
  });

  testWidgets('opens a source and lists its domains', (tester) async {
    final action = _TestAdBlockAction(
      sources(),
      domains: const {
        adBlockBuiltinSourceId: ['base.example', 'tracker.example'],
      },
    );
    await _pump(tester, action);

    await tester.tap(find.text('AdGuard DNS filter'));
    await tester.pumpAndSettle();

    expect(find.text('base.example'), findsOneWidget);
    expect(find.text('tracker.example'), findsOneWidget);
    expect(find.byTooltip('Add'), findsOneWidget);
    expect(find.byTooltip('Update'), findsOneWidget);
  });
}
