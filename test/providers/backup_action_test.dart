import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/backup.dart';
import 'package:fl_clash/database/database.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/database.dart' show iconSetsProvider;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../helpers/database.dart';
import '../helpers/preferences.dart';

Profile _profile(int id, String label) =>
    Profile(id: id, label: label, autoUpdateDuration: Duration.zero);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database testDatabase;
  late Directory home;

  setUpAll(() async {
    await mockPreferences({'version': 1});
    loadAppLocalizations(const Locale('en'));
    home = Directory.systemTemp.createTempSync('flclash-backup-action-');
    await useAppPaths(home);
  });

  tearDownAll(() {
    if (home.existsSync()) home.deleteSync(recursive: true);
  });

  setUp(() {
    testDatabase = useTestDatabase();
  });

  // AppStateManager's listen keeps the settings alive while a restore awaits.
  ProviderContainer buildContainer() {
    final container = ProviderContainer()..listen(configProvider, (_, _) {});
    addTearDown(container.dispose);
    return container;
  }

  BackupAction actionOf(ProviderContainer container) =>
      container.read(backupActionProvider.notifier);

  Map<String, Object?> configMapOf(ProviderContainer container) =>
      jsonDecode(jsonEncode(container.read(configProvider).toJson()))
          as Map<String, Object?>;

  group('backup and restore round trip', () {
    late Directory kept;

    setUp(() {
      kept = Directory.systemTemp.createTempSync('flclash-backup-kept-');
      addTearDown(() => kept.deleteSync(recursive: true));
    });

    Set<String> workDirs() => home
        .listSync()
        .map((entity) => basename(entity.path))
        .where((name) => name.startsWith('backup'))
        .toSet();

    Future<String> backupToKept(BackupAction action) async {
      final keptPath = join(kept.path, 'kept.zip');
      final delivered = await action.backup((archivePath) async {
        File(archivePath).copySync(keptPath);
        return true;
      });
      expect(delivered, isTrue);
      return keptPath;
    }

    Future<String> archiveWith({
      List<String>? sql,
      Map<String, Object?> config = const {'version': 1},
      List<int>? bytes,
    }) async {
      final file = File(join(kept.path, backupDatabaseName));
      if (sql != null) {
        final db = Database.onFile(file);
        try {
          await db.customSelect('SELECT 1').get();
          for (final statement in sql) {
            await db.customStatement(statement);
          }
        } finally {
          await db.close();
        }
        bytes = await file.readAsBytes();
      }
      final archive = join(kept.path, 'source.zip');
      final encoder = ZipFileEncoder()..create(archive);
      encoder.addArchiveFile(
        ArchiveFile.string(configJsonName, json.encode(config)),
      );
      if (bytes != null) {
        encoder.addArchiveFile(
          ArchiveFile(backupDatabaseName, bytes.length, bytes),
        );
      }
      await encoder.close();
      return archive;
    }

    ProviderContainer targetWith(RestoreStrategy strategy) {
      final target = buildContainer();
      target
          .read(appSettingProvider.notifier)
          .update((state) => state.copyWith(restoreStrategy: strategy));
      return target;
    }

    Future<void> seedTarget() async {
      await testDatabase.profilesDao.putAll([
        _profile(9, 'Target').toCompanion(),
      ]);
    }

    Future<Database> restoreToFile(
      String source,
      RestoreStrategy strategy,
    ) async {
      final file = File(join(kept.path, 'target.sqlite'));
      final previous = database;
      database = testDatabase = Database.onFile(file);
      try {
        await seedTarget();
        await actionOf(
          targetWith(strategy),
        ).restore(RestoreOption.all, (_) async => source);
      } finally {
        await testDatabase.close();
        database = testDatabase = previous;
      }
      final reopened = Database.onFile(file);
      addTearDown(reopened.close);
      return reopened;
    }

    const script =
        "INSERT INTO scripts (id, label, last_update_time) VALUES (3, 'Good', 1)";
    const broken =
        'INSERT INTO profiles (id, type, label, url, extend_type, '
        'auto_update_duration_millis, auto_update, selected_map, unfold_set) '
        "VALUES (2, 'future', 'Future', '', 'standard', 0, 1, '{}', '[]')";

    for (final strategy in RestoreStrategy.values) {
      for (final (name, sql) in <(String, List<String>?)>[
        ('no database', null),
        ('empty database', []),
        ('old empty database', ['PRAGMA user_version = 26']),
        ('one script', [script]),
        ('all rows unreadable', [broken]),
        ('unreadable profile and readable script', [broken, script]),
      ]) {
        test('restore $name with ${strategy.name}', () async {
          final source = await archiveWith(sql: sql);
          final reopened = await restoreToFile(source, strategy);
          final replace =
              strategy == RestoreStrategy.override &&
              sql != null &&
              !sql.contains(broken);
          expect(
            await reopened.profilesDao.ids().get(),
            replace ? isEmpty : [9],
          );
          expect(
            await reopened.scriptsDao.ids().get(),
            sql?.contains(script) == true ? [3] : isEmpty,
          );
        });
      }
    }

    test('a skipped row keeps the target and merges readable peers', () async {
      final source = await archiveWith(
        sql: [broken, broken.replaceFirst("2, 'future'", "4, 'file'")],
      );
      await seedTarget();
      await actionOf(
        targetWith(RestoreStrategy.override),
      ).restore(RestoreOption.all, (_) async => source);
      expect(
        await testDatabase.profilesDao.ids().get(),
        unorderedEquals([4, 9]),
      );
    });

    test(
      'legacy rows merge even when the target requests replacement',
      () async {
        final source = await archiveWith(
          config: const {
            'scripts': [
              {'id': 'old', 'label': 'Old', 'content': 'function main() {}'},
            ],
          },
        );
        await seedTarget();
        await actionOf(
          targetWith(RestoreStrategy.override),
        ).restore(RestoreOption.all, (_) async => source);
        expect(await testDatabase.profilesDao.ids().get(), [9]);
        expect(
          (await testDatabase.scriptsDao.query().get()).single.label,
          'Old',
        );
      },
    );

    for (final (name, sql, bytes) in <(String, List<String>?, List<int>?)>[
      ('truncated', null, [1, 2, 3]),
      ('uninitialized', ['PRAGMA user_version = 0'], null),
      (
        'invalid rule',
        ["INSERT INTO rules (id, rule_action) VALUES (1, 'FUTURE')"],
        null,
      ),
    ]) {
      test('rejects $name before changing the target', () async {
        final source = await archiveWith(sql: sql, bytes: bytes);
        await seedTarget();
        final file = File(await appPath.getProfilePath('9'))
          ..createSync(recursive: true)
          ..writeAsStringSync('kept');
        final target = targetWith(RestoreStrategy.override);
        target.read(excludeSSIDsProvider.notifier).value = ['keep'];
        await expectLater(
          actionOf(target).restore(RestoreOption.all, (_) async => source),
          throwsA(anything),
        );
        expect(await testDatabase.profilesDao.ids().get(), [9]);
        expect(file.readAsStringSync(), 'kept');
        expect(target.read(excludeSSIDsProvider), ['keep']);
      });
    }

    const oldSet = IconSet(id: 7, name: 'Kept');
    const remote = IconSet(
      id: 8,
      name: 'Subscription',
      order: 2,
      url: 'https://example.invalid/icons.json',
      icons: [IconSetIcon(name: 'Foo', url: 'https://example.invalid/foo.png')],
    );
    test(
      'local and subscribed icon sets survive a full backup and reopen',
      () async {
        final source = buildContainer();
        final subscription = source.listen(iconSetsProvider, (_, _) {});
        await source.read(iconSetsProvider.future);
        await source
            .read(iconSetsActionProvider.notifier)
            .importContent(
              'Local.json',
              '{"icons":[{"name":"Test.png","url":"https://example.invalid/test.png"}]}',
            );
        final stored = testDatabase.iconSetsDao.query();
        final local = (await stored.watch().firstWhere(
          (rows) => rows.isNotEmpty,
        )).single;
        expect(local.name, 'Local');
        expect(local.icons.single.name, 'Test.png');
        expect(local.lastUpdateTime, isNotNull);
        subscription.close();
        await testDatabase.iconSetsDao.putAll([remote.toCompanion()]);
        final before = await stored.get();
        final archive = await backupToKept(actionOf(source));
        final reopened = await restoreToFile(archive, RestoreStrategy.override);
        expect(await reopened.iconSetsDao.query().get(), before);
      },
    );

    const insertSet =
        "INSERT INTO icon_sets (id, name, url, icons) VALUES (8, 'Updated', '', '[]')";
    for (final (name, sql, option, strategy, expected)
        in <
          (String, List<String>, RestoreOption, RestoreStrategy, List<String>)
        >[
          (
            'missing table',
            ['DROP TABLE icon_sets', 'PRAGMA user_version = 16'],
            RestoreOption.all,
            RestoreStrategy.override,
            ['Subscription', 'Kept'],
          ),
          (
            'rewound version',
            [insertSet, 'PRAGMA user_version = 16'],
            RestoreOption.all,
            RestoreStrategy.override,
            ['Updated'],
          ),
          ('empty table', [], RestoreOption.all, RestoreStrategy.override, []),
          (
            'empty merge',
            [],
            RestoreOption.all,
            RestoreStrategy.compatible,
            ['Subscription', 'Kept'],
          ),
          (
            'profiles only',
            [insertSet],
            RestoreOption.onlyProfiles,
            RestoreStrategy.override,
            ['Subscription', 'Kept'],
          ),
          (
            'merge by id',
            [insertSet],
            RestoreOption.all,
            RestoreStrategy.compatible,
            ['Kept', 'Updated'],
          ),
          (
            'replace',
            [insertSet],
            RestoreOption.all,
            RestoreStrategy.override,
            ['Updated'],
          ),
        ]) {
      test('restore icons with $name', () async {
        final archive = await archiveWith(sql: sql);
        await testDatabase.iconSetsDao.putAll([
          oldSet.toCompanion(),
          remote.toCompanion(),
        ]);
        await actionOf(
          targetWith(strategy),
        ).restore(option, (_) async => archive);
        expect(
          (await testDatabase.iconSetsDao.query().get()).map(
            (item) => item.name,
          ),
          expected,
        );
      });
    }

    test('an unreadable icon set guards all tables against deletion', () async {
      final archive = await archiveWith(
        sql: [
          insertSet,
          "INSERT INTO icon_sets (id, name, url, icons) VALUES (4, 'Broken', '', '{')",
        ],
      );
      await seedTarget();
      await testDatabase.iconSetsDao.putAll([oldSet.toCompanion()]);
      await actionOf(
        targetWith(RestoreStrategy.override),
      ).restore(RestoreOption.all, (_) async => archive);
      expect(await testDatabase.profilesDao.ids().get(), [9]);
      expect(
        (await testDatabase.iconSetsDao.query().get()).map((item) => item.id),
        [7, 8],
      );
    });

    test('an aborted restore rolls the icon replacement back', () async {
      final archive = await archiveWith(sql: [insertSet, script]);
      await seedTarget();
      await testDatabase.iconSetsDao.putAll([oldSet.toCompanion()]);
      await testDatabase.customStatement(
        "CREATE TRIGGER fail BEFORE INSERT ON scripts BEGIN SELECT RAISE(ABORT, 'stop'); END",
      );
      await expectLater(
        actionOf(
          targetWith(RestoreStrategy.override),
        ).restore(RestoreOption.all, (_) async => archive),
        throwsA(predicate((error) => error.toString().contains('stop'))),
      );
      expect(await testDatabase.profilesDao.ids().get(), [9]);
      expect(await testDatabase.iconSetsDao.query().get(), [oldSet]);
    });

    test('a settings archive skips module checks and file cleanup', () async {
      final archive = await archiveWith(
        config: const {
          'version': 1,
          'excludeSSIDs': ['from backup'],
        },
      );
      final module = MitmModule(
        id: 19,
        name: 'Missing file',
        lastUpdateTime: DateTime(2026),
      );
      await testDatabase.mitmModulesDao.putAll([module.toCompanion()]);
      final file =
          File(join(await appPath.mitmModulesDirPath, 'unlisted.sgmodule'))
            ..createSync(recursive: true)
            ..writeAsStringSync('kept');
      addTearDown(() => file.safeDelete());
      final target = targetWith(RestoreStrategy.override);
      await actionOf(target).restore(RestoreOption.all, (_) async => archive);
      expect(file.existsSync(), isTrue);
      expect(await testDatabase.mitmModulesDao.query().get(), [module]);
      expect(target.read(excludeSSIDsProvider), ['from backup']);
    });

    test('restores the rows, files and settings a backup carries', () async {
      await testDatabase.profilesDao.putAll([
        _profile(1, 'Backed up').toCompanion(0),
      ]);
      final profileFile = File(await appPath.getProfilePath('1'))
        ..createSync(recursive: true)
        ..writeAsStringSync('proxies: []');
      final source = buildContainer();
      source.read(excludeSSIDsProvider.notifier).value = ['home-wifi'];
      final archivePath = await backupToKept(actionOf(source));

      await testDatabase.delete(testDatabase.profiles).go();
      profileFile.deleteSync();
      final target = buildContainer();
      final restored = await actionOf(
        target,
      ).restore(RestoreOption.all, (_) async => archivePath);

      expect(restored, isTrue);
      final stored = await testDatabase.profilesDao.query().get();
      expect(stored.map((item) => item.label), ['Backed up']);
      expect(profileFile.readAsStringSync(), 'proxies: []');
      expect(target.read(excludeSSIDsProvider), ['home-wifi']);
      expect(workDirs(), isEmpty);
    });

    test('carries the ad blocking sources and rule files', () async {
      final adBlockDir = Directory(await appPath.adBlockDirPath)
        ..createSync(recursive: true);
      final sourcesContent = encodeAdBlockSources([
        adBlockBuiltinSource,
        adBlockExtraSource,
      ]);
      final sourcesFile = File(join(adBlockDir.path, adBlockSourcesFileName))
        ..writeAsStringSync(sourcesContent);
      final builtinFile = File(
        join(adBlockDir.path, adBlockBuiltinSourceFileName),
      )..writeAsStringSync('ads.test\n');
      final ruleSetFile =
          File(await appPath.getProviderCachePath(adBlockRuleSetFileName))
            ..createSync(recursive: true)
            ..writeAsStringSync('ads.test\n');
      final extraFile = File(
        await appPath.getProviderCachePath(adBlockExtraFileName),
      )..writeAsStringSync('extra.test\n');

      final archivePath = await backupToKept(actionOf(buildContainer()));
      for (final file in [sourcesFile, builtinFile, ruleSetFile, extraFile]) {
        file.deleteSync();
      }
      final target = buildContainer();
      final restored = await actionOf(
        target,
      ).restore(RestoreOption.all, (_) async => archivePath);

      expect(restored, isTrue);
      final restoredSources = decodeAdBlockSources(
        sourcesFile.readAsStringSync(),
      );
      expect(restoredSources, isNotNull);
      expect(restoredSources!.map((source) => source.id), [
        adBlockBuiltinSourceId,
        adBlockExtraSourceId,
      ]);
      expect(restoredSources.map((source) => source.type), [
        AdBlockSourceType.builtin,
        AdBlockSourceType.extras,
      ]);
      expect(restoredSources.map((source) => source.fileName), [
        adBlockBuiltinSourceFileName,
        adBlockExtraFileName,
      ]);
      expect(restoredSources.every((source) => source.enabled), isTrue);
      // The restored caches are the truth the sources file is rebuilt from.
      expect(restoredSources.map((source) => source.count), [1, 1]);
      expect(builtinFile.readAsStringSync(), 'ads.test\n');
      // A merge rebuilds the rule set from the sources that are here now, so
      // it carries the extras as well as the built-in list.
      expect(ruleSetFile.readAsStringSync(), 'ads.test\nextra.test\n');
      expect(extraFile.readAsStringSync(), 'extra.test\n');
    });

    test(
      'a compatible restore merges ad block sources instead of replacing them',
      () async {
        final adBlockDir = Directory(await appPath.adBlockDirPath)
          ..createSync(recursive: true);
        final sourcesFile = File(join(adBlockDir.path, adBlockSourcesFileName))
          ..writeAsStringSync(
            encodeAdBlockSources([
              adBlockBuiltinSource.copyWith(count: 1),
              adBlockExtraSource.copyWith(count: 1),
            ]),
          );
        File(
          join(adBlockDir.path, adBlockBuiltinSourceFileName),
        ).writeAsStringSync('ads.test\n');
        final extraFile = File(
          await appPath.getProviderCachePath(adBlockExtraFileName),
        )..writeAsStringSync('extra.test\n');

        final archivePath = await backupToKept(actionOf(buildContainer()));

        // The target keeps a source the archive does not carry.
        const mine = AdBlockSource(
          id: 'mine',
          type: AdBlockSourceType.local,
          name: 'Mine',
          fileName: 'flclash_ad_block_source_mine.txt',
        );
        final mineFile = File(join(adBlockDir.path, mine.fileName))
          ..writeAsStringSync('mine.test\n');
        sourcesFile.writeAsStringSync(
          encodeAdBlockSources([
            adBlockBuiltinSource.copyWith(count: 1),
            mine.copyWith(count: 1),
            adBlockExtraSource.copyWith(count: 1),
          ]),
        );

        final target = buildContainer();
        final restored = await actionOf(
          target,
        ).restore(RestoreOption.all, (_) async => archivePath);

        expect(restored, isTrue);
        final sources = decodeAdBlockSources(sourcesFile.readAsStringSync());
        expect(sources, isNotNull);
        expect(sources!.map((source) => source.id), [
          adBlockBuiltinSourceId,
          'mine',
          adBlockExtraSourceId,
        ]);
        // The archive's sources and the local one all reach the merged list.
        expect(mineFile.readAsStringSync(), 'mine.test\n');
        final ruleSet = parseAdBlockExtra(
          await File(
            await appPath.getProviderCachePath(adBlockRuleSetFileName),
          ).readAsString(),
        );
        expect(ruleSet, containsAll(['ads.test', 'mine.test', 'extra.test']));
        expect(extraFile.readAsStringSync(), 'extra.test\n');
      },
    );

    test('an onlyProfiles restore leaves the ad block sources alone', () async {
      final adBlockDir = Directory(await appPath.adBlockDirPath)
        ..createSync(recursive: true);
      final sourcesFile = File(join(adBlockDir.path, adBlockSourcesFileName));
      final builtinFile = File(
        join(adBlockDir.path, adBlockBuiltinSourceFileName),
      )..writeAsStringSync('ads.test\n');
      final extraFile = File(
        await appPath.getProviderCachePath(adBlockExtraFileName),
      )..writeAsStringSync('extra.test\n');

      final archivePath = await backupToKept(actionOf(buildContainer()));

      // The target's own list, a source the archive does not carry.
      const mine = AdBlockSource(
        id: 'mine',
        type: AdBlockSourceType.local,
        name: 'Mine',
        fileName: 'flclash_ad_block_source_mine.txt',
      );
      final mineFile = File(join(adBlockDir.path, mine.fileName))
        ..writeAsStringSync('mine.test\n');
      final mineSources = encodeAdBlockSources([
        adBlockBuiltinSource.copyWith(count: 1),
        mine.copyWith(count: 1),
        adBlockExtraSource.copyWith(count: 1),
      ]);
      sourcesFile.writeAsStringSync(mineSources);
      builtinFile.writeAsStringSync('mine-ads.test\n');
      extraFile.writeAsStringSync('mine-extra.test\n');

      final target = targetWith(RestoreStrategy.override);
      final restored = await actionOf(
        target,
      ).restore(RestoreOption.onlyProfiles, (_) async => archivePath);

      expect(restored, isTrue);
      expect(sourcesFile.readAsStringSync(), mineSources);
      expect(builtinFile.readAsStringSync(), 'mine-ads.test\n');
      expect(extraFile.readAsStringSync(), 'mine-extra.test\n');
      expect(mineFile.readAsStringSync(), 'mine.test\n');
    });

    test(
      'override restore removes stale ad block files and reloads consistent sources',
      () async {
        final adBlockDir = Directory(await appPath.adBlockDirPath)
          ..createSync(recursive: true);
        const subSource = AdBlockSource(
          id: 'sub1',
          type: AdBlockSourceType.subscription,
          name: 'Sub 1',
          url: 'https://example.com/sub1.txt',
          fileName: 'flclash_ad_block_source_sub1.txt',
          count: 1,
        );
        final sourcesContent = encodeAdBlockSources([
          adBlockBuiltinSource.copyWith(count: 1),
          subSource,
          adBlockExtraSource.copyWith(count: 1),
        ]);
        final sourcesFile = File(join(adBlockDir.path, adBlockSourcesFileName))
          ..writeAsStringSync(sourcesContent);
        final builtinFile = File(
          join(adBlockDir.path, adBlockBuiltinSourceFileName),
        )..writeAsStringSync('base.test\n');
        final subFile = File(join(adBlockDir.path, subSource.fileName))
          ..writeAsStringSync('sub.test\n');
        final ruleSetFile =
            File(await appPath.getProviderCachePath(adBlockRuleSetFileName))
              ..createSync(recursive: true)
              ..writeAsStringSync('base.test\nsub.test\nextra.test\n');
        final extraFile = File(
          await appPath.getProviderCachePath(adBlockExtraFileName),
        )..writeAsStringSync('extra.test\n');

        final archivePath = await backupToKept(actionOf(buildContainer()));

        // Mutate target with a stale local source before override restore.
        final staleFile = File(
          join(adBlockDir.path, 'flclash_ad_block_source_stale.txt'),
        )..writeAsStringSync('stale.test\n');
        sourcesFile.writeAsStringSync(
          encodeAdBlockSources([adBlockBuiltinSource, adBlockExtraSource]),
        );
        subFile.deleteSync();
        ruleSetFile.deleteSync();
        extraFile.writeAsStringSync('old-extra.test\n');

        final target = targetWith(RestoreStrategy.override);
        final restored = await actionOf(
          target,
        ).restore(RestoreOption.all, (_) async => archivePath);

        expect(restored, isTrue);
        expect(staleFile.existsSync(), isFalse);
        expect(subFile.readAsStringSync(), 'sub.test\n');
        expect(builtinFile.readAsStringSync(), 'base.test\n');
        expect(extraFile.readAsStringSync(), 'extra.test\n');
        expect(target.read(adBlockActionProvider).sources.map((s) => s.id), [
          adBlockBuiltinSourceId,
          'sub1',
          adBlockExtraSourceId,
        ]);
        expect(target.read(adBlockActionProvider.notifier).extras, {
          'extra.test',
        });
      },
    );

    test(
      'override restore of legacy ad block cache drops stale sources metadata',
      () async {
        final adBlockDir = Directory(await appPath.adBlockDirPath)
          ..createSync(recursive: true);
        final sourcesFile = File(join(adBlockDir.path, adBlockSourcesFileName))
          ..writeAsStringSync(
            encodeAdBlockSources([
              adBlockBuiltinSource.copyWith(enabled: false),
              adBlockExtraSource,
            ]),
          );
        final ruleSetFile =
            File(await appPath.getProviderCachePath(adBlockRuleSetFileName))
              ..createSync(recursive: true)
              ..writeAsStringSync('legacy-base.test\nlegacy-extra.test\n');
        final extraFile = File(
          await appPath.getProviderCachePath(adBlockExtraFileName),
        )..writeAsStringSync('legacy-extra.test\n');

        // Build an archive that only carries the legacy ruleSet and extra files.
        final archive = join(kept.path, 'legacy-adblock.zip');
        final dbFile = File(join(kept.path, 'legacy-db.sqlite'));
        final db = Database.onFile(dbFile);
        await db.customSelect('SELECT 1').get();
        await db.close();
        final encoder = ZipFileEncoder()..create(archive);
        encoder.addArchiveFile(
          ArchiveFile.string(configJsonName, json.encode({'version': 1})),
        );
        await encoder.addFile(dbFile, backupDatabaseName);
        await encoder.addFile(ruleSetFile, BackupEntries.adBlockRuleSet);
        await encoder.addFile(extraFile, BackupEntries.adBlockExtra);
        await encoder.close();

        // Target has stale sources.json; override restore should migrate legacy.
        ruleSetFile.writeAsStringSync('stale.test\n');
        extraFile.writeAsStringSync('stale-extra.test\n');
        expect(sourcesFile.existsSync(), isTrue);

        final target = targetWith(RestoreStrategy.override);
        final restored = await actionOf(
          target,
        ).restore(RestoreOption.all, (_) async => archive);

        expect(restored, isTrue);
        final sources = target.read(adBlockActionProvider).sources;
        expect(sources.map((s) => s.id), [
          adBlockBuiltinSourceId,
          adBlockExtraSourceId,
        ]);
        expect(sources.first.enabled, isTrue);
        expect(sources.first.count, 1);
        expect(target.read(adBlockActionProvider.notifier).extras, {
          'legacy-extra.test',
        });
      },
    );

    test('brings back the attachments of local modules and leaves other '
        'files to the Core', () async {
      final module = MitmModule(
        id: 9,
        name: 'Mine',
        resources: const {'own.json': 'own.json'},
        lastUpdateTime: DateTime(2026),
      );
      await testDatabase.mitmModulesDao.putAll([module.toCompanion()]);
      File(join(home.path, 'mitm', 'modules', module.fileName))
        ..createSync(recursive: true)
        ..writeAsStringSync('[Map Local]\n^https://a data="own.json"\n');
      final resources = join(home.path, 'mitm', 'resources');
      final own = File(join(resources, 'own.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync('{}');
      final archivePath = await backupToKept(actionOf(buildContainer()));

      own.deleteSync();
      final stale = File(join(resources, 'stale.json'))..writeAsStringSync('');
      final target = buildContainer();
      final restored = await actionOf(
        target,
      ).restore(RestoreOption.all, (_) async => archivePath);

      expect(restored, isTrue);
      expect(own.readAsStringSync(), '{}');
      expect(stale.existsSync(), isTrue);
    });

    test('removes the work directory when delivery fails', () async {
      final container = buildContainer();

      await expectLater(
        actionOf(
          container,
        ).backup((_) async => throw const SocketException('offline')),
        throwsA(isA<SocketException>()),
      );

      expect(workDirs(), isEmpty);
    });

    test('a cancelled fetch changes nothing', () async {
      final container = buildContainer();

      final restored = await actionOf(
        container,
      ).restore(RestoreOption.all, (_) async => null);

      expect(restored, isFalse);
    });

    test('an unreadable archive is reported and changes nothing', () async {
      await testDatabase.profilesDao.putAll([
        _profile(9, 'Pre-existing').toCompanion(0),
      ]);
      final bogus = File(join(kept.path, 'bogus.zip'))
        ..writeAsStringSync('not a zip');
      final container = buildContainer();

      await expectLater(
        actionOf(container).restore(RestoreOption.all, (_) async => bogus.path),
        throwsA(
          isA<MessageException>().having(
            (error) => error.message,
            'message',
            currentAppLocalizations.invalidBackupFile,
          ),
        ),
      );

      final stored = await testDatabase.profilesDao.query().get();
      expect(stored.map((item) => item.label), ['Pre-existing']);
      expect(workDirs(), isEmpty);
    });

    test(
      'an archive with too many entries reports the specific limit',
      () async {
        final tooMany = join(kept.path, 'many.zip');
        final encoder = ZipFileEncoder()..create(tooMany);
        encoder.addArchiveFile(
          ArchiveFile.string(configJsonName, json.encode({'version': 1})),
        );
        for (var i = 0; i < maxBackupEntries; i++) {
          encoder.addArchiveFile(
            ArchiveFile.bytes('profiles/$i.yaml', const []),
          );
        }
        await encoder.close();
        final container = buildContainer();

        await expectLater(
          actionOf(container).restore(RestoreOption.all, (_) async => tooMany),
          throwsA(
            isA<MessageException>().having(
              (error) => error.message,
              'message',
              currentAppLocalizations.backupTooManyFiles(maxBackupEntries),
            ),
          ),
        );
        expect(workDirs(), isEmpty);
      },
    );

    test('an entry that inflates past its declared size is refused', () async {
      const declared = 16;
      final lying = join(kept.path, 'lying.zip');
      final encoder = ZipFileEncoder()..create(lying);
      encoder.addArchiveFile(
        ArchiveFile.string(configJsonName, json.encode({'version': 1})),
      );
      encoder.addArchiveFile(
        ArchiveFile.bytes('profiles/1.yaml', Uint8List(1 << 20)),
      );
      await encoder.close();
      final bytes = File(lying).readAsBytesSync();
      final view = ByteData.sublistView(bytes);
      for (var i = 0; i + 4 <= bytes.length; i++) {
        final signature = view.getUint32(i, Endian.little);
        final sizeAt = switch (signature) {
          0x04034b50 => i + 22,
          0x02014b50 => i + 24,
          _ => null,
        };
        if (sizeAt != null &&
            view.getUint32(sizeAt, Endian.little) == 1 << 20) {
          view.setUint32(sizeAt, declared, Endian.little);
        }
      }
      File(lying).writeAsBytesSync(bytes);
      final container = buildContainer();

      await expectLater(
        actionOf(container).restore(RestoreOption.all, (_) async => lying),
        throwsA(
          isA<MessageException>().having(
            (error) => error.message,
            'message',
            currentAppLocalizations.invalidBackupFile,
          ),
        ),
      );
      expect(workDirs(), isEmpty);
    });

    test('removes the staging an earlier version left behind', () async {
      final legacyArchive = File(join(home.path, 'backup.zip'))
        ..writeAsStringSync('stale');
      final legacyStaging = Directory(join(home.path, 'restore'))..createSync();
      final container = buildContainer();

      await actionOf(container).restore(RestoreOption.all, (_) async => null);

      expect(legacyArchive.existsSync(), isFalse);
      expect(legacyStaging.existsSync(), isFalse);
    });
  });

  group('applyRestore writes the database', () {
    test('inserts the profiles the backup carries', () async {
      final container = buildContainer();

      await actionOf(container).applyRestore(
        MigrationData(
          snapshot: DatabaseSnapshot(
            complete: true,
            profiles: [_profile(1, 'From backup')],
          ),
        ),
        RestoreOption.onlyProfiles,
      );

      final stored = await testDatabase.profilesDao.query().get();
      expect(stored.map((item) => item.label), ['From backup']);
    });

    test('an override restore drops profiles the backup omits', () async {
      final container = buildContainer();
      await testDatabase.profilesDao.putAll([
        _profile(9, 'Pre-existing').toCompanion(0),
      ]);
      container
          .read(appSettingProvider.notifier)
          .update(
            (state) =>
                state.copyWith(restoreStrategy: RestoreStrategy.override),
          );

      await actionOf(container).applyRestore(
        MigrationData(
          snapshot: DatabaseSnapshot(
            complete: true,
            profiles: [_profile(1, 'From backup')],
          ),
        ),
        RestoreOption.onlyProfiles,
      );

      final stored = await testDatabase.profilesDao.query().get();
      expect(stored.map((item) => item.label), ['From backup']);
    });

    test('a compatible restore keeps profiles the backup omits', () async {
      final container = buildContainer();
      await testDatabase.profilesDao.putAll([
        _profile(9, 'Pre-existing').toCompanion(0),
      ]);
      container
          .read(appSettingProvider.notifier)
          .update(
            (state) =>
                state.copyWith(restoreStrategy: RestoreStrategy.compatible),
          );

      await actionOf(container).applyRestore(
        MigrationData(
          snapshot: DatabaseSnapshot(
            complete: true,
            profiles: [_profile(1, 'From backup')],
          ),
        ),
        RestoreOption.onlyProfiles,
      );

      final stored = await testDatabase.profilesDao.query().get();
      expect(stored.map((item) => item.label).toSet(), {
        'Pre-existing',
        'From backup',
      });
    });

    test('a restore drops the cache of a provider it replaced', () async {
      const dropped = ClashProvider(
        id: 5,
        label: 'Dropped',
        url: 'https://example.com/dropped.yaml',
      );
      const kept = ClashProvider(id: 6, label: 'Kept');
      await testDatabase.clashProvidersDao.putAll(
        [dropped, kept].map((item) => item.toCompanion()),
      );
      for (final path in [
        await dropped.path,
        await dropped.legacyCompiledPath,
        await kept.path,
      ]) {
        File(path).createSync(recursive: true);
      }
      final container = buildContainer();
      container
          .read(appSettingProvider.notifier)
          .update(
            (state) =>
                state.copyWith(restoreStrategy: RestoreStrategy.override),
          );

      await actionOf(container).applyRestore(
        const MigrationData(
          snapshot: DatabaseSnapshot(complete: true, clashProviders: [kept]),
        ),
        RestoreOption.onlyProfiles,
      );

      expect(File(await dropped.path).existsSync(), isFalse);
      expect(File(await dropped.legacyCompiledPath).existsSync(), isFalse);
      expect(File(await kept.path).existsSync(), isTrue);
    });

    test('rows that fail to restore take their files back out', () async {
      final replaced = File(await appPath.getProfilePath('41'))
        ..createSync(recursive: true)
        ..writeAsStringSync('current');
      final added = File(await appPath.getProfilePath('42'));
      final staging = Directory.systemTemp.createTempSync('flclash-staging-');
      addTearDown(() => staging.deleteSync(recursive: true));
      for (final id in [41, 42]) {
        File(BackupEntries.resolve(staging.path, BackupEntries.profile(id)))
          ..createSync(recursive: true)
          ..writeAsStringSync('from backup');
      }
      await testDatabase.customStatement(
        'CREATE TRIGGER refuse_profiles BEFORE INSERT ON profiles '
        "BEGIN SELECT RAISE(ABORT, 'refused'); END",
      );

      await expectLater(
        actionOf(buildContainer()).applyRestore(
          MigrationData(
            snapshot: DatabaseSnapshot(
              complete: true,
              profiles: [_profile(41, 'One'), _profile(42, 'Two')],
            ),
          ),
          RestoreOption.onlyProfiles,
          stagingDirPath: staging.path,
        ),
        throwsA(anything),
      );

      expect(replaced.readAsStringSync(), 'current');
      expect(added.existsSync(), isFalse);
    });

    test('a backup carrying only proxy groups still writes them', () async {
      await testDatabase.profiles.put(
        const Profile(id: 7, autoUpdateDuration: Duration.zero).toCompanion(),
      );
      final container = buildContainer();

      await actionOf(container).applyRestore(
        const MigrationData(
          snapshot: DatabaseSnapshot(
            complete: true,
            proxyGroups: [
              ProxyGroup(
                id: 1,
                profileId: 7,
                name: 'Selector',
                type: GroupType.Selector,
              ),
            ],
          ),
        ),
        RestoreOption.onlyProfiles,
      );

      final stored = await testDatabase.proxyGroupsDao.query(7).get();
      expect(stored.map((item) => item.name), ['Selector']);
    });
  });

  group('applyRestore writes the settings providers', () {
    test('restores every settings provider the config carries', () async {
      final source = buildContainer();
      source
          .read(appSettingProvider.notifier)
          .update((state) => state.copyWith(autoLaunch: true));
      source.read(currentProfileIdProvider.notifier).value = 42;
      source
          .read(patchClashConfigProvider.notifier)
          .update((state) => state.copyWith(mixedPort: 7899));
      final configMap = configMapOf(source);

      final target = buildContainer();
      await actionOf(
        target,
      ).applyRestore(MigrationData(configMap: configMap), RestoreOption.all);

      expect(target.read(currentProfileIdProvider), 42);
      expect(target.read(appSettingProvider).autoLaunch, isTrue);
      expect(target.read(patchClashConfigProvider).mixedPort, 7899);
    });

    test(
      'a backup holding a mixed port of 0 restores the default and says so',
      () async {
        final configMap = configMapOf(buildContainer());
        (configMap['patchClashConfig']! as Map<String, Object?>)['mixed-port'] =
            0;
        final banners = <String>[];
        final print = debugPrint;
        debugPrint = (message, {wrapWidth}) => banners.add(message ?? '');
        addTearDown(() => debugPrint = print);
        final target = buildContainer();
        target
            .read(patchClashConfigProvider.notifier)
            .update((state) => state.copyWith(mixedPort: 7899));

        await actionOf(
          target,
        ).applyRestore(MigrationData(configMap: configMap), RestoreOption.all);

        expect(
          target.read(patchClashConfigProvider).mixedPort,
          defaultMixedPort,
        );
        expect(
          banners,
          contains(
            '[APP] banner: The mixed port cannot be 0, so it was set back to 7890',
          ),
        );
      },
    );

    test('keeps the bound WebDAV account when the backup has none', () async {
      final configMap = configMapOf(buildContainer());
      const dav = DAVProps(uri: 'https://dav.example', user: 'me');
      final target = buildContainer();
      target.read(davSettingProvider.notifier).value = dav;

      await actionOf(
        target,
      ).applyRestore(MigrationData(configMap: configMap), RestoreOption.all);

      expect(target.read(davSettingProvider), dav);
    });

    test('keeps the picked apps when the backup lists none', () async {
      final configMap = configMapOf(buildContainer());
      const picked = AccessControlProps(
        enable: true,
        mode: AccessControlMode.acceptSelected,
        acceptList: ['com.example.browser'],
      );
      final target = buildContainer();
      target
          .read(vpnSettingProvider.notifier)
          .update((state) => state.copyWith(accessControlProps: picked));

      await actionOf(
        target,
      ).applyRestore(MigrationData(configMap: configMap), RestoreOption.all);

      expect(target.read(vpnSettingProvider).accessControlProps, picked);
    });

    test('takes the apps a backup lists from another phone', () async {
      const listed = AccessControlProps(
        enable: true,
        rejectList: ['com.example.bank'],
      );
      final source = buildContainer();
      source
          .read(vpnSettingProvider.notifier)
          .update((state) => state.copyWith(accessControlProps: listed));
      final configMap = configMapOf(source);
      final target = buildContainer();
      target
          .read(vpnSettingProvider.notifier)
          .update(
            (state) => state.copyWith(
              accessControlProps: const AccessControlProps(
                acceptList: ['com.example.browser'],
              ),
            ),
          );

      await actionOf(
        target,
      ).applyRestore(MigrationData(configMap: configMap), RestoreOption.all);

      expect(target.read(vpnSettingProvider).accessControlProps, listed);
    });

    test('leaves the settings untouched for an onlyProfiles restore', () async {
      final source = buildContainer();
      source.read(currentProfileIdProvider.notifier).value = 42;
      final configMap = configMapOf(source);

      final target = buildContainer();
      final before = target.read(currentProfileIdProvider);

      await actionOf(target).applyRestore(
        MigrationData(
          configMap: configMap,
          snapshot: DatabaseSnapshot(
            complete: true,
            profiles: [_profile(1, 'P')],
          ),
        ),
        RestoreOption.onlyProfiles,
      );

      expect(target.read(currentProfileIdProvider), before);
      expect(await testDatabase.profilesDao.query().get(), hasLength(1));
    });

    test('a backup without a config still restores the database', () async {
      final container = buildContainer();
      final before = container.read(currentProfileIdProvider);

      await actionOf(container).applyRestore(
        MigrationData(
          snapshot: DatabaseSnapshot(
            complete: true,
            profiles: [_profile(1, 'P')],
          ),
        ),
        RestoreOption.all,
      );

      expect(container.read(currentProfileIdProvider), before);
      expect(await testDatabase.profilesDao.query().get(), hasLength(1));
    });
  });

  group('a config with unreadable values', () {
    test('restores the rest without keeping a dropped profile', () async {
      final container = buildContainer();
      await testDatabase.profilesDao.putAll([
        _profile(9, 'Pre-existing').toCompanion(0),
      ]);
      container.read(currentProfileIdProvider.notifier).value = 9;
      container
          .read(appSettingProvider.notifier)
          .update(
            (state) =>
                state.copyWith(restoreStrategy: RestoreStrategy.override),
          );

      await actionOf(container).applyRestore(
        MigrationData(
          configMap: const {
            'currentProfileId': 'not an int',
            'appSettingProps': {'hideIp': true},
          },
          snapshot: DatabaseSnapshot(
            complete: true,
            profiles: [_profile(1, 'From backup')],
          ),
        ),
        RestoreOption.all,
      );

      final stored = await testDatabase.profilesDao.query().get();
      expect(stored.map((item) => item.label), ['From backup']);
      expect(container.read(currentProfileIdProvider), isNull);
      expect(container.read(appSettingProvider).hideIp, true);
    });
  });
}
