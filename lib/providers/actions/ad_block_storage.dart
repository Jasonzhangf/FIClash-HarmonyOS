part of '../action.dart';

Future<List<AdBlockSource>> _readSources() async {
  final file = File(await appPath.adBlockSourcesPath);
  List<AdBlockSource>? stored;
  try {
    if (await file.exists()) {
      stored = decodeAdBlockSources(await file.readAsString());
    }
  } on FileSystemException {
    stored = null;
  }
  if (stored == null) {
    final defaults = await _defaultSources();
    await _writeSources(defaults);
    return defaults;
  }
  final sources = _ensureDefaultSources(stored);
  if (sources.length != stored.length) {
    await _writeSources(sources);
  }
  return sources;
}

Future<List<AdBlockSource>> _defaultSources() async {
  final extras = await _readExtraDomains();
  var builtin = adBlockBuiltinSource;
  final ruleSetFile = File(
    await appPath.getProviderCachePath(adBlockRuleSetFileName),
  );
  if (await ruleSetFile.exists()) {
    try {
      final merged = parseAdBlockExtra(await ruleSetFile.readAsString());
      final domains = merged
          .where((domain) => !extras.contains(domain))
          .toList();
      if (domains.isNotEmpty) {
        final path = await appPath.getAdBlockSourcePath(
          adBlockBuiltinSourceFileName,
        );
        await File(path).writeAsStringAtomically(encodeAdBlockRuleSet(domains));
        builtin = builtin.copyWith(
          count: domains.length,
          updatedAt: await File(path).lastModified(),
        );
      }
    } on FileSystemException {
      // The next refresh fetches the built-in list again.
    }
  }
  final extraPath = await appPath.getProviderCachePath(adBlockExtraFileName);
  return [
    builtin,
    adBlockExtraSource.copyWith(
      count: extras.length,
      updatedAt: await _modifiedAt(extraPath),
    ),
  ];
}

List<AdBlockSource> _ensureDefaultSources(List<AdBlockSource> sources) {
  final next = [...sources];
  if (!next.any((source) => source.id == adBlockBuiltinSourceId)) {
    next.insert(0, adBlockBuiltinSource);
  }
  if (!next.any((source) => source.id == adBlockExtraSourceId)) {
    next.add(adBlockExtraSource);
  }
  return next;
}

Future<void> _writeSources(List<AdBlockSource> sources) async {
  final path = await appPath.adBlockSourcesPath;
  await File(path).writeAsStringAtomically(encodeAdBlockSources(sources));
}

Future<String> _sourcePath(AdBlockSource source) async {
  if (source.type == AdBlockSourceType.extras) {
    return appPath.getProviderCachePath(adBlockExtraFileName);
  }
  final fileName = source.fileName.isNotEmpty
      ? source.fileName
      : source.type == AdBlockSourceType.builtin
      ? adBlockBuiltinSourceFileName
      : '$adBlockSourceFilePrefix${source.id}.txt';
  return appPath.getAdBlockSourcePath(fileName);
}

Future<List<String>> _readSourceDomains(AdBlockSource source) async {
  final path = await _sourcePath(source);
  try {
    final file = File(path);
    if (!await file.exists()) {
      return const [];
    }
    return parseAdBlockExtra(await file.readAsString());
  } on FileSystemException {
    return const [];
  }
}

Future<void> _writeSourceDomains(
  AdBlockSource source,
  List<String> domains,
) async {
  final path = await _sourcePath(source);
  await File(path).writeAsStringAtomically(encodeAdBlockRuleSet(domains));
}

Future<bool> _sourcesReady(List<AdBlockSource> sources) async {
  for (final source in sources) {
    if (!source.enabled || source.type == AdBlockSourceType.extras) {
      continue;
    }
    if (!await File(await _sourcePath(source)).exists()) {
      return false;
    }
  }
  return true;
}

Future<List<String>> _readExtraDomains() async {
  final path = await appPath.getProviderCachePath(adBlockExtraFileName);
  try {
    final file = File(path);
    if (!await file.exists()) {
      return const [];
    }
    return parseAdBlockExtra(await file.readAsString());
  } on FileSystemException {
    return const [];
  }
}

Future<Set<String>> _readBlockedIps() async {
  final path = await appPath.getProviderCachePath(adBlockIpRuleSetFileName);
  try {
    final file = File(path);
    if (!await file.exists()) {
      return const {};
    }
    return parseAdBlockIps(await file.readAsString()).toSet();
  } on FileSystemException {
    return const {};
  }
}

Future<DateTime?> _modifiedAt(String path) async {
  try {
    final file = File(path);
    return await file.exists() ? await file.lastModified() : null;
  } on FileSystemException {
    return null;
  }
}
