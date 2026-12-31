import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud/src/app_state.dart';
import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/core.dart';
import 'package:cloud/src/models.dart';
import 'package:cloud/src/portal_api.dart';
import 'package:cloud/src/storage.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Fixture nodes only — fake credentials, never real ones.
const nodeA = PortalNode(
  name: '新加坡—01',
  protocol: 'hysteria2',
  host: 'a.example.com',
  port: 443,
  credential: 'cred-a',
  params: {},
);
const nodeB = PortalNode(
  name: '新加坡—02',
  protocol: 'vless',
  host: 'b.example.com',
  port: 2053,
  credential: '11111111-2222-3333-4444-555555555555',
  params: {},
);
const nodes = [nodeA, nodeB];

RoutingRules rulesFrom(Map<String, dynamic> routing) =>
    RoutingRules.tryFromJson(routing)!;

Map<String, dynamic> routingJson({
  List<dynamic>? groups,
  int version = 5,
  bool includeGroups = true,
}) => {
  'direct_domains': ['custom-direct.cn'],
  'proxy_domains': ['manual-proxy.example.com'],
  if (includeGroups) 'groups': ?groups,
  'rules_version': version,
};

List<Map<String, dynamic>> routeRulesOf(Map<String, dynamic> c) =>
    ((c['route'] as Map)['rules'] as List).cast<Map<String, dynamic>>();
List<Map<String, dynamic>> dnsRulesOf(Map<String, dynamic> c) =>
    ((c['dns'] as Map)['rules'] as List).cast<Map<String, dynamic>>();
List<Map<String, dynamic>> outboundsOf(Map<String, dynamic> c) =>
    (c['outbounds'] as List).cast<Map<String, dynamic>>();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.portal02.cloud/secure'),
        (call) async {
          final value = (call.arguments as Map)['value'] as String;
          return switch (call.method) {
            'encrypt' => 'enc:$value',
            'decrypt' => value.startsWith('enc:') ? value.substring(4) : null,
            _ => null,
          };
        },
      );

  group('strategy group parsing', () {
    test('delivered groups parse in order with defaults/domains/cidrs', () {
      final rules = rulesFrom(
        routingJson(
          groups: [
            {'name': '默认分流', 'default': 'auto', 'domains': [], 'cidrs': []},
            {
              'name': '人工智能',
              'default': 'auto',
              'domains': ['OpenAI.com', 'gemini.google.com'],
              'cidrs': [],
            },
            {
              'name': '电报消息',
              'default': 'direct',
              'domains': ['telegram.org'],
              'cidrs': ['149.154.160.0/20'],
            },
          ],
        ),
      );
      expect(rules.groups.map((g) => g.name), ['默认分流', '人工智能', '电报消息']);
      expect(rules.groups[1].domains, ['openai.com', 'gemini.google.com']);
      expect(rules.groups[2].defaultSelection, 'direct');
      expect(rules.groups[2].cidrs, ['149.154.160.0/20']);
      expect(rules.defaultGroup.tag, 'proxy');
      expect(rules.groups[1].tag, '人工智能');
    });

    test('bad groups are dropped one by one, good groups survive', () {
      final rules = rulesFrom(
        routingJson(
          groups: [
            {
              'name': '',
              'default': 'auto',
              'domains': ['a.example.com'],
            },
            {
              'name': 'auto',
              'default': 'auto',
              'domains': ['a.example.com'],
            },
            {
              'name': 'direct',
              'default': 'auto',
              'domains': ['a.example.com'],
            },
            {
              'name': 'proxy',
              'default': 'auto',
              'domains': ['a.example.com'],
            },
            // Bad default value.
            {
              'name': '坏默认',
              'default': '新加坡—01',
              'domains': ['a.example.com'],
            },
            // Missing default.
            {
              'name': '没默认',
              'domains': ['a.example.com'],
            },
            // Wrong field shapes.
            {'name': '坏域名表', 'default': 'auto', 'domains': 'a.example.com'},
            {'name': '坏地址表', 'default': 'auto', 'cidrs': '10.0.0.0/8'},
            // Nothing valid left to classify.
            {
              'name': '全是坏的',
              'default': 'auto',
              'domains': ['not a domain', 'http://bad.example.com'],
              'cidrs': ['999.0.0.0/8', '10.0.0.1'],
            },
            'not-a-map',
            {
              'name': '好组',
              'default': 'auto',
              'domains': ['good.example.com', 'bad domain', '02yun.top'],
              'cidrs': ['203.0.113.0/24', 'bogus'],
            },
            // Duplicate name: first good one wins.
            {
              'name': '好组',
              'default': 'direct',
              'domains': ['other.example.com'],
            },
          ],
        ),
      );
      // 默认分流 was not delivered, so it is inserted at the front.
      expect(rules.groups.map((g) => g.name), ['默认分流', '好组']);
      final good = rules.groups[1];
      expect(good.defaultSelection, 'auto');
      // Invalid entries filtered; 02yun.top never lands in a group.
      expect(good.domains, ['good.example.com']);
      expect(good.cidrs, ['203.0.113.0/24']);
    });

    test('默认分流 never carries domains/cidrs even if delivered', () {
      final rules = rulesFrom(
        routingJson(
          groups: [
            {
              'name': '默认分流',
              'default': 'direct',
              'domains': ['example.com'],
              'cidrs': ['203.0.113.0/24'],
            },
          ],
        ),
      );
      expect(rules.groups, hasLength(1));
      expect(rules.defaultGroup.defaultSelection, 'direct');
      expect(rules.defaultGroup.domains, isEmpty);
      expect(rules.defaultGroup.cidrs, isEmpty);
    });

    test('missing/invalid/all-bad groups fall back to built-in 7', () {
      for (final routing in [
        routingJson(includeGroups: false),
        routingJson(groups: null),
        {...routingJson(), 'groups': 'nope'},
        routingJson(groups: []),
        routingJson(
          groups: [
            {'name': '', 'default': 'auto'},
          ],
        ),
      ]) {
        final rules = rulesFrom(routing);
        expect(rules.groups.map((g) => g.name), [
          '默认分流',
          '人工智能',
          '谷歌服务',
          '电报消息',
          '海外抖音',
          '大陆抖音',
          '苹果服务',
        ], reason: '$routing');
      }
      final builtin = RoutingRules.defaults().groups;
      expect(builtin.first.domains, isEmpty);
      expect(
        builtin.firstWhere((g) => g.name == '大陆抖音').defaultSelection,
        'direct',
      );
      expect(
        builtin.firstWhere((g) => g.name == '苹果服务').defaultSelection,
        'direct',
      );
      for (final name in ['默认分流', '人工智能', '谷歌服务', '电报消息', '海外抖音']) {
        expect(
          builtin.firstWhere((g) => g.name == name).defaultSelection,
          'auto',
          reason: name,
        );
      }
      // AI before Google: gemini.google.com must classify as AI.
      final names = builtin.map((g) => g.name).toList();
      expect(names.indexOf('人工智能'), lessThan(names.indexOf('谷歌服务')));
      expect(
        builtin.firstWhere((g) => g.name == '人工智能').domains,
        containsAll(['openai.com', 'claude.ai', 'gemini.google.com']),
      );
      expect(
        builtin.firstWhere((g) => g.name == '电报消息').cidrs,
        contains('149.154.160.0/20'),
      );
    });

    test('groups survive the local cache round-trip', () {
      final rules = rulesFrom(
        routingJson(
          groups: [
            {'name': '默认分流', 'default': 'auto', 'domains': [], 'cidrs': []},
            {
              'name': '自定义组',
              'default': 'direct',
              'domains': ['example.com'],
              'cidrs': ['203.0.113.0/24'],
            },
          ],
        ),
      );
      final restored = RoutingRules.tryFromJson(
        jsonDecode(jsonEncode(rules.toJson())),
      )!;
      expect(restored.sameGroupsAs(rules), isTrue);
      expect(restored.groups[1].name, '自定义组');
    });

    test('cidr validation and normalization', () {
      expect(
        RoutingRules.normalizeCidr('149.154.160.0/20'),
        '149.154.160.0/20',
      );
      // Host bits are masked to the network address.
      expect(
        RoutingRules.normalizeCidr('149.154.175.9/20'),
        '149.154.160.0/20',
      );
      expect(RoutingRules.normalizeCidr('0.0.0.0/0'), '0.0.0.0/0');
      expect(
        RoutingRules.normalizeCidr('2001:b28:f23c::/47'),
        '2001:b28:f23c:0:0:0:0:0/47',
      );
      expect(
        RoutingRules.normalizeCidr('::ffff:203.0.113.0/120'),
        '0:0:0:0:0:ffff:cb00:7100/120',
      );
      for (final bad in [
        '149.154.160.0', // bare address, not a range
        '149.154.160.0/33',
        '149.154.160.0/-1',
        '999.154.160.0/20',
        '010.0.0.0/8', // leading zero: Go netip rejects it
        '2001:b28:f23c::/129',
        '2001:b28:f23c:::1/64',
        'fe80::1%eth0/64',
        'example.com/24',
        '',
        '/24',
        '10.0.0.0/',
      ]) {
        expect(RoutingRules.isValidCidr(bad), isFalse, reason: bad);
      }
    });
  });

  group('groups apply by content, not rules_version', () {
    test('same version, groups added: applies', () {
      // The server started delivering groups without bumping
      // rules_version; existing users must get them on next fetch.
      final before = rulesFrom(routingJson(includeGroups: false));
      final after = rulesFrom(
        routingJson(
          groups: [
            {'name': '默认分流', 'default': 'auto', 'domains': [], 'cidrs': []},
            {
              'name': '人工智能',
              'default': 'auto',
              'domains': ['openai.com'],
              'cidrs': [],
            },
          ],
        ),
      );
      expect(before.rulesVersion, after.rulesVersion);
      expect(before.shouldApplyUpdate(after), isTrue);
      expect(after.shouldApplyUpdate(after), isFalse);
    });

    test('group reorder is a change (classification priority)', () {
      Map<String, dynamic> group(String name, String domain) => {
        'name': name,
        'default': 'auto',
        'domains': [domain],
        'cidrs': [],
      };
      final a = rulesFrom(
        routingJson(
          groups: [group('甲组', 'a.example.com'), group('乙组', 'b.example.com')],
        ),
      );
      final b = rulesFrom(
        routingJson(
          groups: [group('乙组', 'b.example.com'), group('甲组', 'a.example.com')],
        ),
      );
      expect(a.shouldApplyUpdate(b), isTrue);
    });

    test('manual lists keep the monotonic version guard', () {
      final current = RoutingRules.sanitized(
        directDomains: ['example.cn'],
        rulesVersion: 5,
      );
      final stale = RoutingRules.sanitized(
        directDomains: ['other.cn'],
        rulesVersion: 3,
      );
      // Same (built-in) groups, lower version: stale lists rejected.
      expect(current.shouldApplyUpdate(stale), isFalse);
    });
  });

  group('config generation with groups', () {
    test('one selector per group, members and defaults', () {
      final c = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
        ruleSetDir: '/data/rules',
        groupSelections: {'人工智能': '新加坡—02', '苹果服务': '新加坡—01'},
      );
      final selectors = outboundsOf(c)
          .where((o) => o['type'] == 'selector')
          .toList();
      expect(selectors.map((o) => o['tag']), [
        'proxy',
        '人工智能',
        '谷歌服务',
        '电报消息',
        '海外抖音',
        '大陆抖音',
        '苹果服务',
      ]);
      for (final s in selectors) {
        expect(s['outbounds'], ['auto', '新加坡—01', '新加坡—02', 'direct']);
        expect(s['interrupt_exist_connections'], isTrue);
      }
      String defaultOf(String tag) =>
          selectors.firstWhere((o) => o['tag'] == tag)['default'] as String;
      expect(defaultOf('proxy'), 'auto');
      expect(defaultOf('人工智能'), '新加坡—02'); // user choice
      expect(defaultOf('谷歌服务'), 'auto'); // group default
      expect(defaultOf('大陆抖音'), 'direct'); // group default
      expect(defaultOf('苹果服务'), '新加坡—01'); // user choice over direct
      // Exactly one urltest, shared by every group.
      expect(outboundsOf(c).where((o) => o['type'] == 'urltest'), hasLength(1));
      expect((c['route'] as Map)['final'], 'proxy');
    });

    test('stale/invalid saved choice falls back to group default', () {
      final c = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
        groupSelections: {'人工智能': '不存在的节点', '大陆抖音': 'bogus'},
      );
      final selectors = outboundsOf(c)
          .where((o) => o['type'] == 'selector')
          .toList();
      expect(
        selectors.firstWhere((o) => o['tag'] == '人工智能')['default'],
        'auto',
      );
      expect(
        selectors.firstWhere((o) => o['tag'] == '大陆抖音')['default'],
        'direct',
      );
    });

    test('route order: private/manual/groups/CN/final, AI before Google', () {
      final c = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
        ruleSetDir: '/data/rules',
        routing: rulesFrom(routingJson(includeGroups: false)),
      );
      final rules = routeRulesOf(c);
      int idx(bool Function(Map<String, dynamic>) test) =>
          rules.indexWhere(test);
      bool hasDomain(Map<String, dynamic> r, String d) =>
          (r['domain_suffix'] as List?)?.contains(d) == true;

      final privateIdx = idx((r) => r['ip_is_private'] == true);
      final manualDirectIdx = idx(
        (r) => hasDomain(r, 'custom-direct.cn') && r['outbound'] == 'direct',
      );
      final manualProxyIdx = idx(
        (r) =>
            hasDomain(r, 'manual-proxy.example.com') &&
            r['outbound'] == 'proxy',
      );
      final aiIdx = idx(
        (r) => hasDomain(r, 'openai.com') && r['outbound'] == '人工智能',
      );
      final googleIdx = idx(
        (r) => hasDomain(r, 'google.com') && r['outbound'] == '谷歌服务',
      );
      final telegramCidrIdx = idx(
        (r) =>
            (r['ip_cidr'] as List?)?.contains('149.154.160.0/20') == true &&
            r['outbound'] == '电报消息',
      );
      final cnIdx = idx(
        (r) => (r['rule_set'] as List?)?.contains('geosite-cn') == true,
      );
      final genericQuicIdx = rules.lastIndexWhere(
        (r) =>
            r['action'] == 'reject' &&
            r['network'] == 'udp' &&
            r['port'] == 443 &&
            !r.containsKey('domain_suffix') &&
            !r.containsKey('ip_cidr'),
      );
      for (final i in [
        privateIdx,
        manualDirectIdx,
        manualProxyIdx,
        aiIdx,
        googleIdx,
        telegramCidrIdx,
        cnIdx,
        genericQuicIdx,
      ]) {
        expect(i, greaterThanOrEqualTo(0));
      }
      expect(privateIdx, lessThan(manualDirectIdx));
      expect(manualDirectIdx, lessThan(manualProxyIdx));
      expect(manualProxyIdx, lessThan(aiIdx));
      // Overlapping suffixes: AI group is generated before Google.
      expect(aiIdx, lessThan(googleIdx));
      expect(googleIdx, lessThan(cnIdx));
      expect(telegramCidrIdx, lessThan(cnIdx));
      expect(cnIdx, lessThan(genericQuicIdx));
      expect((c['route'] as Map)['final'], 'proxy');

      // QUIC to a proxied group is rejected before its rule; QUIC
      // to a direct-default group （大陆抖音/苹果服务） is untouched.
      final aiQuicIdx = idx(
        (r) =>
            hasDomain(r, 'openai.com') &&
            r['action'] == 'reject' &&
            r['network'] == 'udp' &&
            r['port'] == 443,
      );
      expect(aiQuicIdx, greaterThanOrEqualTo(0));
      expect(aiQuicIdx, lessThan(aiIdx));
      expect(
        rules.any((r) => hasDomain(r, 'douyin.com') && r['action'] == 'reject'),
        isFalse,
      );
      expect(
        rules.any((r) => hasDomain(r, 'apple.com') && r['action'] == 'reject'),
        isFalse,
      );
      // Direct-default groups still classify to their selector.
      expect(
        rules.any((r) => hasDomain(r, 'apple.com') && r['outbound'] == '苹果服务'),
        isTrue,
      );
    });

    test('group DNS follows effective selection, manual < group < CN', () {
      final c = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
        ruleSetDir: '/data/rules',
        routing: rulesFrom(routingJson(includeGroups: false)),
      );
      final dns = dnsRulesOf(c);
      bool hasDomain(Map<String, dynamic> r, String d) =>
          (r['domain_suffix'] as List?)?.contains(d) == true;
      // 苹果服务 defaults to direct: direct-DNS trio, never fakeip.
      final appleEval = dns.indexWhere(
        (r) => hasDomain(r, 'apple.com') && r['action'] == 'evaluate',
      );
      expect(appleEval, greaterThanOrEqualTo(0));
      expect(dns[appleEval]['server'], 'direct-dns');
      expect(
        dns.any((r) => hasDomain(r, 'apple.com') && r['server'] == 'fakeip'),
        isFalse,
      );
      // 人工智能 defaults to auto: fakeip A/AAAA + remote rest.
      expect(
        dns.any(
          (r) =>
              hasDomain(r, 'openai.com') &&
              r['server'] == 'fakeip' &&
              (r['query_type'] as List).contains('A'),
        ),
        isTrue,
      );
      // Order: manual proxy DNS, then group DNS, then geosite-cn.
      final manualIdx = dns.indexWhere(
        (r) => hasDomain(r, 'manual-proxy.example.com'),
      );
      final groupIdx = dns.indexWhere((r) => hasDomain(r, 'openai.com'));
      final cnIdx = dns.indexWhere((r) => r['rule_set'] == 'geosite-cn');
      expect(manualIdx, lessThan(groupIdx));
      expect(groupIdx, lessThan(cnIdx));

      // Flipping selections flips DNS treatment.
      final flipped = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
        groupSelections: {'人工智能': 'direct', '苹果服务': '新加坡—01'},
      );
      final flippedDns = dnsRulesOf(flipped);
      expect(
        flippedDns.any(
          (r) => hasDomain(r, 'openai.com') && r['action'] == 'evaluate',
        ),
        isTrue,
      );
      expect(
        flippedDns.any(
          (r) => hasDomain(r, 'apple.com') && r['server'] == 'fakeip',
        ),
        isTrue,
      );
    });

    test('global/direct modes: no classification, selectors stay', () {
      for (final mode in [RouteMode.global, RouteMode.direct]) {
        final c = SingBoxConfig.build(
          nodes: nodes,
          mode: mode,
          clashSecret: 'x',
          ruleSetDir: '/data/rules',
          routing: rulesFrom(routingJson(includeGroups: false)),
        );
        final rules = routeRulesOf(c);
        expect(
          rules.any((r) => r['outbound'] == '人工智能'),
          isFalse,
          reason: '$mode',
        );
        expect(
          dnsRulesOf(c).any(
            (r) =>
                (r['domain_suffix'] as List?)?.contains('openai.com') == true,
          ),
          isFalse,
          reason: '$mode',
        );
        expect(
          outboundsOf(c).where((o) => o['type'] == 'selector'),
          hasLength(7),
          reason: '$mode',
        );
        expect(
          (c['route'] as Map)['final'],
          mode == RouteMode.direct ? 'direct' : 'proxy',
        );
      }
    });

    test('a node named like a group is dropped, config stays valid', () {
      const clashNode = PortalNode(
        name: '人工智能',
        protocol: 'hysteria2',
        host: 'c.example.com',
        port: 443,
        credential: 'cred-c',
        params: {},
      );
      final dropped = <String>[];
      final c = SingBoxConfig.build(
        nodes: [nodeA, clashNode],
        mode: RouteMode.rule,
        clashSecret: 'x',
        onNodeDropped: (name, reason) => dropped.add('$name:$reason'),
      );
      expect(dropped, ['人工智能:reserved name']);
      final tags = outboundsOf(c).map((o) => o['tag']).toList();
      expect(tags.where((t) => t == '人工智能'), hasLength(1));
    });
  });

  group('build-number update detection', () {
    ClientUpdate update(String version, int? build) => ClientUpdate(
      version: version,
      downloadPath: '/downloads/x.apk',
      sha256: 'a' * 64,
      buildCode: build,
    );

    test('parses build_code, ignores junk', () {
      expect(
        ClientUpdate.fromJson({'version': '3.0.0', 'build_code': 301})
            .buildCode,
        301,
      );
      expect(
        ClientUpdate.fromJson({'version': '3.0.0', 'build_code': '301'})
            .buildCode,
        301,
      );
      expect(ClientUpdate.fromJson({'version': '3.0.0'}).buildCode, isNull);
      expect(
        ClientUpdate.fromJson({'version': '3.0.0', 'build_code': 0}).buildCode,
        isNull,
      );
      expect(
        ClientUpdate.fromJson({'version': '3.0.0', 'build_code': 'x'})
            .buildCode,
        isNull,
      );
    });

    test('same version: higher build prompts, equal/lower does not', () {
      expect(update('3.0.0', 301).isNewerThan('3.0.0', 300), isTrue);
      expect(update('3.0.0', 300).isNewerThan('3.0.0', 300), isFalse);
      expect(update('3.0.0', 299).isNewerThan('3.0.0', 300), isFalse);
    });

    test('no build_code: version-only fallback', () {
      expect(update('3.0.0', null).isNewerThan('3.0.0', 300), isFalse);
      expect(update('3.0.1', null).isNewerThan('3.0.0', 300), isTrue);
      expect(update('2.0.8', 999).isNewerThan('3.0.0', 300), isFalse);
      expect(update('3.1.0', 1).isNewerThan('3.0.0', 300), isTrue);
    });

    test('dismiss key separates same-version builds', () {
      expect(update('3.0.0', 301).dismissKey, '3.0.0+301');
      expect(update('3.0.0', null).dismissKey, '3.0.0');
    });
  });

  group('app state group selection', () {
    test('legacy selected_node migrates to 默认分流', () async {
      final m = await makeState(
        core: FakeCore(),
        clash: FakeClash(),
        preset: {'selected_node': '新加坡—02'},
      );
      expect(m.state.selectedNode, '新加坡—02');
      expect(
        m.state.selectionForGroup(m.state.routingRules.defaultGroup),
        '新加坡—02',
      );
      await m.state.connect();
      final config = jsonDecode(m.core.configs.last) as Map<String, dynamic>;
      final proxy = outboundsOf(config).firstWhere((o) => o['tag'] == 'proxy');
      expect(proxy['default'], '新加坡—02');
      // Every group's selection is applied to the core on connect.
      expect(
        m.clash.puts.map((p) => p.$1),
        containsAll([
          '/proxies/proxy',
          '/proxies/${Uri.encodeComponent('人工智能')}',
          '/proxies/${Uri.encodeComponent('苹果服务')}',
        ]),
      );
      expect(
        m.clash.puts.firstWhere((p) => p.$1 == '/proxies/proxy').$2,
        '新加坡—02',
      );
    });

    test('connected switch: node change instant, direct crossing '
        'reconnects to recompute DNS/QUIC (301)', () async {
      final m = await makeState(core: FakeCore(), clash: FakeClash());
      await m.state.connect();
      var starts = m.core.startCount;
      // auto -> node: selector only, no core restart.
      await m.state.selectGroup('人工智能', '新加坡—02');
      expect(m.core.startCount, starts);
      starts = m.core.startCount;
      m.clash.puts.clear();
      // node -> direct crosses the boundary: DNS/QUIC rules in the
      // generated config depend on it, so the core reconnects once.
      await m.state.selectGroup('人工智能', 'direct');
      expect(m.core.startCount, starts + 1);
      // Selector switch first, then the reconnect reapplies every
      // group's selection to the fresh core.
      expect(
        m.clash.puts.first,
        ('/proxies/${Uri.encodeComponent('人工智能')}', 'direct'),
      );
      expect(m.state.groupSelections['人工智能'], 'direct');
      expect(m.state.storage.groupSelections['人工智能'], 'direct');
      expect(
        m.state.groupSelectionLabel(
          m.state.strategyGroups.firstWhere((g) => g.name == '人工智能'),
        ),
        '直连',
      );
    });

    test('default group and node picker stay in sync both ways', () async {
      final m = await makeState(core: FakeCore(), clash: FakeClash());
      await m.state.connect();
      await m.state.selectNode('新加坡—01');
      expect(m.state.groupSelections['默认分流'], '新加坡—01');
      expect(m.state.storage.selectedNode, '新加坡—01');
      await m.state.selectGroup('默认分流', 'direct');
      expect(m.state.selectedNode, 'direct');
      expect(m.state.storage.selectedNode, 'direct');
      expect(m.state.currentNodeLabel, '直连');
      expect(m.state.health, HealthState.healthy);
    });

    test('failed live switch keeps the saved choice and says so', () async {
      final m = await makeState(core: FakeCore(), clash: FakeClash());
      await m.state.connect();
      await m.state.selectGroup('谷歌服务', '新加坡—01');
      m.clash.failTags.add('谷歌服务');
      await expectLater(
        m.state.selectGroup('谷歌服务', 'direct'),
        throwsA(
          isA<CoreException>().having(
            (e) => e.message,
            'message',
            contains('已恢复原来的选择'),
          ),
        ),
      );
      expect(m.state.groupSelections['谷歌服务'], '新加坡—01');
      expect(m.state.storage.groupSelections['谷歌服务'], '新加坡—01');
    });

    test('disconnected switch only saves', () async {
      final m = await makeState(core: FakeCore(), clash: FakeClash());
      await m.state.selectGroup('电报消息', '新加坡—02');
      expect(m.core.startCount, 0);
      expect(m.clash.puts, isEmpty);
      expect(m.state.storage.groupSelections['电报消息'], '新加坡—02');
      await m.state.connect();
      final config = jsonDecode(m.core.configs.last) as Map<String, dynamic>;
      expect(
        outboundsOf(config).firstWhere((o) => o['tag'] == '电报消息')['default'],
        '新加坡—02',
      );
    });

    test(
      'groups arriving at same rules_version hot-reload live tunnel',
      () async {
        final api = FakeApi();
        final m = await makeState(
          core: FakeCore(),
          clash: FakeClash(),
          api: api,
        );
        await m.state.connect();
        final starts = m.core.startCount;
        expect(m.state.strategyGroups.map((g) => g.name), contains('人工智能'));
        // Server now delivers groups, rules_version unchanged (5).
        api.routing = routingJson(
          groups: [
            {'name': '默认分流', 'default': 'auto', 'domains': [], 'cidrs': []},
            {
              'name': '自定义组',
              'default': 'auto',
              'domains': ['example.com'],
              'cidrs': [],
            },
          ],
        );
        await m.state.refresh();
        expect(m.state.strategyGroups.map((g) => g.name), ['默认分流', '自定义组']);
        expect(m.core.startCount, starts + 1);
        final config = jsonDecode(m.core.configs.last) as Map<String, dynamic>;
        expect(outboundsOf(config).map((o) => o['tag']), contains('自定义组'));
        expect(m.state.health, HealthState.healthy);
      },
    );

    test('pending same-version update judged by build', () async {
      final failed = await makeState(
        core: FakeCore(),
        clash: FakeClash(),
        preset: {
          'pending_update_version': '3.0.0',
          'pending_update_build': 301,
        },
      );
      expect(failed.state.updateFailureNotice, contains('没装上'));

      final installed = await makeState(
        core: FakeCore(),
        clash: FakeClash(),
        preset: {
          'pending_update_version': '3.0.0',
          'pending_update_build': 300,
        },
      );
      expect(installed.state.updateFailureNotice, isNull);
    });

    test('strategy page copy is plain language', () {
      final main = File('lib/main.dart').readAsStringSync();
      expect(main, contains('策略组只在规则模式生效'));
      expect(main, isNot(contains('门户')));
      expect(main, isNot(contains('面板')));
      expect(main, isNot(contains('后台')));
    });
  });
}

class FakeApi extends PortalApi {
  Map<String, dynamic> routing = routingJson(includeGroups: false);

  @override
  Future<MeInfo> me(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async => MeInfo.fromJson({
    'user': {'username': 'alice', 'is_admin': false},
    'traffic': {'total': 100, 'enable': true},
    'client_config': {'routing': routing},
  });

  @override
  Future<List<PortalNode>> config(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async => nodes;

  @override
  Future<void> logout(String token) async {}
}

class FakeCore implements ProxyCore {
  CoreState _state = CoreState.stopped;
  final _controller = StreamController<CoreState>.broadcast();
  int startCount = 0;
  final List<String> configs = [];

  void _set(CoreState s) {
    _state = s;
    _controller.add(s);
  }

  @override
  Stream<CoreState> get stateStream async* {
    yield _state;
    yield* _controller.stream;
  }

  @override
  CoreState get state => _state;
  @override
  int get clashPort => 19090;
  @override
  String? get transportLabel => _state == CoreState.running ? 'TUN' : null;
  @override
  Future<bool> prepare() async => true;
  @override
  Future<void> start(
    ConfigBuilder buildConfig, {
    required String clashSecret,
  }) async {
    startCount++;
    configs.add(buildConfig(const StartPlan(inbound: InboundKind.androidTun)));
    _set(CoreState.running);
  }

  @override
  Future<void> recoverStaleState() async {}
  @override
  Future<void> stop() async => _set(CoreState.stopped);
  @override
  Future<void> clearPersistedConfig() async {}
  @override
  Future<String?> ruleSetDir() async => '/tmp/rules';
  @override
  Future<String?> logFilePath() async => null;
  @override
  Future<String> fetchLogs() async => 'fake log line';
  @override
  Future<void> clearLogs() async {}
  @override
  Future<String?> lastError() async => null;
}

class FakeClash {
  /// (path, selected name) for every selector PUT.
  final List<(String, String)> puts = [];
  final Set<String> failTags = {};

  /// Selector state as the core would report it: PUTs stick.
  final Map<String, String> now = {'proxy': 'auto', '人工智能': 'auto'};

  ClashApi make(String secret, int port) {
    return ClashApi(
      secret,
      port: port,
      client: MockClient((req) async {
        final path = req.url.path;
        http.Response json(Object body) => http.Response.bytes(
          utf8.encode(jsonEncode(body)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
        if (path == '/version') return http.Response('{}', 200);
        if (path == '/proxies' && req.method == 'GET') {
          return json({
            'proxies': {
              for (final e in now.entries) e.key: {'now': e.value},
              'auto': {'now': '新加坡—01'},
            },
          });
        }
        if (path.startsWith('/proxies/') && req.method == 'PUT') {
          final tag = Uri.decodeComponent(path.substring('/proxies/'.length));
          final name = (jsonDecode(req.body) as Map)['name'] as String? ?? '';
          puts.add((path, name));
          if (failTags.contains(tag)) return http.Response('', 500);
          now[tag] = name;
          return http.Response('', 204);
        }
        if (path == '/group/auto/delay') {
          return json({'新加坡—01': 50, '新加坡—02': 80});
        }
        if (path == '/connections') {
          return json({'uploadTotal': 10, 'downloadTotal': 20});
        }
        return http.Response('', 404);
      }),
    );
  }
}

Future<({AppState state, FakeCore core, FakeClash clash})> makeState({
  required FakeCore core,
  required FakeClash clash,
  FakeApi? api,
  Map<String, Object> preset = const {},
}) async {
  SharedPreferences.setMockInitialValues(preset);
  final storage = Storage();
  await storage.init();
  await storage.saveToken(
    'tok-alice',
    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400,
    'alice',
  );
  await storage.cacheNodes(nodes, owner: 'alice');
  final state = AppState(
    api: api ?? FakeApi(),
    storage: storage,
    core: core,
    clashFactory: clash.make,
  );
  state.appVersion = '3.0.0';
  state.appBuild = 300;
  await state.init();
  addTearDown(state.dispose);
  return (state: state, core: core, clash: clash);
}
