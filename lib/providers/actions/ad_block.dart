part of '../action.dart';

typedef AdBlockRuleSetResult = ({
  String? path,
  DateTime? updatedAt,
  String? error,
  bool refreshed,
});

typedef AdBlockStatus = ({
  DateTime? updatedAt,
  String? error,
  List<AdBlockSource> sources,
});

final adBlockTextFetcherProvider =
    Provider<Future<String> Function(String url)>(
      (_) =>
          (url) async => (await request.getTextResponseForUrl(url)).data ?? '',
    );

@Riverpod(keepAlive: true)
class AdBlockAction extends _$AdBlockAction {
  Future<void> _queue = Future<void>.value();
  Timer? _refreshTimer;
  Timer? _ipFlushTimer;
  Set<String> _extras = const {};
  var _extrasRevision = 0;
  Set<String>? _blockedDomains;
  var _blockedIps = <String>{};

  Set<String> get extras {
    final extras = state.sources
        .where((source) => source.id == adBlockExtraSourceId)
        .firstOrNull;
    return extras == null || extras.enabled ? _extras : const {};
  }

  @override
  AdBlockStatus build() {
    unawaited(_enqueue(_loadSources));
    ref.onDispose(_cancelTimers);
    ref.listen(appSettingProvider.select((state) => state.adBlock), (_, next) {
      if (!next) {
        _cancelTimers();
      }
    });
    return (updatedAt: null, error: null, sources: const []);
  }

  Future<T> _enqueue<T>(Future<T> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }

  Future<AdBlockRuleSetResult> ensureRuleSet({bool force = false}) =>
      _enqueue(() => _ensure(force: force));

  Future<void> reload({bool rebuild = false}) =>
      _enqueue(() => _reload(rebuild: rebuild));

  Future<void> flushBlockedIps() => _enqueue(_flushBlockedIps);

  /// Learns the addresses a blocked domain resolved to, so a later connection
  /// that names only the address is blocked as the same kind.
  void observeDns(Iterable<DnsEntry> entries) {
    if (!ref.read(appSettingProvider).adBlock) {
      return;
    }
    final candidates = [
      for (final entry in entries)
        if (entry.answers.isNotEmpty && entry.domain.isNotEmpty) entry,
    ];
    if (candidates.isEmpty) {
      return;
    }
    unawaited(_enqueue(() => _collectBlockedIps(candidates)));
  }

  Future<void> _collectBlockedIps(List<DnsEntry> entries) async {
    final domains = await _blockedDomainsSet();
    if (domains.isEmpty) {
      return;
    }
    var changed = false;
    for (final entry in entries) {
      if (!isAdBlockedDomain(domains, entry.domain)) {
        continue;
      }
      for (final answer in entry.answers) {
        final ip = answer.trim();
        if (InternetAddress.tryParse(ip) != null && _blockedIps.add(ip)) {
          changed = true;
        }
      }
    }
    if (changed) {
      _scheduleIpFlush();
    }
  }

  Future<Set<String>> _blockedDomainsSet() async {
    final loaded = _blockedDomains;
    if (loaded != null) {
      return loaded;
    }
    final path = await appPath.getProviderCachePath(adBlockRuleSetFileName);
    try {
      final file = File(path);
      if (!await file.exists()) {
        return const {};
      }
      final domains = parseAdBlockExtra(await file.readAsString()).toSet();
      _blockedDomains = domains;
      return domains;
    } on FileSystemException {
      return const {};
    }
  }

  void _scheduleIpFlush() {
    if (_ipFlushTimer != null) {
      return;
    }
    _ipFlushTimer = Timer(const Duration(seconds: 30), () {
      _ipFlushTimer = null;
      unawaited(_enqueue(_flushBlockedIps));
    });
  }

  Future<void> _flushBlockedIps() async {
    if (_blockedIps.isEmpty) {
      return;
    }
    final path = await appPath.getProviderCachePath(adBlockIpRuleSetFileName);
    final file = File(path);
    final content = encodeAdBlockIps(_blockedIps.toList()..sort());
    if (await file.exists() && await file.readAsString() == content) {
      return;
    }
    await file.writeAsStringAtomically(content);
    if (ref.read(appSettingProvider).adBlock) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true, force: true);
    }
  }

  Future<bool> addDomain(String domain) =>
      _enqueue(() => _addSourceDomain(adBlockExtraSourceId, domain));

  Future<bool> removeDomain(String domain) =>
      _enqueue(() => _removeSourceDomain(adBlockExtraSourceId, domain));

  Future<bool> addSubscription({required String name, required String url}) =>
      _enqueue(() => _addSubscription(name: name, url: url));

  Future<bool> importLocalFile(String fileName, String content) =>
      _enqueue(() => _importLocalFile(fileName, content));

  Future<bool> restoreBackup(String fileName, String content) =>
      _enqueue(() => _restoreBackup(fileName, content));

  Future<bool> updateSource(String sourceId) =>
      _enqueue(() => _updateSourceById(sourceId));

  Future<bool> removeSource(String sourceId) =>
      _enqueue(() => _removeSource(sourceId));

  Future<bool> setSourceEnabled(String sourceId, bool enabled) =>
      _enqueue(() => _setSourceEnabled(sourceId, enabled));

  Future<bool> addSourceDomain(String sourceId, String domain) =>
      _enqueue(() => _addSourceDomain(sourceId, domain));

  Future<bool> removeSourceDomain(String sourceId, String domain) =>
      _enqueue(() => _removeSourceDomain(sourceId, domain));

  Future<bool> editSourceDomain(
    String sourceId,
    String oldDomain,
    String newDomain,
  ) => _enqueue(() => _editSourceDomain(sourceId, oldDomain, newDomain));

  Future<List<String>> domainsOfSource(String sourceId) =>
      _enqueue(() => _domainsOfSource(sourceId));

  Future<String> backupContent() => _enqueue(_backupContent);

  Future<void> _reload({bool rebuild = false}) async {
    _blockedDomains = null;
    await _loadSources();
    if (!rebuild || !ref.mounted) {
      return;
    }
    final sources = await _readSources();
    final path = await appPath.getProviderCachePath(adBlockRuleSetFileName);
    final file = File(path);
    final missing = !await file.exists();
    if (missing && await _sourcesReady(sources)) {
      await _rebuildRuleSet();
    }
  }

  Future<void> _loadSources() async {
    final revision = _extrasRevision;
    try {
      final sources = await _readSources();
      final extras = await _readExtraDomains();
      final blockedIps = await _readBlockedIps();
      if (!ref.mounted) {
        return;
      }
      _setSources(sources);
      if (revision == _extrasRevision) {
        _setExtras(extras);
      }
      _blockedIps = {...blockedIps};
      _blockedDomains = null;
    } catch (error) {
      commonPrint.log(
        'ad blocking sources: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    }
  }

  Future<AdBlockSource> _updateSource(AdBlockSource source) async {
    final now = clock.now();
    switch (source.type) {
      case AdBlockSourceType.builtin:
        return _cacheDomains(
          source,
          parseAdGuardDomains(await _fetch(adBlockFilterUrl)),
          now,
        );
      case AdBlockSourceType.subscription:
        return _cacheDomains(
          source,
          parseAdGuardDomains(await _fetch(source.url)),
          now,
        );
      case AdBlockSourceType.local:
      case AdBlockSourceType.extras:
        final domains = await _readSourceDomains(source);
        return source.copyWith(count: domains.length, updatedAt: now);
    }
  }

  Future<String> _fetch(String url) =>
      ref.read(adBlockTextFetcherProvider)(url);

  Future<AdBlockSource> _cacheDomains(
    AdBlockSource source,
    List<String> domains,
    DateTime now,
  ) async {
    if (domains.isEmpty) {
      throw const FormatException('no domains in ad blocking source');
    }
    await _writeSourceDomains(source, domains);
    return source.copyWith(count: domains.length, updatedAt: now);
  }

  Future<List<AdBlockSource>> _updateSources(
    List<AdBlockSource> sources,
    List<String> errors,
  ) async {
    final next = <AdBlockSource>[];
    for (final source in sources) {
      if (!source.enabled) {
        next.add(source);
        continue;
      }
      try {
        next.add(await _updateSource(source));
      } catch (error) {
        errors.add(compactError(error));
        next.add(source);
      }
    }
    return next;
  }

  Future<AdBlockRuleSetResult> _ensure({required bool force}) async {
    String? path;
    try {
      path = await appPath.getProviderCachePath(adBlockRuleSetFileName);
      final modifiedAt = await _modifiedAt(path);
      final sources = await _readSources();
      if (!force &&
          modifiedAt != null &&
          !isAdBlockRuleSetStale(modifiedAt, clock.now()) &&
          await _sourcesReady(sources)) {
        _report(updatedAt: modifiedAt, error: null);
        _scheduleRefresh(modifiedAt);
        return (
          path: path,
          updatedAt: modifiedAt,
          error: null,
          refreshed: false,
        );
      }
      final errors = <String>[];
      final updated = await _updateSources(sources, errors);
      await _writeSources(updated);
      _setSources(updated);
      return _rebuildRuleSet(
        error: errors.isEmpty ? null : errors.first,
        refreshed: true,
      );
    } catch (error) {
      final message = compactError(error);
      commonPrint.log(
        'ad blocking rule set: $message',
        logLevel: LogLevel.warning,
      );
      final updatedAt = path == null ? null : await _modifiedAt(path);
      if (path != null && updatedAt != null) {
        _report(updatedAt: updatedAt, error: message);
        return (
          path: path,
          updatedAt: updatedAt,
          error: message,
          refreshed: false,
        );
      }
      _report(updatedAt: null, error: message);
      return (path: null, updatedAt: null, error: message, refreshed: false);
    }
  }

  Future<AdBlockRuleSetResult> _rebuildRuleSet({
    String? error,
    bool refreshed = false,
  }) async {
    final sources = await _readSources();
    final domains = <String>[];
    final extra = <String>[];
    for (final source in sources) {
      if (!source.enabled) {
        continue;
      }
      final sourceDomains = await _readSourceDomains(source);
      if (source.type == AdBlockSourceType.extras) {
        extra.addAll(sourceDomains);
      } else {
        domains.addAll(sourceDomains);
      }
    }
    final merged = mergeAdBlockDomains(domains, extra);
    final path = await appPath.getProviderCachePath(adBlockRuleSetFileName);
    final file = File(path);
    if (merged.isEmpty && error != null) {
      final updatedAt = await _modifiedAt(path);
      _report(updatedAt: updatedAt, error: error);
      if (updatedAt == null) {
        return (path: null, updatedAt: null, error: error, refreshed: false);
      }
      _scheduleRefresh(updatedAt);
      return (path: path, updatedAt: updatedAt, error: error, refreshed: false);
    }
    await file.writeAsStringAtomically(encodeAdBlockRuleSet(merged));
    _blockedDomains = null;
    final updatedAt = await file.lastModified();
    _report(updatedAt: updatedAt, error: error);
    _scheduleRefresh(updatedAt);
    return (
      path: path,
      updatedAt: updatedAt,
      error: error,
      refreshed: refreshed,
    );
  }

  Future<bool> _addSubscription({
    required String name,
    required String url,
  }) async {
    final l10n = currentAppLocalizations;
    final trimmedName = name.trim();
    final normalizedUrl = url.trim();
    if (trimmedName.isEmpty) {
      dialogs.showBanner(l10n.emptyTip(l10n.name), level: BannerLevel.error);
      return false;
    }
    final sources = await _readSources();
    if (sources.any(
      (source) =>
          source.type == AdBlockSourceType.subscription &&
          source.url == normalizedUrl,
    )) {
      dialogs.showBanner(l10n.existsTip(l10n.url));
      return false;
    }
    if (sources.any((source) => _sourceName(source) == trimmedName)) {
      dialogs.showBanner(l10n.existsTip(l10n.name));
      return false;
    }
    final id = uniqueId;
    final source = AdBlockSource(
      id: id,
      type: AdBlockSourceType.subscription,
      name: trimmedName,
      url: normalizedUrl,
      fileName: '$adBlockSourceFilePrefix$id.txt',
    );
    try {
      final updated = await _updateSource(source);
      final next = [...sources, updated];
      await _writeSources(next);
      _setSources(next);
      await _rebuildRuleSet();
      _enableAdBlockAndApply();
      dialogs.showBanner(l10n.adBlockSourceAdded(trimmedName));
      return true;
    } catch (error) {
      final message = compactError(error);
      dialogs.showBanner(
        l10n.adBlockSourceUpdateFailed(trimmedName, message),
        level: BannerLevel.error,
      );
      return false;
    }
  }

  Future<bool> _importLocalFile(String fileName, String content) async {
    final l10n = currentAppLocalizations;
    final domains = parseAdGuardDomains(content);
    if (domains.isEmpty) {
      dialogs.showBanner(l10n.adBlockSourceInvalid, level: BannerLevel.error);
      return false;
    }
    final sources = await _readSources();
    final baseName = fileName.fileStem.trim();
    final name = _uniqueSourceName(
      sources,
      baseName.isEmpty ? l10n.adBlockImportLocal : baseName,
    );
    final id = uniqueId;
    final source = AdBlockSource(
      id: id,
      type: AdBlockSourceType.local,
      name: name,
      fileName: '$adBlockSourceFilePrefix$id.txt',
    );
    try {
      final updated = await _cacheDomains(source, domains, clock.now());
      final next = [...sources, updated];
      await _writeSources(next);
      _setSources(next);
      await _rebuildRuleSet();
      _enableAdBlockAndApply();
      dialogs.showBanner(l10n.adBlockSourceAdded(name));
      return true;
    } catch (error) {
      final message = compactError(error);
      dialogs.showBanner(
        l10n.adBlockSourceUpdateFailed(name, message),
        level: BannerLevel.error,
      );
      return false;
    }
  }

  String _uniqueSourceName(Iterable<AdBlockSource> sources, String base) {
    final names = {for (final source in sources) _sourceName(source)};
    if (!names.contains(base)) {
      return base;
    }
    var index = 2;
    while (names.contains('$base $index')) {
      index++;
    }
    return '$base $index';
  }

  Future<bool> _updateSourceById(String sourceId) async {
    final l10n = currentAppLocalizations;
    final sources = await _readSources();
    final index = sources.indexWhere((source) => source.id == sourceId);
    if (index == -1) {
      return false;
    }
    final source = sources[index];
    try {
      final updated = await _updateSource(source);
      sources[index] = updated;
      await _writeSources(sources);
      _setSources(sources);
      await _rebuildRuleSet();
      _applyProfileIfEnabled();
      dialogs.showBanner(l10n.adBlockSourceUpdated(_sourceName(updated)));
      return true;
    } catch (error) {
      final message = compactError(error);
      final path = await appPath.getProviderCachePath(adBlockRuleSetFileName);
      _report(updatedAt: await _modifiedAt(path), error: message);
      dialogs.showBanner(
        l10n.adBlockSourceUpdateFailed(_sourceName(source), message),
        level: BannerLevel.error,
      );
      return false;
    }
  }

  Future<bool> _removeSource(String sourceId) async {
    final l10n = currentAppLocalizations;
    final sources = await _readSources();
    final index = sources.indexWhere((source) => source.id == sourceId);
    if (index == -1) {
      return false;
    }
    final source = sources[index];
    if (!source.isRemovable) {
      return false;
    }
    sources.removeAt(index);
    await File(await _sourcePath(source)).safeDelete();
    await _writeSources(sources);
    _setSources(sources);
    await _rebuildRuleSet();
    _applyProfileIfEnabled();
    dialogs.showBanner(l10n.adBlockSourceRemoved(_sourceName(source)));
    return true;
  }

  Future<bool> _setSourceEnabled(String sourceId, bool enabled) async {
    final sources = await _readSources();
    final index = sources.indexWhere((source) => source.id == sourceId);
    if (index == -1) {
      return false;
    }
    final source = sources[index];
    if (source.enabled == enabled) {
      return true;
    }
    sources[index] = source.copyWith(enabled: enabled);
    await _writeSources(sources);
    _setSources(sources);
    await _rebuildRuleSet();
    _applyProfileIfEnabled();
    return true;
  }

  Future<bool> _addSourceDomain(String sourceId, String domain) async {
    final normalized = domain.trim().toLowerCase();
    final l10n = currentAppLocalizations;
    if (!isValidAdBlockDomain(normalized)) {
      dialogs.showBanner(
        l10n.adBlockDomainInvalid(normalized),
        level: BannerLevel.error,
      );
      return false;
    }
    final sources = await _readSources();
    final index = sources.indexWhere((source) => source.id == sourceId);
    if (index == -1) {
      return false;
    }
    var source = sources[index];
    final domains = await _readSourceDomains(source);
    if (domains.contains(normalized)) {
      if (source.type == AdBlockSourceType.extras && !source.enabled) {
        sources[index] = source.copyWith(enabled: true);
        await _writeSources(sources);
        _setSources(sources);
        _setExtras(domains);
        await _rebuildRuleSet();
        _enableAdBlockAndApply();
        dialogs.showBanner(l10n.adBlockDomainAdded(normalized));
        return true;
      }
      dialogs.showBanner(l10n.adBlockDomainExists(normalized));
      return false;
    }
    final nextDomains = [...domains, normalized];
    await _writeSourceDomains(source, nextDomains);
    source = source.copyWith(
      count: nextDomains.length,
      updatedAt: clock.now(),
      enabled: source.type == AdBlockSourceType.extras ? true : source.enabled,
    );
    sources[index] = source;
    await _writeSources(sources);
    _setSources(sources);
    if (source.type == AdBlockSourceType.extras) {
      _setExtras(nextDomains);
    }
    await _rebuildRuleSet();
    _enableAdBlockAndApply();
    dialogs.showBanner(l10n.adBlockDomainAdded(normalized));
    return true;
  }

  Future<bool> _removeSourceDomain(String sourceId, String domain) async {
    final normalized = domain.trim().toLowerCase();
    final l10n = currentAppLocalizations;
    final sources = await _readSources();
    final index = sources.indexWhere((source) => source.id == sourceId);
    if (index == -1) {
      return false;
    }
    var source = sources[index];
    final domains = await _readSourceDomains(source);
    if (!domains.contains(normalized)) {
      dialogs.showBanner(l10n.adBlockDomainNotAdded(normalized));
      return false;
    }
    final nextDomains = domains.where((item) => item != normalized).toList();
    await _writeSourceDomains(source, nextDomains);
    source = source.copyWith(count: nextDomains.length, updatedAt: clock.now());
    sources[index] = source;
    await _writeSources(sources);
    _setSources(sources);
    if (source.type == AdBlockSourceType.extras) {
      _setExtras(nextDomains);
    }
    await _rebuildRuleSet();
    _applyProfileForSource(source);
    dialogs.showBanner(l10n.adBlockDomainRemoved(normalized));
    return true;
  }

  Future<bool> _editSourceDomain(
    String sourceId,
    String oldDomain,
    String newDomain,
  ) async {
    final normalizedOld = oldDomain.trim().toLowerCase();
    final normalizedNew = newDomain.trim().toLowerCase();
    final l10n = currentAppLocalizations;
    if (!isValidAdBlockDomain(normalizedNew)) {
      dialogs.showBanner(
        l10n.adBlockDomainInvalid(normalizedNew),
        level: BannerLevel.error,
      );
      return false;
    }
    final sources = await _readSources();
    final index = sources.indexWhere((source) => source.id == sourceId);
    if (index == -1) {
      return false;
    }
    var source = sources[index];
    final domains = await _readSourceDomains(source);
    if (!domains.contains(normalizedOld)) {
      dialogs.showBanner(l10n.adBlockDomainNotAdded(normalizedOld));
      return false;
    }
    if (normalizedOld == normalizedNew) {
      return true;
    }
    if (domains.contains(normalizedNew)) {
      dialogs.showBanner(l10n.adBlockDomainExists(normalizedNew));
      return false;
    }
    final nextDomains = [
      for (final item in domains) item == normalizedOld ? normalizedNew : item,
    ];
    await _writeSourceDomains(source, nextDomains);
    source = source.copyWith(count: nextDomains.length, updatedAt: clock.now());
    sources[index] = source;
    await _writeSources(sources);
    _setSources(sources);
    if (source.type == AdBlockSourceType.extras) {
      _setExtras(nextDomains);
    }
    await _rebuildRuleSet();
    _applyProfileForSource(source);
    dialogs.showBanner(l10n.adBlockDomainUpdated(normalizedNew));
    return true;
  }

  Future<List<String>> _domainsOfSource(String sourceId) async {
    final sources = await _readSources();
    final source = sources.where((item) => item.id == sourceId).firstOrNull;
    if (source == null) {
      return const [];
    }
    return _readSourceDomains(source);
  }

  Future<String> _backupContent() async {
    final sources = await _readSources();
    final entries = <AdBlockBackupEntry>[];
    for (final source in sources) {
      // Built-in AdGuard list can be fetched from adBlockFilterUrl; omit its
      // domains so the backup stays compact and fast to decode.
      final domains = source.type == AdBlockSourceType.builtin
          ? const <String>[]
          : await _readSourceDomains(source);
      entries.add(AdBlockBackupEntry(source: source, domains: domains));
    }
    return AdBlockBackup(entries: entries).encode();
  }

  Future<bool> _restoreBackup(String fileName, String content) async {
    final backup = AdBlockBackup.decode(content);
    if (backup == null) {
      return _restoreLegacyBackup(fileName, content);
    }
    final l10n = currentAppLocalizations;
    if (backup.entries.isEmpty) {
      dialogs.showBanner(l10n.adBlockSourceInvalid, level: BannerLevel.error);
      return false;
    }
    final next = [...await _readSources()];
    for (final entry in backup.entries) {
      switch (entry.source.type) {
        case AdBlockSourceType.builtin:
          await _restoreBuiltinEntry(next, entry);
        case AdBlockSourceType.extras:
          await _restoreExtrasEntry(next, entry);
        case AdBlockSourceType.subscription:
          await _restoreSubscriptionEntry(next, entry);
        case AdBlockSourceType.local:
          await _restoreLocalEntry(next, entry);
      }
    }
    await _writeSources(next);
    _setSources(next);
    await _rebuildRuleSet();
    _enableAdBlockAndApply();
    dialogs.showBanner(l10n.restoreSuccess);
    return true;
  }

  Future<void> _restoreBuiltinEntry(
    List<AdBlockSource> next,
    AdBlockBackupEntry entry,
  ) async {
    final index = next.indexWhere(
      (source) => source.id == adBlockBuiltinSourceId,
    );
    if (index == -1) {
      return;
    }
    var builtin = next[index].copyWith(enabled: entry.source.enabled);
    if (entry.domains.isNotEmpty) {
      await _writeSourceDomains(builtin, entry.domains);
      builtin = builtin.copyWith(
        count: entry.domains.length,
        updatedAt: entry.source.updatedAt ?? clock.now(),
      );
    } else {
      final cached = await _readSourceDomains(builtin);
      if (cached.isNotEmpty) {
        builtin = builtin.copyWith(count: cached.length);
      } else if (builtin.enabled) {
        try {
          builtin = await _updateSource(builtin);
        } catch (_) {
          // Keep metadata when offline; the next refresh will populate it.
        }
      }
    }
    next[index] = builtin;
  }

  Future<void> _restoreExtrasEntry(
    List<AdBlockSource> next,
    AdBlockBackupEntry entry,
  ) async {
    final index = next.indexWhere(
      (source) => source.id == adBlockExtraSourceId,
    );
    if (index == -1) {
      return;
    }
    final existing = await _readSourceDomains(next[index]);
    final merged = mergeAdBlockDomains(existing, entry.domains);
    await _writeSourceDomains(next[index], merged);
    _setExtras(merged);
    next[index] = next[index].copyWith(
      enabled: entry.source.enabled,
      count: merged.length,
      updatedAt: entry.source.updatedAt ?? clock.now(),
    );
  }

  Future<void> _restoreSubscriptionEntry(
    List<AdBlockSource> next,
    AdBlockBackupEntry entry,
  ) async {
    final url = entry.source.url.trim();
    if (url.isEmpty) {
      return;
    }
    final existingIndex = next.indexWhere(
      (source) =>
          source.type == AdBlockSourceType.subscription && source.url == url,
    );
    var source = existingIndex != -1
        ? next[existingIndex].copyWith(
            name: entry.source.name.isNotEmpty
                ? entry.source.name
                : next[existingIndex].name,
            enabled: entry.source.enabled,
          )
        : _newRestoredSource(
            next,
            entry.source,
            fallbackName: currentAppLocalizations.adBlockAddSubscription,
          );
    if (entry.domains.isNotEmpty) {
      await _writeSourceDomains(source, entry.domains);
      source = source.copyWith(
        count: entry.domains.length,
        updatedAt: entry.source.updatedAt ?? clock.now(),
      );
    } else if (source.enabled) {
      try {
        source = await _updateSource(source);
      } catch (_) {
        // Keep the subscription URL and enabled state even if offline.
      }
    }
    if (existingIndex != -1) {
      next[existingIndex] = source;
    } else {
      next.add(source);
    }
  }

  Future<void> _restoreLocalEntry(
    List<AdBlockSource> next,
    AdBlockBackupEntry entry,
  ) async {
    final name = entry.source.name.trim();
    final existingIndex = next.indexWhere(
      (source) =>
          source.type == AdBlockSourceType.local &&
          (source.id == entry.source.id ||
              (name.isNotEmpty && source.name == name)),
    );
    var source = existingIndex != -1
        ? next[existingIndex].copyWith(enabled: entry.source.enabled)
        : _newRestoredSource(
            next,
            entry.source,
            fallbackName: currentAppLocalizations.adBlockImportLocal,
          );
    await _writeSourceDomains(source, entry.domains);
    source = source.copyWith(
      count: entry.domains.length,
      updatedAt: entry.source.updatedAt ?? clock.now(),
    );
    if (existingIndex != -1) {
      next[existingIndex] = source;
    } else {
      next.add(source);
    }
  }

  AdBlockSource _newRestoredSource(
    List<AdBlockSource> existing,
    AdBlockSource template, {
    required String fallbackName,
  }) {
    final id = uniqueId;
    final baseName = template.name.trim();
    return AdBlockSource(
      id: id,
      type: template.type,
      name: _uniqueSourceName(
        existing,
        baseName.isEmpty ? fallbackName : baseName,
      ),
      url: template.url.trim(),
      fileName: '$adBlockSourceFilePrefix$id.txt',
      enabled: template.enabled,
    );
  }

  /// Brings the ad blocking data of a staged restore in. An override adopts the
  /// archive's sources file as it is; a merge folds the archive's sources into
  /// the ones already here, so neither side loses a subscription or a list.
  Future<void> restoreStaging(
    String stagingDirPath, {
    bool isOverride = false,
  }) => _enqueue(() => _restoreStaging(stagingDirPath, isOverride: isOverride));

  Future<void> _restoreStaging(
    String stagingDirPath, {
    required bool isOverride,
  }) async {
    final sources = await _readSources();
    final next = isOverride
        ? await _adoptStagedSources(sources, stagingDirPath)
        : await _mergeStagedSources(sources, stagingDirPath);
    await _writeSources(next);
    _setSources(next);
    _setExtras(await _readExtraDomains());
    final path = await appPath.getProviderCachePath(adBlockRuleSetFileName);
    // A merged list is not what the archive's rule set holds, so the rule set
    // is written again from the sources that are here now.
    if (!isOverride || !await File(path).exists()) {
      await _rebuildRuleSet();
    }
    await _dropOrphanSourceFiles(next);
  }

  /// The sources file came with the archive, so only a cache the archive left
  /// out is filled in; a list without one would block nothing.
  Future<List<AdBlockSource>> _adoptStagedSources(
    List<AdBlockSource> sources,
    String stagingDirPath,
  ) async {
    final next = [...sources];
    for (var index = 0; index < next.length; index++) {
      final source = next[index];
      final cached = await _readSourceDomains(source);
      if (cached.isNotEmpty) {
        next[index] = source.copyWith(count: cached.length);
        continue;
      }
      final staged = await _stagedSourceDomains(stagingDirPath, source);
      if (staged.isEmpty) {
        continue;
      }
      await _writeSourceDomains(source, staged);
      next[index] = source.copyWith(
        count: staged.length,
        updatedAt: source.updatedAt ?? clock.now(),
      );
    }
    return next;
  }

  /// An archive without a sources file only carries the merged rule set and the
  /// extras, which is how older versions stored them.
  Future<List<AdBlockSource>> _mergeStagedSources(
    List<AdBlockSource> sources,
    String stagingDirPath,
  ) async {
    final next = [...sources];
    final stored = await _stagedSources(stagingDirPath);
    if (stored != null) {
      for (final source in stored) {
        await _mergeStagedSource(
          next,
          source,
          await _stagedSourceDomains(stagingDirPath, source),
        );
      }
      return next;
    }
    final ruleSet = await _stagedDomains(
      stagingDirPath,
      BackupEntries.adBlockRuleSet,
    );
    final extras = await _stagedDomains(
      stagingDirPath,
      BackupEntries.adBlockExtra,
    );
    await _mergeStagedSource(next, adBlockBuiltinSource, [
      for (final domain in ruleSet)
        if (!extras.contains(domain)) domain,
    ]);
    await _mergeStagedSource(next, adBlockExtraSource, extras);
    return next;
  }

  /// Merges keep what is already here: a list this device already has keeps
  /// its domains and its state, and the archive only fills what is missing.
  Future<void> _mergeStagedSource(
    List<AdBlockSource> next,
    AdBlockSource template,
    List<String> domains,
  ) async {
    final fallbackName = switch (template.type) {
      AdBlockSourceType.subscription =>
        currentAppLocalizations.adBlockAddSubscription,
      AdBlockSourceType.local => currentAppLocalizations.adBlockImportLocal,
      AdBlockSourceType.builtin || AdBlockSourceType.extras => '',
    };
    final index = switch (template.type) {
      AdBlockSourceType.builtin => next.indexWhere(
        (source) => source.id == adBlockBuiltinSourceId,
      ),
      AdBlockSourceType.extras => next.indexWhere(
        (source) => source.id == adBlockExtraSourceId,
      ),
      AdBlockSourceType.subscription => next.indexWhere(
        (source) =>
            source.type == AdBlockSourceType.subscription &&
            source.url.trim().isNotEmpty &&
            source.url.trim() == template.url.trim(),
      ),
      AdBlockSourceType.local => next.indexWhere(
        (source) =>
            source.type == AdBlockSourceType.local &&
            (source.id == template.id ||
                (template.name.trim().isNotEmpty &&
                    source.name == template.name.trim())),
      ),
    };
    if (index == -1) {
      if (fallbackName.isEmpty || domains.isEmpty) {
        return;
      }
      final created = _newRestoredSource(
        next,
        template,
        fallbackName: fallbackName,
      );
      await _writeSourceDomains(created, domains);
      next.add(
        created.copyWith(
          count: domains.length,
          updatedAt: template.updatedAt ?? clock.now(),
        ),
      );
      return;
    }
    final existing = next[index];
    if (existing.type == AdBlockSourceType.extras) {
      final merged = mergeAdBlockDomains(
        await _readSourceDomains(existing),
        domains,
      );
      await _writeSourceDomains(existing, merged);
      _setExtras(merged);
      next[index] = existing.copyWith(
        count: merged.length,
        updatedAt: template.updatedAt ?? clock.now(),
      );
      return;
    }
    final cached = await _readSourceDomains(existing);
    if (cached.isNotEmpty) {
      next[index] = existing.copyWith(count: cached.length);
      return;
    }
    if (domains.isEmpty) {
      return;
    }
    await _writeSourceDomains(existing, domains);
    next[index] = existing.copyWith(
      count: domains.length,
      updatedAt: template.updatedAt ?? clock.now(),
    );
  }

  Future<List<AdBlockSource>?> _stagedSources(String stagingDirPath) async {
    try {
      final file = File(
        join(stagingDirPath, adBlockSourceDirectoryName, adBlockSourcesFileName),
      );
      if (!await file.exists()) {
        return null;
      }
      return decodeAdBlockSources(await file.readAsString());
    } on FileSystemException {
      return null;
    }
  }

  Future<List<String>> _stagedSourceDomains(
    String stagingDirPath,
    AdBlockSource source,
  ) async {
    if (source.type == AdBlockSourceType.extras) {
      return _stagedDomains(stagingDirPath, BackupEntries.adBlockExtra);
    }
    final fileName = switch (source.type) {
      AdBlockSourceType.builtin => adBlockBuiltinSourceFileName,
      _ => source.fileName.isNotEmpty
          ? source.fileName
          : '$adBlockSourceFilePrefix${source.id}.txt',
    };
    return _stagedDomains(stagingDirPath, BackupEntries.adBlockSource(fileName));
  }

  Future<List<String>> _stagedDomains(String stagingDirPath, String entry) async {
    try {
      final file = File(BackupEntries.resolve(stagingDirPath, entry));
      if (!await file.exists()) {
        return const [];
      }
      return parseAdBlockExtra(await file.readAsString());
    } on FileSystemException {
      return const [];
    }
  }

  /// A cache no source names any more is a leftover of a merge, and nothing
  /// reads it.
  Future<void> _dropOrphanSourceFiles(List<AdBlockSource> sources) async {
    final directory = Directory(await appPath.adBlockDirPath);
    if (!await directory.exists()) {
      return;
    }
    final keep = <String>{
      adBlockSourcesFileName,
      for (final source in sources)
        switch (source.type) {
          AdBlockSourceType.builtin => adBlockBuiltinSourceFileName,
          AdBlockSourceType.extras => adBlockExtraFileName,
          _ => source.fileName.isNotEmpty
              ? source.fileName
              : '$adBlockSourceFilePrefix${source.id}.txt',
        },
    };
    await for (final entity in directory.list()) {
      if (entity is File && !keep.contains(basename(entity.path))) {
        await entity.safeDelete();
      }
    }
  }

  Future<bool> _restoreLegacyBackup(String fileName, String content) async {
    final l10n = currentAppLocalizations;
    final domains = parseAdGuardDomains(content);
    if (domains.isEmpty) {
      dialogs.showBanner(l10n.adBlockSourceInvalid, level: BannerLevel.error);
      return false;
    }
    final sources = await _readSources();
    final excluded = <String>{};
    for (final source in sources) {
      excluded.addAll(await _readSourceDomains(source));
    }
    final filtered = domains
        .where((domain) => !excluded.contains(domain))
        .toList();
    if (filtered.isEmpty) {
      await _rebuildRuleSet();
      _enableAdBlockAndApply();
      dialogs.showBanner(l10n.restoreSuccess);
      return true;
    }
    final baseName = fileName.fileStem.trim();
    final name = _uniqueSourceName(
      sources,
      baseName.isEmpty ? l10n.adBlockRestoreBackup : baseName,
    );
    final id = uniqueId;
    final source = AdBlockSource(
      id: id,
      type: AdBlockSourceType.local,
      name: name,
      fileName: '$adBlockSourceFilePrefix$id.txt',
    );
    final updated = await _cacheDomains(source, filtered, clock.now());
    final next = [...sources, updated];
    await _writeSources(next);
    _setSources(next);
    await _rebuildRuleSet();
    _enableAdBlockAndApply();
    dialogs.showBanner(l10n.restoreSuccess);
    return true;
  }

  String _sourceName(AdBlockSource source) {
    if (source.name.isNotEmpty) {
      return source.name;
    }
    final l10n = currentAppLocalizations;
    return switch (source.type) {
      AdBlockSourceType.builtin => l10n.adBlockSourceBuiltin,
      AdBlockSourceType.extras => l10n.adBlockSourceExtra,
      AdBlockSourceType.subscription => l10n.adBlockAddSubscription,
      AdBlockSourceType.local => l10n.adBlockImportLocal,
    };
  }

  void _enableAdBlockAndApply() {
    if (!ref.read(appSettingProvider).adBlock) {
      ref
          .read(appSettingProvider.notifier)
          .update((state) => state.copyWith(adBlock: true));
    }
    _applyProfileIfEnabled();
  }

  void _applyProfileIfEnabled() {
    if (ref.read(appSettingProvider).adBlock) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true, force: true);
    }
  }

  void _applyProfileForSource(AdBlockSource source) {
    if (source.type == AdBlockSourceType.extras ||
        ref.read(appSettingProvider).adBlock) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true, force: true);
    }
  }

  void _setSources(List<AdBlockSource> sources) {
    if (!ref.mounted) {
      return;
    }
    state = (
      updatedAt: state.updatedAt,
      error: state.error,
      sources: List.unmodifiable(sources),
    );
  }

  void _setExtras(Iterable<String> extras) {
    _extras = extras.toSet();
    _extrasRevision++;
  }

  void _report({required DateTime? updatedAt, required String? error}) {
    if (ref.mounted) {
      state = (updatedAt: updatedAt, error: error, sources: state.sources);
    }
  }

  void _cancelRefresh() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  void _cancelTimers() {
    _cancelRefresh();
    _ipFlushTimer?.cancel();
    _ipFlushTimer = null;
  }

  void _scheduleRefresh(DateTime updatedAt) {
    _cancelRefresh();
    if (!ref.mounted || !ref.read(appSettingProvider).adBlock) {
      return;
    }
    final due = updatedAt.add(adBlockRefreshInterval);
    final delay = due.difference(clock.now());
    _refreshTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () => unawaited(_refreshInBackground()),
    );
  }

  Future<void> _refreshInBackground() async {
    if (!ref.read(appSettingProvider).adBlock) {
      return;
    }
    final result = await ensureRuleSet(force: true);
    if (!ref.mounted) {
      return;
    }
    if (result.path != null &&
        result.error == null &&
        ref.read(appSettingProvider).adBlock) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true, force: true);
    }
  }

  Future<bool> refresh() async {
    final operation = ref
        .read(updatingKeysProvider.notifier)
        .start(adBlockUpdatingKey);
    try {
      final result = await ensureRuleSet(force: true);
      final l10n = currentAppLocalizations;
      if (result.error != null) {
        dialogs.showBanner(
          l10n.adBlockUpdateFailed(result.error!),
          level: BannerLevel.error,
        );
      } else {
        dialogs.showBanner(l10n.adBlockUpdated);
      }
      if (result.path != null &&
          result.error == null &&
          ref.read(appSettingProvider).adBlock) {
        ref
            .read(setupActionProvider.notifier)
            .applyProfileDebounce(silence: true, force: true);
      }
      return result.path != null && result.error == null;
    } finally {
      ref
          .read(updatingKeysProvider.notifier)
          .stop(adBlockUpdatingKey, operation);
    }
  }
}
