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
    test(
      'always preserves 02yun.top in direct_domains even if server omits it',
      () {
        final rules = RoutingRules.tryFromJson({
          'direct_domains': <String>[],
          'proxy_domains': ['openai.com'],
          'rules_version': 2,
        })!;
        expect(rules.directDomains, ['02yun.top']);
        expect(rules.proxyDomains, ['openai.com']);
        expect(rules.rulesVersion, 2);
      },
    );

    test('never allows 02yun.top or direct domains into proxy_domains', () {
      final rules = RoutingRules.tryFromJson({
        'direct_domains': ['example.cn'],
        'proxy_domains': ['02yun.top', 'EXAMPLE.CN', 'claude.ai'],
        'rules_version': 3,
      })!;
      expect(rules.directDomains, ['02yun.top', 'example.cn']);
      expect(rules.proxyDomains, ['claude.ai']);
    });

    test(
      'filters invalid domains, lowercases, deduplicates, and caps at 200',
      () {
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
      },
    );

    test(
      'returns null when routing block is missing or unrelated (keeps cache)',
      () {
        expect(RoutingRules.tryFromJson(null), isNull);
        expect(RoutingRules.tryFromJson(<String, dynamic>{}), isNull);
        final me = MeInfo.fromJson({
          'user': {'username': 'tester'},
          'client_config': {'support_qq': '3309259623'},
        });
        expect(me.clientConfig.routing, isNull);
      },
    );

    test('missing list field is not treated as clearing that list', () {
      // Only one list delivered -> keep cache (null), never wipe the
      // other list.
      expect(
        RoutingRules.tryFromJson({
          'proxy_domains': ['openai.com'],
          'rules_version': 9,
        }),
        isNull,
      );
      expect(
        RoutingRules.tryFromJson({
          'direct_domains': ['example.cn'],
          'rules_version': 9,
        }),
        isNull,
      );
      expect(RoutingRules.tryFromJson({'rules_version': 9}), isNull);
      // Explicit empty lists are a real delivery and do apply.
      final cleared = RoutingRules.tryFromJson({
        'direct_domains': <String>[],
        'proxy_domains': <String>[],
        'rules_version': 9,
      })!;
      expect(cleared.directDomains, ['02yun.top']);
      expect(cleared.proxyDomains, isEmpty);
    });

    test('version edge cases: v0 change applies, downgrade never applies', () {
      final v0a = RoutingRules.sanitized(
        directDomains: ['02yun.top'],
        proxyDomains: [],
        rulesVersion: 0,
      );
      final v0b = RoutingRules.sanitized(
        directDomains: ['02yun.top', 'example.cn'],
        proxyDomains: [],
        rulesVersion: 0,
      );
      expect(v0a.shouldApplyUpdate(v0b), isTrue);
      expect(v0a.shouldApplyUpdate(v0a), isFalse);

      final v5 = RoutingRules.sanitized(
        directDomains: ['02yun.top', 'example.cn'],
        proxyDomains: [],
        rulesVersion: 5,
      );
      final v3 = RoutingRules.sanitized(
        directDomains: ['02yun.top'],
        proxyDomains: ['openai.com'],
        rulesVersion: 3,
      );
      expect(v5.shouldApplyUpdate(v3), isFalse);
      expect(v3.shouldApplyUpdate(v5), isTrue);
      // Same version, same domains in different order: no reconnect.
      final v5reordered = RoutingRules.sanitized(
        directDomains: ['example.cn', '02yun.top'],
        proxyDomains: [],
        rulesVersion: 5,
      );
      expect(v5.shouldApplyUpdate(v5reordered), isFalse);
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
      // Direct domains: evaluate primary, respond on NOERROR, else
      // fall back to the backup resolver.
      final evaluate = dnsRules.firstWhere((r) => r['action'] == 'evaluate');
      expect(evaluate['domain_suffix'], ['02yun.top', 'custom-direct.cn']);
      expect(evaluate['server'], 'direct-dns');
      final respond = dnsRules.firstWhere((r) => r['action'] == 'respond');
      expect(respond['match_response'], 'direct-primary');
      expect(respond['response_rcode'], 'NOERROR');
      expect(
        dnsRules.any(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('custom-direct.cn') ==
                  true &&
              r['server'] == 'direct-dns-backup',
        ),
        isTrue,
      );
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
            (r['domain_suffix'] as List?)?.contains('custom-direct.cn') ==
                true &&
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

    test(
      'global mode: only mandatory 02yun.top direct, delivered lists omitted',
      () {
        final c = SingBoxConfig.build(
          nodes: _nodes,
          mode: RouteMode.global,
          clashSecret: 'x',
          routing: custom,
        );
        final dnsRules = ((c['dns'] as Map)['rules'] as List)
            .cast<Map<String, dynamic>>();
        // Delivered direct domains must not leak into global mode DNS:
        // every direct-domain DNS rule carries only 02yun.top.
        for (final r in dnsRules) {
          final suffixes = (r['domain_suffix'] as List?)?.cast<String>();
          if (suffixes != null) {
            expect(suffixes, isNot(contains('custom-direct.cn')));
            expect(suffixes, isNot(contains('openai.com')));
          }
        }
        final evaluate = dnsRules.firstWhere((r) => r['action'] == 'evaluate');
        expect(evaluate['domain_suffix'], ['02yun.top']);
        expect(evaluate['server'], 'direct-dns');

        final routeRules = ((c['route'] as Map)['rules'] as List)
            .cast<Map<String, dynamic>>();
        expect(
          routeRules.any(
            (r) =>
                (r['domain_suffix'] as List?)?.contains('02yun.top') == true &&
                r['outbound'] == 'direct',
          ),
          isTrue,
        );
        expect(
          routeRules.any(
            (r) =>
                (r['domain_suffix'] as List?)?.contains('custom-direct.cn') ==
                true,
          ),
          isFalse,
        );
        expect(
          routeRules.any(
            (r) =>
                (r['domain_suffix'] as List?)?.contains('openai.com') == true &&
                r['outbound'] == 'proxy',
          ),
          isFalse,
        );
      },
    );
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

    test(
      'connected update reconnects with new rules and reports notice',
      () async {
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
      },
    );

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
