import 'package:fl_clash/common/ad_block.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('converts AdGuard domain rules to bare domains', () {
    final domains = parseAdGuardDomains('''
! comment
[Adblock Plus 2.0]
||ads.example^
||tracker.example^\$important
||plain.example
||plain.example^
@@||allowed.example^
||wild*.example^
||bad-.example^
||bad_.example^
||1.2.3.4^
||Upper.Example^
/regex/
|single.example^
vkcdnservice.appspot.com^
.leadingdot.example^
wykop.pl\$badfilter
0.0.0.0 hosts.example
127.0.0.1 host2.example # inline
''');

    expect(domains, [
      'ads.example',
      'tracker.example',
      'plain.example',
      'upper.example',
      'vkcdnservice.appspot.com',
      'hosts.example',
      'host2.example',
    ]);
  });

  test('skips badfilter and exception rules', () {
    final domains = parseAdGuardDomains('''
||kept.example^
||disabled.example^\$badfilter
||also-disabled.example^\$important,badfilter
@@||kept.example^
||*.wild.example^
''');

    expect(domains, ['kept.example']);
  });

  test('builds a REJECT rule for the provider label', () {
    expect(adBlockRule('flclash_ad_block'), 'RULE-SET,flclash_ad_block,REJECT');
  });

  test('rejects hosts the core cannot use as domains', () {
    expect(isValidAdBlockDomain('ads.example'), isTrue);
    expect(isValidAdBlockDomain('1.2.3.4'), isFalse);
    expect(isValidAdBlockDomain('bad-.example'), isFalse);
    expect(isValidAdBlockDomain('nodot'), isFalse);
  });

  test('encodes one domain per line', () {
    expect(
      encodeAdBlockRuleSet(['a.example', 'b.example']),
      'a.example\nb.example\n',
    );
  });

  test('parses extra domains, trimming, lowercasing and dropping invalid', () {
    final domains = parseAdBlockExtra('''
  Ads.Example
ads.example
bad-.example
1.2.3.4
nodot
tracker.example
  TRACKER.EXAMPLE  
''');

    expect(domains, ['ads.example', 'tracker.example']);
  });

  test('merges domains keeping the filter list first and the extra after', () {
    final merged = mergeAdBlockDomains(
      ['a.example', 'b.example'],
      ['b.example', 'c.example'],
    );

    expect(merged, ['a.example', 'b.example', 'c.example']);
  });

  test('builds the raw block rule for a domain host in lowercase', () {
    expect(
      blockRuleRawValue(host: '  Ads.Example  '),
      'DOMAIN-SUFFIX,ads.example,REJECT',
    );
    expect(
      blockRuleRawValue(host: 'ads.example', ip: '1.2.3.4'),
      'DOMAIN-SUFFIX,ads.example,REJECT',
    );
  });

  test('builds the raw block rule for IPv4 and IPv6 addresses', () {
    expect(blockRuleRawValue(ip: '1.2.3.4'), 'IP-CIDR,1.2.3.4/32,REJECT');
    expect(
      blockRuleRawValue(ip: '2001:db8::1'),
      'IP-CIDR6,2001:db8::1/128,REJECT',
    );
    expect(blockRuleRawValue(host: '10.0.0.1'), 'IP-CIDR,10.0.0.1/32,REJECT');
    expect(
      blockRuleRawValue(host: '2001:DB8::1'),
      'IP-CIDR6,2001:DB8::1/128,REJECT',
    );
  });

  test('returns no raw block rule without a host or an address', () {
    expect(blockRuleRawValue(), isNull);
    expect(blockRuleRawValue(host: '  ', ip: ''), isNull);
    expect(blockRuleRawValue(ip: 'not-an-address'), isNull);
  });

  test('a rule set is stale after the refresh interval', () {
    final now = DateTime(2026);

    expect(
      isAdBlockRuleSetStale(now.subtract(const Duration(hours: 23)), now),
      isFalse,
    );
    expect(
      isAdBlockRuleSetStale(now.subtract(const Duration(hours: 24)), now),
      isTrue,
    );
  });

  test('starts with the built-in list and the quick-added domains', () {
    final sources = defaultAdBlockSources();

    expect(sources.map((source) => source.id), [
      adBlockBuiltinSourceId,
      adBlockExtraSourceId,
    ]);
    expect(sources.first.type, AdBlockSourceType.builtin);
    expect(sources.last.type, AdBlockSourceType.extras);
    expect(sources.every((source) => source.enabled), isTrue);
    expect(sources.every((source) => !source.isRemovable), isTrue);
  });

  test('round trips sources through JSON and keeps their state', () {
    final sources = [
      adBlockBuiltinSource.copyWith(
        count: 2,
        updatedAt: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      ),
      const AdBlockSource(
        id: 'subscription',
        type: AdBlockSourceType.subscription,
        name: 'My list',
        url: 'https://example.com/ads.txt',
        fileName: 'flclash_ad_block_source_subscription.txt',
        enabled: false,
        count: 3,
      ),
    ];

    final decoded = decodeAdBlockSources(encodeAdBlockSources(sources));

    expect(decoded, isNotNull);
    expect(decoded!.map((source) => source.id), ['builtin', 'subscription']);
    expect(decoded.first.count, 2);
    expect(
      decoded.first.updatedAt,
      DateTime.fromMillisecondsSinceEpoch(1700000000000),
    );
    expect(decoded.last.name, 'My list');
    expect(decoded.last.url, 'https://example.com/ads.txt');
    expect(decoded.last.enabled, isFalse);
    expect(decoded.last.count, 3);
    expect(decoded.last.isRemovable, isTrue);
  });

  test('drops unreadable source records and rejects invalid JSON', () {
    expect(decodeAdBlockSources('not json'), isNull);
    expect(decodeAdBlockSources('{}'), isNull);
    expect(
      decodeAdBlockSources(
        '[{"id":"ok","type":"local"},{"id":"bad","type":"unknown"},42]',
      )!.map((source) => source.id),
      ['ok'],
    );
  });

  test('a backup of the merged domains parses back to the same domains', () {
    final domains = mergeAdBlockDomains(
      ['base.example', 'tracker.example'],
      ['ads.example'],
    );

    final backup = encodeAdBlockRuleSet(domains);

    expect(backup, 'base.example\ntracker.example\nads.example\n');
    expect(parseAdGuardDomains(backup), domains);
  });

  test('round trips structured ad block backup and ignores flat text', () {
    final backup = AdBlockBackup(
      entries: [
        AdBlockBackupEntry(source: adBlockBuiltinSource.copyWith(count: 10)),
        const AdBlockBackupEntry(
          source: AdBlockSource(
            id: 'sub1',
            type: AdBlockSourceType.subscription,
            name: 'Sub',
            url: 'https://example.com/sub.txt',
            enabled: false,
            count: 2,
          ),
          domains: ['sub1.example', 'sub2.example'],
        ),
        AdBlockBackupEntry(
          source: adBlockExtraSource.copyWith(count: 1),
          domains: const ['extra.example'],
        ),
      ],
    );

    final decoded = AdBlockBackup.decode(backup.encode());

    expect(decoded, isNotNull);
    expect(decoded!.entries, hasLength(3));
    expect(decoded.entries[0].source.type, AdBlockSourceType.builtin);
    expect(decoded.entries[0].domains, isEmpty);
    expect(decoded.entries[1].source.url, 'https://example.com/sub.txt');
    expect(decoded.entries[1].source.enabled, isFalse);
    expect(decoded.entries[1].domains, ['sub1.example', 'sub2.example']);
    expect(decoded.entries[2].source.type, AdBlockSourceType.extras);
    expect(decoded.entries[2].domains, ['extra.example']);

    expect(AdBlockBackup.decode('base.example\nads.example\n'), isNull);
    expect(AdBlockBackup.decode('not json'), isNull);
  });
}
