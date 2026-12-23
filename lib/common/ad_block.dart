import 'dart:convert';
import 'dart:io';

const adBlockFilterUrl =
    'https://adguardteam.github.io/AdGuardSDNSFilter/Filters/filter.txt';
const adBlockProviderLabel = 'flclash_ad_block';
const adBlockRuleSetName = 'flclash_ad_block';
const adBlockRuleSetFileName = '$adBlockRuleSetName.txt';
const adBlockExtraFileName = 'flclash_ad_block_extra.txt';
const adBlockSourcesFileName = 'flclash_ad_block_sources.json';
const adBlockSourceDirectoryName = 'ad_block';
const adBlockBuiltinSourceId = 'builtin';
const adBlockExtraSourceId = 'extras';
const adBlockBuiltinSourceFileName = 'flclash_ad_block_builtin.txt';
const adBlockSourceFilePrefix = 'flclash_ad_block_source_';
const adBlockBackupFileName = 'flclash_adblock_backup.json';
const adBlockBackupFormatVersion = 1;
const adBlockRefreshInterval = Duration(hours: 24);
const adBlockUpdatingKey = 'ad_block';
const adBlockIpProviderLabel = 'flclash_ad_block_ips';
const adBlockIpRuleSetFileName = 'flclash_ad_block_ips.txt';

enum AdBlockSourceType { builtin, subscription, local, extras }

class AdBlockSource {
  const AdBlockSource({
    required this.id,
    required this.type,
    this.name = '',
    this.url = '',
    this.fileName = '',
    this.enabled = true,
    this.count = 0,
    this.updatedAt,
  });

  final String id;
  final AdBlockSourceType type;
  final String name;
  final String url;
  final String fileName;
  final bool enabled;
  final int count;
  final DateTime? updatedAt;

  bool get isRemovable =>
      type == AdBlockSourceType.subscription || type == AdBlockSourceType.local;

  Map<String, Object?> toJson() {
    return {
      'id': id,
      'type': type.name,
      if (name.isNotEmpty) 'name': name,
      if (url.isNotEmpty) 'url': url,
      if (fileName.isNotEmpty) 'fileName': fileName,
      'enabled': enabled,
      'count': count,
      if (updatedAt case final updatedAt?)
        'updatedAt': updatedAt.millisecondsSinceEpoch,
    };
  }

  static AdBlockSource? fromJson(Object? json) {
    if (json is! Map) {
      return null;
    }
    final id = json['id'];
    final type = json['type'];
    if (id is! String || id.isEmpty || type is! String) {
      return null;
    }
    final sourceType = _adBlockSourceTypeOf(type);
    if (sourceType == null) {
      return null;
    }
    final name = json['name'];
    final url = json['url'];
    final fileName = json['fileName'];
    final enabled = json['enabled'];
    final count = json['count'];
    final updatedAt = json['updatedAt'];
    return AdBlockSource(
      id: id,
      type: sourceType,
      name: name is String ? name : '',
      url: url is String ? url : '',
      fileName: fileName is String ? fileName : '',
      enabled: enabled is bool ? enabled : true,
      count: count is int ? count : 0,
      updatedAt: updatedAt is int
          ? DateTime.fromMillisecondsSinceEpoch(updatedAt)
          : null,
    );
  }

  AdBlockSource copyWith({
    String? id,
    AdBlockSourceType? type,
    String? name,
    String? url,
    String? fileName,
    bool? enabled,
    int? count,
    DateTime? updatedAt,
  }) {
    return AdBlockSource(
      id: id ?? this.id,
      type: type ?? this.type,
      name: name ?? this.name,
      url: url ?? this.url,
      fileName: fileName ?? this.fileName,
      enabled: enabled ?? this.enabled,
      count: count ?? this.count,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

AdBlockSourceType? _adBlockSourceTypeOf(String name) {
  for (final type in AdBlockSourceType.values) {
    if (type.name == name) {
      return type;
    }
  }
  return null;
}

const adBlockBuiltinSource = AdBlockSource(
  id: adBlockBuiltinSourceId,
  type: AdBlockSourceType.builtin,
  fileName: adBlockBuiltinSourceFileName,
);

const adBlockExtraSource = AdBlockSource(
  id: adBlockExtraSourceId,
  type: AdBlockSourceType.extras,
  fileName: adBlockExtraFileName,
);

List<AdBlockSource> defaultAdBlockSources() => const [
  adBlockBuiltinSource,
  adBlockExtraSource,
];

String encodeAdBlockSources(Iterable<AdBlockSource> sources) =>
    jsonEncode([for (final source in sources) source.toJson()]);

class AdBlockBackupEntry {
  const AdBlockBackupEntry({required this.source, this.domains = const []});

  final AdBlockSource source;
  final List<String> domains;

  Map<String, Object?> toJson() {
    return {...source.toJson(), if (domains.isNotEmpty) 'domains': domains};
  }

  static AdBlockBackupEntry? fromJson(Object? json) {
    if (json is! Map) {
      return null;
    }
    final source = AdBlockSource.fromJson(json);
    if (source == null) {
      return null;
    }
    final rawDomains = json['domains'];
    final domains = <String>[];
    if (rawDomains is List) {
      final seen = <String>{};
      for (final item in rawDomains) {
        if (item is String) {
          final domain = item.trim().toLowerCase();
          if (isValidAdBlockDomain(domain) && seen.add(domain)) {
            domains.add(domain);
          }
        }
      }
    }
    return AdBlockBackupEntry(source: source, domains: domains);
  }
}

class AdBlockBackup {
  const AdBlockBackup({
    this.version = adBlockBackupFormatVersion,
    required this.entries,
  });

  final int version;
  final List<AdBlockBackupEntry> entries;

  String encode() => jsonEncode({
    'version': version,
    'sources': [for (final entry in entries) entry.toJson()],
  });

  static AdBlockBackup? decode(String content) {
    final trimmed = content.trim();
    if (!trimmed.startsWith('{')) {
      return null;
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) {
        return null;
      }
      final rawSources = decoded['sources'];
      if (rawSources is! List) {
        return null;
      }
      final entries = <AdBlockBackupEntry>[];
      for (final item in rawSources) {
        final entry = AdBlockBackupEntry.fromJson(item);
        if (entry != null) {
          entries.add(entry);
        }
      }
      final version = decoded['version'];
      return AdBlockBackup(
        version: version is int ? version : adBlockBackupFormatVersion,
        entries: entries,
      );
    } on FormatException {
      return null;
    }
  }
}

List<AdBlockSource>? decodeAdBlockSources(String source) {
  try {
    final decoded = jsonDecode(source);
    if (decoded is! List) {
      return null;
    }
    final sources = <AdBlockSource>[];
    for (final item in decoded) {
      final parsed = AdBlockSource.fromJson(item);
      if (parsed != null) {
        sources.add(parsed);
      }
    }
    return sources;
  } on FormatException {
    return null;
  }
}

String adBlockRule(String label) => 'RULE-SET,$label,REJECT';

String? blockRuleRawValue({String? host, String? ip}) {
  final trimmedHost = host?.trim() ?? '';
  final trimmedIp = ip?.trim() ?? '';
  if (trimmedHost.isNotEmpty && InternetAddress.tryParse(trimmedHost) == null) {
    return 'DOMAIN-SUFFIX,${trimmedHost.toLowerCase()},REJECT';
  }
  final address = trimmedIp.isNotEmpty ? trimmedIp : trimmedHost;
  final parsed = InternetAddress.tryParse(address);
  if (parsed == null) {
    return null;
  }
  final ipv4 = parsed.type == InternetAddressType.IPv4;
  return '${ipv4 ? 'IP-CIDR' : 'IP-CIDR6'},$address/${ipv4 ? 32 : 128},REJECT';
}

bool isAdBlockRuleSetStale(DateTime modifiedAt, DateTime now) =>
    now.difference(modifiedAt) >= adBlockRefreshInterval;

final _labelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
final _hostsLine = RegExp(r'^(?:0\.0\.0\.0|127\.0\.0\.1|::1?|::)\s+(.+)$');

bool isValidAdBlockDomain(String host) {
  if (host.isEmpty || host.length > 253 || !host.contains('.')) {
    return false;
  }
  final labels = host.split('.');
  if (labels.any((label) => !_labelPattern.hasMatch(label))) {
    return false;
  }
  return int.tryParse(labels.last) == null;
}

bool _hasBadFilterOption(String options) => options
    .split(',')
    .any((option) => option.trim().toLowerCase() == 'badfilter');

/// Turns an AdGuard filter into the bare domains a `domain` rule provider reads.
List<String> parseAdGuardDomains(String source) {
  final domains = <String>{};
  for (final rawLine in source.split('\n')) {
    var line = rawLine.trim();
    if (line.isEmpty ||
        line.startsWith('!') ||
        line.startsWith('#') ||
        line.startsWith('[') ||
        line.startsWith('@@')) {
      continue;
    }
    final hosts = _hostsLine.firstMatch(line);
    if (hosts != null) {
      for (final token in hosts[1]!.split(RegExp(r'\s+'))) {
        final domain = token.toLowerCase();
        if (isValidAdBlockDomain(domain)) {
          domains.add(domain);
        }
      }
      continue;
    }
    if (line.startsWith('||')) {
      line = line.substring(2);
    }
    final optionIndex = line.indexOf(r'$');
    if (optionIndex >= 0) {
      if (_hasBadFilterOption(line.substring(optionIndex + 1))) {
        continue;
      }
      line = line.substring(0, optionIndex);
    }
    while (line.endsWith('^') || line.endsWith('|')) {
      line = line.substring(0, line.length - 1);
    }
    final domain = line.toLowerCase();
    if (isValidAdBlockDomain(domain)) {
      domains.add(domain);
    }
  }
  return domains.toList();
}

List<String> parseAdBlockExtra(String source) {
  final domains = <String>{};
  for (final rawLine in source.split('\n')) {
    final domain = rawLine.trim().toLowerCase();
    if (isValidAdBlockDomain(domain)) {
      domains.add(domain);
    }
  }
  return domains.toList();
}

List<String> mergeAdBlockDomains(
  Iterable<String> domains,
  Iterable<String> extra,
) {
  final merged = <String>{...domains, ...extra};
  return merged.toList();
}

String encodeAdBlockRuleSet(Iterable<String> domains) =>
    domains.map((domain) => '$domain\n').join();

/// Whether [host] or one of its parent domains is in [domains], as a
/// `domain` rule provider matches.
bool isAdBlockedDomain(Set<String> domains, String host) {
  var candidate = host.trim().toLowerCase();
  while (candidate.isNotEmpty) {
    if (domains.contains(candidate)) {
      return true;
    }
    final dot = candidate.indexOf('.');
    if (dot < 0) {
      return false;
    }
    candidate = candidate.substring(dot + 1);
  }
  return false;
}

List<String> parseAdBlockIps(String source) {
  final ips = <String>{};
  for (final rawLine in source.split('\n')) {
    final ip = rawLine.trim();
    if (InternetAddress.tryParse(ip) != null) {
      ips.add(ip);
    }
  }
  return ips.toList();
}

String encodeAdBlockIps(Iterable<String> ips) =>
    ips.map((ip) => '$ip\n').join();
