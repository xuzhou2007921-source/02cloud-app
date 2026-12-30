import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

const _hy2 = PortalNode(
  name: '新加坡—01',
  protocol: 'hysteria2',
  host: 'node1.example.com',
  port: 443,
  credential: 'fixture-password',
  params: {'sni': 'node1.example.com'},
);
const _nodes = [_hy2];

void main() {
  group('RoutingRules sanitization & safeguard', () {
    test('always preserves 02yun.top in direct_domains even if server omits it', () {
      final rules = RoutingRules.tryFromJson({
        'direct_domains': <String>[],
        'proxy_domains': ['openai.com'],
        'rules_version': 2,
      })!;
      expect(rules.directDomains, ['02yun.top']);
      expect(rules.proxyDomains, ['openai.com']);
      expect(rules.rulesVersion, 2);
    });

    test('never allows 02yun.top or direct domains into proxy_domains', () {
      final rules = RoutingRules.tryFromJson({
        'direct_domains': ['example.cn'],
        'proxy_domains': ['02yun.top', 'EXAMPLE.CN', 'claude.ai'],
        'rules_version': 3,
      })!;
      expect(rules.directDomains, ['02yun.top', 'example.cn']);
      expect(rules.proxyDomains, ['claude.ai']);
    });

    test('filters invalid domains, lowercases, deduplicates, and caps at 200', () {
      final many = [
        '  Example.COM ',
        'example.com',
        'http://bad.com',
        'https://bad.com/path',
        '*.wildcard.com',
        'bad.com:443',
        '1.2.3.4',
        'localhost',
        'has space.com',
        '',
        for (var i = 0; i < 250; i++) 'd$i.test.org',
      ];
      final rules = RoutingRules.tryFromJson({
        'direct_domains': many,
        'proxy_domains': many,
        'rules_version': 4,
      })!;
      expect(rules.directDomains.length, RoutingRules.maxDomainsPerList);
      expect(rules.directDomains.first, '02yun.top');
      expect(rules.directDomains, contains('example.com'));
      expect(rules.directDomains.any((d) => d.contains('bad.com')), isFalse);
      expect(rules.directDomains.any((d) => d.contains('*')), isFalse);
      expect(rules.directDomains.contains('1.2.3.4'), isFalse);
      // Since all valid domains from `many` landed in direct, proxy must exclude them.
      expect(rules.proxyDomains.contains('example.com'), isFalse);
    });

    test('returns null when routing block is missing or unrelated (keeps cache)', () {
      expect(RoutingRules.tryFromJson(null), isNull);
      expect(RoutingRules.tryFromJson(<String, dynamic>{}), isNull);
      final me = MeInfo.fromJson({
        'user': {'username': 'tester'},
        'client_config': {'support_qq': '3309259623'},
      });
      expect(me.clientConfig.routing, isNull);
    });
  });

  group('SingBoxConfig applies server routing rules', () {
    final custom = RoutingRules.sanitized(
      directDomains: ['02yun.top', 'custom-direct.cn'],
      proxyDomains: ['openai.com', 'claude.ai'],
      rulesVersion: 5,
    );

    test('rule mode: direct_domains -> direct-dns/direct, proxy_domains -> proxy before CN', () {
      final c = SingBoxConfig.build(
        nodes: _nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
        ruleSetDir: '/data/rules',
        routing: custom,
      );
      final dnsRules = ((c['dns'] as Map)['rules'] as List)
          .cast<Map<String, dynamic>>();
      expect(dnsRules.first['domain_suffix'], ['02yun.top', 'custom-direct.cn']);
      expect(dnsRules.first['server'], 'direct-dns');
      expect(
        dnsRules.any(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('openai.com') == true &&
              r['server'] == 'fakeip',
        ),
        isTrue,
      );

      final routeRules = ((c['route'] as Map)['rules'] as List)
          .cast<Map<String, dynamic>>();
      final directIdx = routeRules.indexWhere(
        (r) =>
            (r['domain_suffix'] as List?)?.contains('custom-direct.cn') == true &&
            r['outbound'] == 'direct',
      );
      final proxyIdx = routeRules.indexWhere(
        (r) =>
            (r['domain_suffix'] as List?)?.contains('openai.com') == true &&
            r['outbound'] == 'proxy',
      );
      final cnIdx = routeRules.indexWhere(
        (r) => (r['rule_set'] as List?)?.contains('geosite-cn') == true,
      );
      expect(directIdx, greaterThanOrEqualTo(0));
      expect(proxyIdx, greaterThan(directIdx));
      expect(cnIdx, greaterThan(proxyIdx));
    });

    test('global mode: direct_domains still direct, proxy_domains rule omitted', () {
      final c = SingBoxConfig.build(
        nodes: _nodes,
        mode: RouteMode.global,
        clashSecret: 'x',
        routing: custom,
      );
      final dnsRules = ((c['dns'] as Map)['rules'] as List)
          .cast<Map<String, dynamic>>();
      expect(dnsRules.first['domain_suffix'], ['02yun.top', 'custom-direct.cn']);
      expect(dnsRules.first['server'], 'direct-dns');

      final routeRules = ((c['route'] as Map)['rules'] as List)
          .cast<Map<String, dynamic>>();
      expect(
        routeRules.any(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('custom-direct.cn') == true &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
      expect(
        routeRules.any(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('openai.com') == true &&
              r['outbound'] == 'proxy',
        ),
        isFalse,
      );
    });
  });

  group('applyRoutingUpdate cache fallback, hot-reload, and rollback', () {
    final v1 = RoutingRules.sanitized(
      directDomains: ['02yun.top'],
      proxyDomains: [],
      rulesVersion: 1,
    );
    final v2 = RoutingRules.sanitized(
      directDomains: ['02yun.top', 'example.cn'],
      proxyDomains: ['openai.com'],
      rulesVersion: 2,
    );

    test('null incoming preserves existing cached rules', () async {
      var saved = 0;
      var reconnected = 0;
      final out = await applyRoutingUpdate(
        current: v1,
        incoming: null,
        isConnected: true,
        saveCache: (_) async => saved++,
        reconnectWith: (_) async => reconnected++,
      );
      expect(out.activeRules.rulesVersion, 1);
      expect(out.changed, isFalse);
      expect(saved, 0);
      expect(reconnected, 0);
    });

    test('disconnected update saves cache without reconnecting', () async {
      RoutingRules? cached;
      var reconnected = 0;
      final out = await applyRoutingUpdate(
        current: v1,
        incoming: v2,
        isConnected: false,
        saveCache: (r) async => cached = r,
        reconnectWith: (_) async => reconnected++,
      );
      expect(out.changed, isTrue);
      expect(out.reconnected, isFalse);
      expect(out.activeRules.rulesVersion, 2);
      expect(cached?.rulesVersion, 2);
      expect(reconnected, 0);
    });

    test('connected update reconnects with new rules and reports notice', () async {
      final applied = <int>[];
      final out = await applyRoutingUpdate(
        current: v1,
        incoming: v2,
        isConnected: true,
        saveCache: (_) async {},
        reconnectWith: (r) async => applied.add(r.rulesVersion),
      );
      expect(out.changed, isTrue);
      expect(out.reconnected, isTrue);
      expect(out.rolledBack, isFalse);
      expect(out.activeRules.rulesVersion, 2);
      expect(applied, [2]);
      expect(out.notice, contains('v2'));
    });

    test('connected update rolls back cleanly when reconnect fails', () async {
      final savedVersions = <int>[];
      final reconnectAttempts = <int>[];
      final out = await applyRoutingUpdate(
        current: v1,
        incoming: v2,
        isConnected: true,
        saveCache: (r) async => savedVersions.add(r.rulesVersion),
        reconnectWith: (r) async {
          reconnectAttempts.add(r.rulesVersion);
          if (r.rulesVersion == 2) {
            throw Exception('simulated core restart failure');
          }
        },
      );
      expect(out.changed, isFalse);
      expect(out.rolledBack, isTrue);
      expect(out.activeRules.rulesVersion, 1);
      expect(savedVersions, [2, 1]);
      expect(reconnectAttempts, [2, 1]);
      expect(out.notice, contains('已自动恢复旧规则'));
    });
  });
}
