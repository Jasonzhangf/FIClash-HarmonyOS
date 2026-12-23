import 'dart:ffi' show Abi;

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/common/release_asset.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/views/about.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../helpers/host_scaffold.dart';
import '../helpers/test_app.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final previousSupport = resolveAppUpdateSupport;
    final previousAsset = resolveSelfUpdateAsset;
    final previousLaunch = launchReleasePage;
    addTearDown(() {
      resolveAppUpdateSupport = previousSupport;
      resolveSelfUpdateAsset = previousAsset;
      launchReleasePage = previousLaunch;
    });
    resolveAppUpdateSupport = () => false;
  });

  test(
    'unsupported platform never resolves an Android asset or opens a release',
    () async {
      resolveSelfUpdateAsset = () => throw StateError('asset resolver called');
      launchReleasePage = (_) => throw StateError('release launcher called');

      expect(selfUpdateAsset, isNull);
      expect(await openReleasePage('v0.9.5'), isFalse);
    },
  );

  test(
    'unsupported automatic, manual and developer checks stay idle',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final action = container.read(updateActionProvider.notifier);
      resolveSelfUpdateAsset = () => throw StateError('asset resolver called');

      expect(await action.checkUpdate(), UpdateCheckOutcome.settled);
      expect(await action.checkUpdate(user: true), UpdateCheckOutcome.settled);
      await action.testDownload();
      expect(container.read(appUpdateStateProvider), isA<UpdateIdle>());
    },
  );

  test(
    'unsupported install leaves even an injected ready state untouched',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      const ready = UpdateReady('v0.9.5', 'never-install.apk');
      container.read(appUpdateStateProvider.notifier).value = ready;

      await container.read(updateActionProvider.notifier).install();

      expect(container.read(appUpdateStateProvider), same(ready));
    },
  );

  test(
    'supported platforms retain their existing asset and launch behavior',
    () async {
      resolveAppUpdateSupport = () => true;
      final asset = selfUpdateAssetFor(Abi.androidArm64, replaceable: false)!;
      resolveSelfUpdateAsset = () => asset;
      Uri? launched;
      launchReleasePage = (uri) async {
        launched = uri;
        return true;
      };

      expect(selfUpdateAsset, asset);
      expect(await openReleasePage('v0.9.5'), isTrue);
      expect(launched?.path, endsWith('/releases/tag/v0.9.5'));
    },
  );

  testWidgets('unsupported About hides update actions and preferences', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    globalState.packageInfo = PackageInfo(
      appName: 'FlClash',
      packageName: 'test.flclash',
      version: '0.9.5',
      buildNumber: '1',
    );
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const TestApp(child: HostScaffold(body: AboutView())),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text(currentAppLocalizations.checkUpdate), findsNothing);
    expect(find.text(currentAppLocalizations.autoCheckUpdate), findsNothing);
    expect(find.text(currentAppLocalizations.updateChannel), findsNothing);
  });
}
