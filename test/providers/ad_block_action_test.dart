import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/core.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';

Future<void> _waitForExtras(AdBlockAction action, Set<String> expected) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    if (action.extras.length == expected.length &&
        action.extras.containsAll(expected)) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('extras did not load: ${action.extras}');
}

Future<void> _waitForSources(
  ProviderContainer container,
  bool Function(List<AdBlockSource> sources) ready,
) async {
  for (var attempt = 0; attempt < 200; attempt++) {
    final sources = container.read(adBlockActionProvider).sources;
    if (ready(sources)) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail(
    'sources did not load: ${container.read(adBlockActionProvider).sources}',
  );
}

class _RecordingSetupAction extends SetupAction {
  final forced = <bool>[];

  int get applies => forced.length;

  @override
  void applyProfileDebounce({bool silence = false, bool force = false}) {
    forced.add(force);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late _RecordingSetupAction setup;

  setUpAll(() => loadAppLocalizations(const Locale('en')));

  setUp(() async {
    root = Directory.systemTemp.createTempSync('ad-block-action-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    await useAppPaths(root);
    setup = _RecordingSetupAction();
  });

  Future<ProviderContainer> createContainer({
    Map<String, String> fetched = const {},
    _RecordingSetupAction? setupOverride,
  }) async {
    Future<String> fetch(String url) async {
      final content = fetched[url];
      if (content == null) {
        throw StateError('unexpected fetch: $url');
      }
      return content;
    }

    final container = ProviderContainer(
      overrides: [
        setupActionProvider.overrideWith(() => setupOverride ?? setup),
        adBlockTextFetcherProvider.overrideWithValue(fetch),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  Future<File> seedFile(String fileName, String content) async {
    final file = File(await appPath.getProviderCachePath(fileName));
    await file.writeAsStringAtomically(content);
    return file;
  }

  test('adds a domain to the extra list and the rule set', () async {
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    final extra = await seedFile(adBlockExtraFileName, 'existing.example\n');
    final container = await createContainer();

    final added = await container
        .read(adBlockActionProvider.notifier)
        .addDomain('  New.Example  ');

    expect(added, isTrue);
    expect(parseAdBlockExtra(await extra.readAsString()), [
      'existing.example',
      'new.example',
    ]);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'existing.example',
      'new.example',
    ]);
    expect(container.read(appSettingProvider).adBlock, isTrue);
    expect(setup.forced, [true]);
  });

  test('does not add the same domain twice', () async {
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    final extra = await seedFile(adBlockExtraFileName, 'existing.example\n');
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);

    await action.addDomain('ads.example');
    final extraContent = await extra.readAsString();
    final ruleSetContent = await ruleSet.readAsString();
    final addedAgain = await action.addDomain('ADS.EXAMPLE');

    expect(addedAgain, isFalse);
    expect(await extra.readAsString(), extraContent);
    expect(await ruleSet.readAsString(), ruleSetContent);
    expect(setup.applies, 1);
  });

  test('loads the extra domains when the action is built', () async {
    await seedFile(adBlockExtraFileName, 'existing.example\n');
    final container = await createContainer();

    final action = container.read(adBlockActionProvider.notifier);
    await _waitForExtras(action, {'existing.example'});

    expect(action.extras, {'existing.example'});
  });

  test(
    'hides quick-added domains when the extras source is disabled',
    () async {
      final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
      await seedFile(adBlockExtraFileName, 'ads.example\n');
      final container = await createContainer();
      final action = container.read(adBlockActionProvider.notifier);
      await _waitForExtras(action, {'ads.example'});

      expect(
        await action.setSourceEnabled(adBlockExtraSourceId, false),
        isTrue,
      );
      expect(action.extras, isEmpty);
      expect(parseAdBlockExtra(await ruleSet.readAsString()), ['base.example']);

      expect(await action.addDomain('ads.example'), isTrue);
      expect(action.extras, {'ads.example'});
      expect(parseAdBlockExtra(await ruleSet.readAsString()), [
        'base.example',
        'ads.example',
      ]);
    },
  );

  test('removes a domain from the extras and the rule set', () async {
    final ruleSet = await seedFile(
      adBlockRuleSetFileName,
      'base.example\nads.example\ntracker.example\n',
    );
    final extra = await seedFile(
      adBlockExtraFileName,
      'ads.example\nkeep.example\n',
    );
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);

    final removed = await action.removeDomain(' Ads.Example ');

    expect(removed, isTrue);
    expect(parseAdBlockExtra(await extra.readAsString()), ['keep.example']);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'tracker.example',
      'keep.example',
    ]);
    expect(action.extras, {'keep.example'});
    expect(setup.forced, [true]);
    expect(container.read(adBlockActionProvider).updatedAt, isNotNull);
  });

  test('keeps the files when the domain is not in the extras', () async {
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    final extra = await seedFile(adBlockExtraFileName, 'keep.example\n');
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);

    final removed = await action.removeDomain('missing.example');

    expect(removed, isFalse);
    expect(parseAdBlockExtra(await extra.readAsString()), ['keep.example']);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), ['base.example']);
    expect(setup.applies, 0);
  });

  test('rejects an invalid domain without writing', () async {
    await seedFile(adBlockRuleSetFileName, 'base.example\n');
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);

    final added = await action.addDomain('bad_');

    expect(added, isFalse);
    final extra = File(
      await appPath.getProviderCachePath(adBlockExtraFileName),
    );
    expect(await extra.exists(), isFalse);
    expect(container.read(appSettingProvider).adBlock, isFalse);
    expect(setup.applies, 0);
  });

  test('migrates the old rule set into the built-in source', () async {
    final ruleSet = await seedFile(
      adBlockRuleSetFileName,
      'base.example\ntracker.example\n',
    );
    final extra = await seedFile(adBlockExtraFileName, 'ads.example\n');
    final container = await createContainer();

    await _waitForSources(container, (sources) => sources.length == 2);

    final sources = container.read(adBlockActionProvider).sources;
    expect(sources.first.id, adBlockBuiltinSourceId);
    expect(sources.first.count, 2);
    expect(sources.last.id, adBlockExtraSourceId);
    expect(sources.last.count, 1);
    final builtin = File(
      await appPath.getAdBlockSourcePath(adBlockBuiltinSourceFileName),
    );
    expect(parseAdBlockExtra(await builtin.readAsString()), [
      'base.example',
      'tracker.example',
    ]);
    final stored = File(await appPath.adBlockSourcesPath);
    expect(decodeAdBlockSources(await stored.readAsString()), hasLength(2));
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'tracker.example',
    ]);
    expect(parseAdBlockExtra(await extra.readAsString()), ['ads.example']);
  });

  test('adds a subscription, caches its domains and merges it', () async {
    const url = 'https://example.com/list.txt';
    final fetched = <String, String>{url: '||sub.example^\n'};
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    final extra = await seedFile(adBlockExtraFileName, 'existing.example\n');
    final container = await createContainer(fetched: fetched);
    final action = container.read(adBlockActionProvider.notifier);

    final added = await action.addSubscription(
      name: ' My list ',
      url: ' $url ',
    );

    expect(added, isTrue);
    final sources = container.read(adBlockActionProvider).sources;
    expect(sources, hasLength(3));
    final subscription = sources.firstWhere(
      (source) => source.type == AdBlockSourceType.subscription,
    );
    expect(subscription.name, 'My list');
    expect(subscription.url, url);
    expect(subscription.count, 1);
    expect(subscription.enabled, isTrue);
    final cache = File(
      await appPath.getAdBlockSourcePath(subscription.fileName),
    );
    expect(parseAdBlockExtra(await cache.readAsString()), ['sub.example']);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'sub.example',
      'existing.example',
    ]);
    expect(parseAdBlockExtra(await extra.readAsString()), ['existing.example']);
    expect(container.read(appSettingProvider).adBlock, isTrue);
    expect(setup.forced, [true]);
  });

  test('rejects duplicate subscription names and URLs', () async {
    const url = 'https://example.com/list.txt';
    final fetched = <String, String>{url: '||sub.example^\n'};
    final container = await createContainer(fetched: fetched);
    final action = container.read(adBlockActionProvider.notifier);

    await action.addSubscription(name: 'List', url: url);
    final sameUrl = await action.addSubscription(name: 'Other', url: url);
    final sameName = await action.addSubscription(
      name: 'List',
      url: 'https://example.com/other.txt',
    );

    expect(sameUrl, isFalse);
    expect(sameName, isFalse);
    expect(container.read(adBlockActionProvider).sources, hasLength(3));
    expect(setup.applies, 1);
  });

  test('rejects a subscription without blocking domains', () async {
    const url = 'https://example.com/empty.txt';
    final container = await createContainer(fetched: {url: '! comment\n'});
    final action = container.read(adBlockActionProvider.notifier);

    final added = await action.addSubscription(name: 'Empty', url: url);

    expect(added, isFalse);
    expect(container.read(adBlockActionProvider).sources, hasLength(2));
    expect(container.read(appSettingProvider).adBlock, isFalse);
    expect(setup.applies, 0);
  });

  test('updates a subscription source individually', () async {
    const url = 'https://example.com/list.txt';
    final fetched = <String, String>{url: '||old.example^\n'};
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    final container = await createContainer(fetched: fetched);
    final action = container.read(adBlockActionProvider.notifier);

    await action.addSubscription(name: 'List', url: url);
    final subscription = container
        .read(adBlockActionProvider)
        .sources
        .firstWhere((source) => source.type == AdBlockSourceType.subscription);
    fetched[url] = '||new.example^\n';
    final updated = await action.updateSource(subscription.id);

    expect(updated, isTrue);
    final cache = File(
      await appPath.getAdBlockSourcePath(subscription.fileName),
    );
    expect(parseAdBlockExtra(await cache.readAsString()), ['new.example']);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'new.example',
    ]);
    final stored = container
        .read(adBlockActionProvider)
        .sources
        .firstWhere((source) => source.id == subscription.id);
    expect(stored.count, 1);
    expect(setup.forced, [true, true]);
  });

  test('refreshes every enabled source globally', () async {
    const url = 'https://example.com/list.txt';
    final fetched = <String, String>{
      adBlockFilterUrl: '||builtin-old.example^\n',
      url: '||sub-old.example^\n',
    };
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    await seedFile(adBlockExtraFileName, 'existing.example\n');
    final container = await createContainer(fetched: fetched);
    final action = container.read(adBlockActionProvider.notifier);

    await action.addSubscription(name: 'List', url: url);
    fetched[adBlockFilterUrl] = '||builtin-new.example^\n';
    fetched[url] = '||sub-new.example^\n';
    final refreshed = await action.refresh();

    expect(refreshed, isTrue);
    final builtin = File(
      await appPath.getAdBlockSourcePath(adBlockBuiltinSourceFileName),
    );
    expect(parseAdBlockExtra(await builtin.readAsString()), [
      'builtin-new.example',
    ]);
    final sources = container.read(adBlockActionProvider).sources;
    final subscription = sources.firstWhere(
      (source) => source.type == AdBlockSourceType.subscription,
    );
    final cache = File(
      await appPath.getAdBlockSourcePath(subscription.fileName),
    );
    expect(parseAdBlockExtra(await cache.readAsString()), ['sub-new.example']);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'builtin-new.example',
      'sub-new.example',
      'existing.example',
    ]);
    expect(
      sources.firstWhere((source) => source.id == adBlockBuiltinSourceId).count,
      1,
    );
    expect(
      sources
          .firstWhere((source) => source.type == AdBlockSourceType.subscription)
          .count,
      1,
    );
  });

  test('imports a local rule file and removes the source', () async {
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    await seedFile(adBlockExtraFileName, 'existing.example\n');
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);

    final imported = await action.importLocalFile(
      'rules.txt',
      '||a.example^\n0.0.0.0 b.example\nc.example\n',
    );

    expect(imported, isTrue);
    final source = container
        .read(adBlockActionProvider)
        .sources
        .firstWhere((source) => source.type == AdBlockSourceType.local);
    expect(source.name, 'rules');
    expect(source.count, 3);
    final cache = File(await appPath.getAdBlockSourcePath(source.fileName));
    expect(parseAdBlockExtra(await cache.readAsString()), [
      'a.example',
      'b.example',
      'c.example',
    ]);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'a.example',
      'b.example',
      'c.example',
      'existing.example',
    ]);
    final removed = await action.removeSource(source.id);

    expect(removed, isTrue);
    expect(await cache.exists(), isFalse);
    expect(
      container
          .read(adBlockActionProvider)
          .sources
          .where((item) => item.id == source.id),
      isEmpty,
    );
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'existing.example',
    ]);
  });

  test('rejects a local file without blocking domains', () async {
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);

    final imported = await action.importLocalFile('empty.txt', '! comment\n');

    expect(imported, isFalse);
    expect(container.read(adBlockActionProvider).sources, hasLength(2));
    expect(container.read(appSettingProvider).adBlock, isFalse);
  });

  test('toggles a source and edits its domains', () async {
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);

    await action.importLocalFile('rules.txt', 'a.example\nb.example\n');
    final source = container
        .read(adBlockActionProvider)
        .sources
        .firstWhere((source) => source.type == AdBlockSourceType.local);

    expect(await action.setSourceEnabled(source.id, false), isTrue);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), ['base.example']);
    expect(
      container
          .read(adBlockActionProvider)
          .sources
          .firstWhere((item) => item.id == source.id)
          .enabled,
      isFalse,
    );
    expect(await action.setSourceEnabled(source.id, true), isTrue);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'a.example',
      'b.example',
    ]);
    expect(await action.addSourceDomain(source.id, 'c.example'), isTrue);
    expect(await action.addSourceDomain(source.id, 'C.Example'), isFalse);
    expect(
      await action.editSourceDomain(source.id, 'b.example', 'd.example'),
      isTrue,
    );
    expect(await action.removeSourceDomain(source.id, 'a.example'), isTrue);
    expect(await action.domainsOfSource(source.id), ['d.example', 'c.example']);
    final cache = File(await appPath.getAdBlockSourcePath(source.fileName));
    expect(parseAdBlockExtra(await cache.readAsString()), [
      'd.example',
      'c.example',
    ]);
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'd.example',
      'c.example',
    ]);
  });

  test('re-reads a local source when updated', () async {
    final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);

    await action.importLocalFile('rules.txt', 'a.example\n');
    final source = container
        .read(adBlockActionProvider)
        .sources
        .firstWhere((source) => source.type == AdBlockSourceType.local);
    final cache = File(await appPath.getAdBlockSourcePath(source.fileName));
    await cache.writeAsStringAtomically('x.example\ny.example\n');

    final updated = await action.updateSource(source.id);

    expect(updated, isTrue);
    expect(
      container
          .read(adBlockActionProvider)
          .sources
          .firstWhere((item) => item.id == source.id)
          .count,
      2,
    );
    expect(parseAdBlockExtra(await ruleSet.readAsString()), [
      'base.example',
      'x.example',
      'y.example',
    ]);
  });

  test('backs up all sources, including disabled ones', () async {
    const subUrl = 'https://example.com/sub.txt';
    await seedFile(adBlockRuleSetFileName, 'base.example\n');
    await seedFile(adBlockExtraFileName, 'ads.example\n');
    final container = await createContainer(
      fetched: {subUrl: '||sub.example^\n'},
    );
    final action = container.read(adBlockActionProvider.notifier);

    await action.addSubscription(name: 'My Sub', url: subUrl);
    await action.importLocalFile('rules.txt', 'local.example\n');
    final local = container
        .read(adBlockActionProvider)
        .sources
        .firstWhere((source) => source.type == AdBlockSourceType.local);
    await action.setSourceEnabled(local.id, false);

    final decoded = AdBlockBackup.decode(await action.backupContent());

    expect(decoded, isNotNull);
    final entries = decoded!.entries;
    expect(entries.map((entry) => entry.source.type), [
      AdBlockSourceType.builtin,
      AdBlockSourceType.extras,
      AdBlockSourceType.subscription,
      AdBlockSourceType.local,
    ]);
    expect(entries[0].domains, isEmpty);
    expect(entries[1].domains, ['ads.example']);
    expect(entries[2].source.url, subUrl);
    expect(entries[2].domains, ['sub.example']);
    expect(entries[3].source.enabled, isFalse);
    expect(entries[3].domains, ['local.example']);
  });

  test(
    'restores structured backup without duplicating builtin or extras',
    () async {
      const subUrl = 'https://example.com/sub.txt';
      await seedFile(adBlockRuleSetFileName, 'base.example\n');
      await seedFile(adBlockExtraFileName, 'ads.example\n');
      final sourceContainer = await createContainer(
        fetched: {subUrl: '||sub.example^\n'},
      );
      final sourceAction = sourceContainer.read(adBlockActionProvider.notifier);
      await sourceAction.addSubscription(name: 'My Sub', url: subUrl);
      final sub = sourceContainer
          .read(adBlockActionProvider)
          .sources
          .firstWhere((item) => item.type == AdBlockSourceType.subscription);
      await sourceAction.setSourceEnabled(sub.id, false);
      await sourceAction.importLocalFile('rules.txt', 'local.example\n');
      final backupJson = await sourceAction.backupContent();

      // Restore onto a fresh data directory with builtin already seeded.
      final targetRoot = Directory.systemTemp.createTempSync(
        'ad-block-restore-',
      );
      addTearDown(() {
        if (targetRoot.existsSync()) targetRoot.deleteSync(recursive: true);
      });
      await useAppPaths(targetRoot);
      final targetRuleSet = await seedFile(
        adBlockRuleSetFileName,
        'base.example\n',
      );
      final targetContainer = await createContainer(
        setupOverride: _RecordingSetupAction(),
      );
      final targetAction = targetContainer.read(adBlockActionProvider.notifier);

      final restored = await targetAction.restoreBackup(
        adBlockBackupFileName,
        backupJson,
      );

      expect(restored, isTrue);
      final sources = targetContainer.read(adBlockActionProvider).sources;
      expect(sources, hasLength(4));
      expect(
        sources.where((item) => item.type == AdBlockSourceType.builtin),
        hasLength(1),
      );
      expect(
        sources.where((item) => item.type == AdBlockSourceType.extras),
        hasLength(1),
      );
      final restoredSub = sources.firstWhere(
        (item) => item.type == AdBlockSourceType.subscription,
      );
      expect(restoredSub.name, 'My Sub');
      expect(restoredSub.url, subUrl);
      expect(restoredSub.enabled, isFalse);
      expect(restoredSub.count, 1);
      final restoredLocal = sources.firstWhere(
        (item) => item.type == AdBlockSourceType.local,
      );
      expect(restoredLocal.name, 'rules');
      expect(restoredLocal.enabled, isTrue);
      expect(targetAction.extras, {'ads.example'});
      expect(parseAdBlockExtra(await targetRuleSet.readAsString()), [
        'base.example',
        'local.example',
        'ads.example',
      ]);

      // Restoring the same backup again must not duplicate any source.
      expect(
        await targetAction.restoreBackup(adBlockBackupFileName, backupJson),
        isTrue,
      );
      expect(targetContainer.read(adBlockActionProvider).sources, hasLength(4));
    },
  );

  test(
    'restores legacy flat backup without duplicating builtin or extras',
    () async {
      final ruleSet = await seedFile(adBlockRuleSetFileName, 'base.example\n');
      await seedFile(adBlockExtraFileName, 'ads.example\n');
      final container = await createContainer();
      final action = container.read(adBlockActionProvider.notifier);

      final restored = await action.restoreBackup(
        'flclash_adblock_backup.txt',
        'base.example\nads.example\ncustom.example\n',
      );

      expect(restored, isTrue);
      final sources = container.read(adBlockActionProvider).sources;
      expect(sources, hasLength(3));
      final local = sources.firstWhere(
        (item) => item.type == AdBlockSourceType.local,
      );
      expect(await action.domainsOfSource(local.id), ['custom.example']);
      expect(action.extras, {'ads.example'});
      expect(parseAdBlockExtra(await ruleSet.readAsString()), [
        'base.example',
        'custom.example',
        'ads.example',
      ]);
    },
  );

  test(
    'restores legacy flat backup with only builtin domains without adding local source',
    () async {
      await seedFile(adBlockRuleSetFileName, 'base.example\n');
      final container = await createContainer();
      final action = container.read(adBlockActionProvider.notifier);

      final restored = await action.restoreBackup(
        'flclash_adblock_backup.txt',
        'base.example\n',
      );

      expect(restored, isTrue);
      expect(container.read(adBlockActionProvider).sources, hasLength(2));
    },
  );

  test('learns the addresses a blocked domain resolved to', () async {
    await seedFile(adBlockRuleSetFileName, 'ads.example\n');
    final container = await createContainer();
    final action = container.read(adBlockActionProvider.notifier);
    await action.addDomain('ads.example');
    final ipFile = File(
      await appPath.getProviderCachePath(adBlockIpRuleSetFileName),
    );
    DnsEntry entry(String domain, List<String> answers) => DnsEntry(
      domain: domain,
      type: 'A',
      initiator: '',
      upstream: '',
      cached: false,
      answers: answers,
      rcode: 'NOERROR',
      error: '',
      delay: 1,
      time: 0,
    );

    action.observeDns([
      entry('ads.example', ['1.2.3.4', '5.6.7.8']),
      entry('other.example', ['9.9.9.9']),
      entry('sub.ads.example', ['10.0.0.1']),
    ]);
    await action.flushBlockedIps();

    expect(
      parseAdBlockIps(await ipFile.readAsString()),
      unorderedEquals(['1.2.3.4', '5.6.7.8', '10.0.0.1']),
    );
    expect(setup.applies, greaterThan(1));
  });
}
