part of '../action.dart';

@riverpod
Stream<List<Rule>> addedRules(Ref ref, int? profileId) {
  Future<List<Rule>> read(Database db) => profileId == null
      ? db.rulesDao.queryGlobalRules().get()
      : db.rulesDao.queryAddedRules(profileId).get();
  return database.watchApart([database.rules], read);
}

@Riverpod(keepAlive: true)
class RulesAction extends _$RulesAction {
  @override
  Set<String> build() {
    final profileId = ref.watch(currentProfileIdProvider);
    final rules = ref.watch(addedRulesProvider(profileId)).value;
    return rules == null
        ? const <String>{}
        : {for (final rule in rules) rule.rawValue};
  }

  Future<void> addBlockRule({String? host, String? ip}) async {
    final rawValue = blockRuleRawValue(host: host, ip: ip);
    if (rawValue == null) {
      return;
    }
    final trimmedHost = host?.trim() ?? '';
    final trimmedIp = ip?.trim() ?? '';
    final Rule rule;
    if (trimmedHost.isNotEmpty &&
        InternetAddress.tryParse(trimmedHost) == null) {
      rule = Rule(
        id: snowflake.id,
        ruleAction: RuleAction.DOMAIN_SUFFIX,
        content: trimmedHost.toLowerCase(),
        ruleTarget: RuleTarget.REJECT.value,
      );
    } else {
      final address = trimmedIp.isNotEmpty ? trimmedIp : trimmedHost;
      final parsed = InternetAddress.tryParse(address)!;
      final ipv4 = parsed.type == InternetAddressType.IPv4;
      rule = Rule(
        id: snowflake.id,
        ruleAction: ipv4 ? RuleAction.IP_CIDR : RuleAction.IP_CIDR6,
        content: '$address/${ipv4 ? 32 : 128}',
        ruleTarget: RuleTarget.REJECT.value,
      );
    }
    final profileId = ref.read(currentProfileIdProvider);
    final existing = await _addedRules(profileId);
    if (existing.any((item) => item.rawValue == rawValue)) {
      dialogs.showBanner(currentAppLocalizations.ruleExists);
      return;
    }
    final order = indexing.generateKeyBetween(
      null,
      existing.firstOrNull?.order,
    );
    await database.rulesDao.putRule(
      rule.copyWith(order: order),
      profileId: profileId,
    );
    dialogs.showBanner(currentAppLocalizations.ruleAdded);
    ref
        .read(setupActionProvider.notifier)
        .applyProfileDebounce(silence: true, force: true);
  }

  Future<void> removeBlockRule({String? host, String? ip}) async {
    final rawValue = blockRuleRawValue(host: host, ip: ip);
    final l10n = currentAppLocalizations;
    if (rawValue == null) {
      dialogs.showBanner(l10n.ruleNotAdded);
      return;
    }
    final profileId = ref.read(currentProfileIdProvider);
    final existing = await _addedRules(profileId);
    final rule = existing
        .where((item) => item.rawValue == rawValue)
        .firstOrNull;
    if (rule == null) {
      dialogs.showBanner(l10n.ruleNotAdded);
      return;
    }
    await database.rulesDao.delRules({rule.id});
    dialogs.showBanner(l10n.ruleRemoved);
    ref
        .read(setupActionProvider.notifier)
        .applyProfileDebounce(silence: true, force: true);
  }

  Future<List<Rule>> _addedRules(int? profileId) => profileId != null
      ? database.rulesDao.queryAddedRules(profileId).get()
      : database.rulesDao.queryGlobalRules().get();
}
