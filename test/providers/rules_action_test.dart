import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/database/database.dart' as db;
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../helpers/database.dart';

Future<Set<String>> _waitForRules(
  ProviderContainer container,
  bool Function(Set<String> rules) matches,
) async {
  final completer = Completer<Set<String>>();
  final subscription = container.listen<Set<String>>(rulesActionProvider, (
    _,
    next,
  ) {
    if (!completer.isCompleted && matches(next)) {
      completer.complete(next);
    }
  }, fireImmediately: true);
  try {
    return await completer.future.timeout(const Duration(seconds: 5));
  } finally {
    subscription.close();
  }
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

  const profileId = 1;
  const profile = Profile(
    id: profileId,
    label: 'Profile',
    autoUpdateDuration: Duration.zero,
  );

  late Directory root;
  late db.Database testDatabase;
  late _RecordingSetupAction setup;

  setUpAll(() => loadAppLocalizations(const Locale('en')));

  setUp(() async {
    root = Directory.systemTemp.createTempSync('rules-action-');
    addTearDown(() {
      if (root.existsSync()) root.deleteSync(recursive: true);
    });
    await useAppPaths(root);
    testDatabase = useTestDatabase();
    await testDatabase.profiles.put(profile.toCompanion());
    setup = _RecordingSetupAction();
  });

  ProviderContainer createContainer(int? currentProfileId) {
    final container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => currentProfileId),
        setupActionProvider.overrideWith(() => setup),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('adds a block rule to the current profile first in order', () async {
    final container = createContainer(profileId);
    final action = container.read(rulesActionProvider.notifier);
    final existingOrder = indexing.generateKeyBetween(null, null)!;
    await testDatabase.rulesDao.putRule(
      Rule(
        id: 2,
        ruleAction: RuleAction.DOMAIN,
        content: 'existing.example',
        ruleTarget: 'DIRECT',
        order: existingOrder,
      ),
      profileId: profileId,
    );

    await action.addBlockRule(host: 'ads.example');

    final rules = await testDatabase.rulesDao.queryAddedRules(profileId).get();
    expect(rules, hasLength(2));
    expect(rules.first.rawValue, 'DOMAIN-SUFFIX,ads.example,REJECT');
    expect(rules.first.order, isNotNull);
    expect(rules.first.order!.compareTo(existingOrder), lessThan(0));
    expect(rules.first.profileId, profileId);
    expect(setup.forced, [true]);

    await action.addBlockRule(host: 'ads.example');

    final afterDuplicate = await testDatabase.rulesDao
        .queryAddedRules(profileId)
        .get();
    expect(afterDuplicate, hasLength(2));
    expect(setup.applies, 1);
  });

  test('uses IP CIDR rules when the host is absent or an address', () async {
    final container = createContainer(profileId);
    final action = container.read(rulesActionProvider.notifier);

    await action.addBlockRule(ip: '1.2.3.4');
    await action.addBlockRule(ip: '2001:db8::1');
    await action.addBlockRule(host: '10.0.0.1');

    final rules = await testDatabase.rulesDao.queryAddedRules(profileId).get();
    final rawValues = rules.map((rule) => rule.rawValue).toList();
    expect(rawValues, contains('IP-CIDR,1.2.3.4/32,REJECT'));
    expect(rawValues, contains('IP-CIDR6,2001:db8::1/128,REJECT'));
    expect(rawValues, contains('IP-CIDR,10.0.0.1/32,REJECT'));
    expect(setup.forced, [true, true, true]);
  });

  test('lowercases the domain host and dedupes by raw value', () async {
    final container = createContainer(profileId);
    final action = container.read(rulesActionProvider.notifier);

    await action.addBlockRule(host: '  Ads.Example  ');
    await action.addBlockRule(host: 'ADS.EXAMPLE');

    final rules = await testDatabase.rulesDao.queryAddedRules(profileId).get();
    expect(rules.map((rule) => rule.rawValue), [
      'DOMAIN-SUFFIX,ads.example,REJECT',
    ]);
    expect(setup.applies, 1);
  });

  test('marks the added rules of the profile and the global list', () async {
    final container = createContainer(profileId);
    await testDatabase.rulesDao.putRule(
      Rule(
        id: 2,
        ruleAction: RuleAction.DOMAIN,
        content: 'global.example',
        ruleTarget: 'DIRECT',
        order: indexing.generateKeyBetween(null, null),
      ),
    );
    await testDatabase.rulesDao.putRule(
      Rule(
        id: 3,
        ruleAction: RuleAction.DOMAIN_SUFFIX,
        content: 'own.example',
        ruleTarget: 'REJECT',
        order: indexing.generateKeyBetween(null, null),
      ),
      profileId: profileId,
    );
    final disabled = Rule(
      id: 4,
      ruleAction: RuleAction.DOMAIN,
      content: 'disabled.example',
      ruleTarget: 'DIRECT',
      order: indexing.generateKeyBetween(null, null),
    );
    await testDatabase.rulesDao.putRule(disabled, profileId: profileId);
    await testDatabase.rulesDao.putDisabled(profileId, disabled.id);

    final rules = await _waitForRules(
      container,
      (rules) =>
          rules.contains('DOMAIN,global.example,DIRECT') &&
          rules.contains('DOMAIN-SUFFIX,own.example,REJECT'),
    );

    expect(rules, contains('DOMAIN,global.example,DIRECT'));
    expect(rules, contains('DOMAIN-SUFFIX,own.example,REJECT'));
    expect(rules, isNot(contains('DOMAIN,disabled.example,DIRECT')));
  });

  test('removes a block rule from the current profile', () async {
    final container = createContainer(profileId);
    final action = container.read(rulesActionProvider.notifier);

    await action.addBlockRule(host: 'ads.example');
    await _waitForRules(
      container,
      (rules) => rules.contains('DOMAIN-SUFFIX,ads.example,REJECT'),
    );
    await action.removeBlockRule(host: 'ADS.EXAMPLE');

    final rules = await _waitForRules(
      container,
      (rules) => !rules.contains('DOMAIN-SUFFIX,ads.example,REJECT'),
    );
    expect(rules, isNot(contains('DOMAIN-SUFFIX,ads.example,REJECT')));
    expect(
      await testDatabase.rulesDao.queryAddedRules(profileId).get(),
      isEmpty,
    );
    expect(setup.forced, [true, true]);
  });

  test('removes a global block rule while a profile is current', () async {
    final container = createContainer(profileId);
    await testDatabase.rulesDao.putRule(
      Rule(
        id: 2,
        ruleAction: RuleAction.DOMAIN_SUFFIX,
        content: 'global.example',
        ruleTarget: 'REJECT',
        order: indexing.generateKeyBetween(null, null),
      ),
    );
    final action = container.read(rulesActionProvider.notifier);

    await action.removeBlockRule(host: 'global.example');

    expect(await testDatabase.rulesDao.queryGlobalRules().get(), isEmpty);
    expect(setup.forced, [true]);
  });

  test('removes block rules added from addresses', () async {
    final container = createContainer(profileId);
    final action = container.read(rulesActionProvider.notifier);

    await action.addBlockRule(ip: '1.2.3.4');
    await action.addBlockRule(ip: '2001:db8::1');
    await action.removeBlockRule(ip: '1.2.3.4');
    await action.removeBlockRule(ip: '2001:db8::1');

    expect(
      await testDatabase.rulesDao.queryAddedRules(profileId).get(),
      isEmpty,
    );
    expect(setup.forced, [true, true, true, true]);
  });

  test('keeps the rules when the rule is not added', () async {
    final container = createContainer(profileId);
    final action = container.read(rulesActionProvider.notifier);

    await action.addBlockRule(host: 'kept.example');
    await action.removeBlockRule(host: 'missing.example');
    await action.removeBlockRule(host: '');

    final rules = await testDatabase.rulesDao.queryAddedRules(profileId).get();
    expect(rules.map((rule) => rule.rawValue), [
      'DOMAIN-SUFFIX,kept.example,REJECT',
    ]);
    expect(setup.forced, [true]);
  });

  test(
    'adds and removes a global block rule without a current profile',
    () async {
      final container = createContainer(null);
      final action = container.read(rulesActionProvider.notifier);

      await action.addBlockRule(host: 'global.example');
      await action.removeBlockRule(host: 'global.example');

      expect(await testDatabase.rulesDao.queryGlobalRules().get(), isEmpty);
      expect(setup.forced, [true, true]);
    },
  );

  test('adds a block rule globally without a current profile', () async {
    final container = createContainer(null);
    final action = container.read(rulesActionProvider.notifier);

    await action.addBlockRule(host: 'global.example');

    final globalRules = await testDatabase.rulesDao.queryGlobalRules().get();
    expect(globalRules, hasLength(1));
    expect(globalRules.first.rawValue, 'DOMAIN-SUFFIX,global.example,REJECT');
    expect(globalRules.first.profileId, isNull);
    expect(setup.forced, [true]);
  });
}
