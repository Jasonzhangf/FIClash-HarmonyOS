part of '../action.dart';

typedef BackupDelivery = Future<bool> Function(String archivePath);

/// Returns the archive to restore, or null when the user backed out. A source
/// that downloads writes to [downloadPath], which is removed afterwards.
typedef BackupFetch = Future<String?> Function(String downloadPath);

@Riverpod(keepAlive: true)
class BackupAction extends _$BackupAction {
  @override
  void build() {}

  Future<bool> backup(BackupDelivery deliver) {
    return _withWorkDir((workDir) async {
      return deliver(await _createArchive(workDir));
    });
  }

  Future<bool> restore(RestoreOption option, BackupFetch fetch) {
    return _withWorkDir((workDir) async {
      final archivePath = await fetch(join(workDir, 'download.zip'));
      if (archivePath == null) {
        return false;
      }
      final stagingDirPath = join(workDir, 'staging');
      final MigrationData data;
      try {
        data = await restoreTask((
          archivePath: archivePath,
          stagingDirPath: stagingDirPath,
          includeIconSets: option == RestoreOption.all,
        ));
      } on BackupException catch (e) {
        throw _backupError(e);
      }
      await applyRestore(data, option, stagingDirPath: stagingDirPath);
      return true;
    });
  }

  Future<bool> _withWorkDir(Future<bool> Function(String workDir) run) async {
    final workDir = Directory(join(await appPath.tempPath, 'backup$uniqueId'));
    await workDir.create(recursive: true);
    try {
      return await run(workDir.path);
    } finally {
      await workDir.safeDelete(recursive: true);
      await _discardLegacyStaging();
    }
  }

  /// Earlier versions staged restores in the home directory and never removed
  /// the downloaded archive.
  Future<void> _discardLegacyStaging() async {
    final homeDirPath = await appPath.homeDirPath;
    await File(join(homeDirPath, 'backup.zip')).safeDelete();
    await Directory(join(homeDirPath, 'restore')).safeDelete(recursive: true);
  }

  MessageException _backupError(BackupException error) {
    return MessageException(switch (error.failure) {
      BackupFailure.invalid => currentAppLocalizations.invalidBackupFile,
      BackupFailure.newerVersion =>
        currentAppLocalizations.backupFromNewerVersion,
      BackupFailure.tooManyEntries =>
        currentAppLocalizations.backupTooManyFiles(maxBackupEntries),
      BackupFailure.tooLarge => currentAppLocalizations.backupTooLarge(
        maxBackupExtractedBytes ~/ (1024 * 1024),
      ),
    });
  }

  Future<String> _createArchive(String workDir) async {
    final databaseSnapshotPath = join(workDir, backupDatabaseName);
    await database.customStatement('VACUUM INTO ?', [databaseSnapshotPath]);
    final (profileIds, scriptIds, providers, mitmModules) = await (
      database.profilesDao.query().map((item) => item.id).get(),
      database.scriptsDao.query().map((item) => item.id).get(),
      database.clashProvidersDao.query().get(),
      database.mitmModulesDao.query().get(),
    ).wait;
    final configMap = ref
        .read(configProvider)
        .copyWith
        .tailscale(authKey: '')
        .toJson();
    configMap['version'] = await preferences.getVersion();
    final archivePath = join(workDir, 'backup.zip');
    try {
      await backupTask((
        archivePath: archivePath,
        configMap: configMap,
        databaseSnapshotPath: databaseSnapshotPath,
        homeDirPath: await appPath.homeDirPath,
        entries: BackupEntries.of(
          profileIds: profileIds,
          scriptIds: scriptIds,
          providers: providers,
          mitmModules: mitmModules,
          adBlockEntries: await _adBlockEntries(),
        ),
      ));
    } on BackupException catch (e) {
      throw _backupError(e);
    }
    return archivePath;
  }

  Future<List<String>> _adBlockEntries() async {
    final entries = await _adBlockFileEntries(await appPath.adBlockDirPath);
    final homeDir = await appPath.homeDirPath;
    for (final entry in [
      BackupEntries.adBlockRuleSet,
      BackupEntries.adBlockExtra,
      BackupEntries.adBlockIpRuleSet,
    ]) {
      if (await File(BackupEntries.resolve(homeDir, entry)).exists()) {
        entries.add(entry);
      }
    }
    return entries;
  }

  Future<List<String>> _adBlockFileEntries(String dirPath) async {
    final directory = Directory(dirPath);
    if (!await directory.exists()) {
      return [];
    }
    return [
      await for (final entity in directory.list())
        if (entity is File) BackupEntries.adBlockSource(basename(entity.path)),
    ];
  }

  @visibleForTesting
  Future<void> applyRestore(
    MigrationData data,
    RestoreOption option, {
    String? stagingDirPath,
  }) async {
    final configMap = data.configMap;
    final config = option == RestoreOption.onlyProfiles || configMap == null
        ? null
        : Config.fromJson(configMap);
    if (data.snapshot case final snapshot?) {
      final strategy = ref.read(appSettingProvider).restoreStrategy;
      final isOverride = strategy == RestoreStrategy.override;
      // Ad blocking data is not a profile: the config-only restore leaves it
      // alone, and a merge must merge its sources rather than swap the file.
      final includeAdBlock = option == RestoreOption.all;
      final previousProviders = await database.clashProvidersDao.query().get();
      final putBack = stagingDirPath == null
          ? null
          : await _copyStagedFiles(
              snapshot,
              stagingDirPath,
              isOverride: isOverride,
              includeAdBlock: includeAdBlock,
            );
      try {
        await database.restore(snapshot, isOverride: isOverride);
        if (includeAdBlock && stagingDirPath != null) {
          await ref
              .read(adBlockActionProvider.notifier)
              .restoreStaging(stagingDirPath, isOverride: isOverride);
        }
      } catch (_) {
        await putBack?.call();
        rethrow;
      }
      await _clearReplacedProviderCaches(previousProviders);
    }
    if (config != null) {
      _restoreSettings(config, configMap?['patchClashConfig']);
    }
    if (data.snapshot == null) return;
    final action = ref.read(mitmModulesActionProvider.notifier);
    await action.recheckConsent();
    await action.clean();
    if (ref.mounted) {
      unawaited(ref.read(resourcesActionProvider.notifier).autoUpdateModules());
    }
  }

  void _restoreSettings(Config config, Object? patchJson) {
    // A desktop backup carries no package lists; the apps picked here stay.
    final accessControlProps = config.vpnProps.accessControlProps.hasPackages
        ? config.vpnProps.accessControlProps
        : ref.read(vpnSettingProvider).accessControlProps;
    writeConfig(
      ref,
      config.copyWith(
        davProps: config.davProps ?? ref.read(davSettingProvider),
        // A backup carries no auth key; the one entered here stays.
        tailscale: config.tailscale.copyWith(
          authKey: ref.read(tailscaleSettingProvider).authKey,
        ),
        vpnProps: config.vpnProps.copyWith(
          accessControlProps: accessControlProps,
        ),
      ),
    );
    if (unusableMixedPort(patchJson) case final value?) {
      dialogs.showMixedPortReset(value, config.patchClashConfig.mixedPort);
    }
  }

  /// The files go in before the rows that name them, so the returned callback
  /// is how a restore whose rows fail takes them back out.
  Future<Future<void> Function()> _copyStagedFiles(
    DatabaseSnapshot snapshot,
    String stagingDirPath, {
    bool isOverride = false,
    bool includeAdBlock = true,
  }) async {
    final homeDirPath = await appPath.homeDirPath;
    final replacedDirPath = join(stagingDirPath, 'replaced');
    final changes = <String, File?>{};
    final adBlockEntries = includeAdBlock
        ? await _adBlockFileEntries(
            join(stagingDirPath, adBlockSourceDirectoryName),
          )
        : <String>[];
    if (includeAdBlock) {
      for (final entry in [
        BackupEntries.adBlockRuleSet,
        BackupEntries.adBlockExtra,
        BackupEntries.adBlockIpRuleSet,
      ]) {
        if (await File(BackupEntries.resolve(stagingDirPath, entry)).exists()) {
          adBlockEntries.add(entry);
        }
      }
    }
    // A merge folds the archive's ad blocking sources into the ones already
    // here, and it reads the staged copies itself. Copying them first would
    // replace the user's list with the archive's, so the merge would start from
    // the archive and drop every source it does not carry.
    final copiedAdBlockEntries = isOverride
        ? adBlockEntries
        : const <String>[];
    for (final entry in BackupEntries.ofData(
      snapshot,
      adBlockEntries: copiedAdBlockEntries,
    )) {
      final staged = File(BackupEntries.resolve(stagingDirPath, entry));
      if (await staged.exists()) changes[entry] = staged;
    }
    if (isOverride && adBlockEntries.isNotEmpty) {
      final existingAdBlock = await _adBlockFileEntries(
        await appPath.adBlockDirPath,
      );
      for (final entry in existingAdBlock) {
        changes.putIfAbsent(entry, () => null);
      }
    }
    final sources = {
      if (snapshot.mitmModules.any((module) => module.isRemote))
        for (final row in await database.mitmModulesDao.query().get())
          row.id: row.url,
    };
    for (final module in snapshot.mitmModules) {
      if (module.isRemote && sources[module.id] == module.url) continue;
      // A module's filename identifies its id, not the source granted consent.
      changes.putIfAbsent(BackupEntries.mitmModule(module), () => null);
    }

    Future<void> replace(File target, File? source) async {
      if (source == null) {
        await target.safeDelete();
      } else {
        await source.safeCopy(target.path);
      }
    }

    final originals = <File, File?>{};
    Future<void> putBack() async {
      for (final MapEntry(key: target, value: original) in originals.entries) {
        await replace(target, original);
      }
    }

    try {
      for (final MapEntry(key: entry, value: staged) in changes.entries) {
        final target = File(BackupEntries.resolve(homeDirPath, entry));
        if (await target.exists()) {
          final original = File(BackupEntries.resolve(replacedDirPath, entry));
          await target.safeCopy(original.path);
          originals[target] = original;
        } else if (staged != null) {
          originals[target] = null;
        }
        await replace(target, staged);
      }
    } catch (_) {
      await putBack();
      rethrow;
    }
    return putBack;
  }

  Future<void> _clearReplacedProviderCaches(
    List<ClashProvider> previousProviders,
  ) async {
    final kept = (await database.clashProvidersDao.fileNames().get()).toSet();
    for (final provider in previousProviders) {
      if (kept.contains(provider.fileName)) {
        continue;
      }
      await File(await provider.path).safeDelete();
      await File(await provider.legacyCompiledPath).safeDelete();
    }
  }
}
