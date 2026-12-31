import 'dart:convert';

import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

// Fixture nodes only — fake credentials, never real ones.
// 32 zero bytes, unpadded base64url: a syntactically valid Reality
// public key that is not any real node's key.
const fixturePbk = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const hy2 = PortalNode(
  name: '新加坡—01',
  protocol: 'hysteria2',
  host: 'node1.example.com',
  port: 443,
  credential: 'fixture-password',
  params: {'sni': 'node1.example.com'},
);
const reality = PortalNode(
  name: '新加坡—02',
  protocol: 'vless',
  host: '203.0.113.10',
  port: 2053,
  credential: '00000000-0000-4000-8000-000000000001',
  params: {
    'security': 'reality',
    'sni': 'www.apple.com',
    'fp': 'chrome',
    'pbk': fixturePbk,
    'sid': 'abcd',
    'flow': 'xtls-rprx-vision',
  },
);
const nodes = [hy2, reality];

void main() {
  test('rule mode: selector/urltest/nodes, CN direct, fakeip, hijack-dns', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 's3cret',
      ruleSetDir: '/data/rules',
    );
    final outbounds = (c['outbounds'] as List).cast<Map<String, dynamic>>();
    expect(outbounds.first['type'], 'selector');
    expect(outbounds.first['default'], 'auto');
    expect(outbounds[1]['type'], 'urltest');
    final route = c['route'] as Map<String, dynamic>;
    expect(route['final'], 'proxy');
    final rules = (route['rules'] as List).cast<Map<String, dynamic>>();
    expect(rules.any((r) => r['action'] == 'hijack-dns'), isTrue);
    expect(
      rules.any(
        (r) =>
            (r['rule_set'] as List?)?.contains('geoip-cn') == true &&
            r['outbound'] == 'direct',
      ),
      isTrue,
    );
    final dns = c['dns'] as Map<String, dynamic>;
    expect(dns['final'], 'remote');
    final servers = (dns['servers'] as List).cast<Map<String, dynamic>>();
    expect(servers.any((s) => s['type'] == 'fakeip'), isTrue);
    expect(servers.firstWhere((s) => s['tag'] == 'remote')['detour'], 'proxy');
    final clash = (c['experimental'] as Map)['clash_api'] as Map;
    expect(clash['secret'], 's3cret');
    expect(clash['external_controller'], '127.0.0.1:19090');
    // JSON-serializable
    expect(() => jsonEncode(c), returnsNormally);
  });

  test('global mode: no CN rule-sets, final proxy', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.global,
      clashSecret: 'x',
    );
    final route = c['route'] as Map<String, dynamic>;
    expect(route['final'], 'proxy');
    expect(route.containsKey('rule_set'), isFalse);
  });

  test('direct mode: final direct, no fakeip', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.direct,
      clashSecret: 'x',
    );
    expect((c['route'] as Map)['final'], 'direct');
    final servers = ((c['dns'] as Map)['servers'] as List)
        .cast<Map<String, dynamic>>();
    expect(servers.any((s) => s['type'] == 'fakeip'), isFalse);
    expect((c['dns'] as Map)['final'], 'direct-dns');
  });

  test('hysteria2 outbound mapping', () {
    final o = SingBoxConfig.nodeOutbound(hy2);
    expect(o['type'], 'hysteria2');
    expect(o['password'], 'fixture-password');
    expect((o['tls'] as Map)['server_name'], 'node1.example.com');
    expect((o['tls'] as Map).containsKey('insecure'), isFalse);
  });

  test('vless reality outbound mapping', () {
    final o = SingBoxConfig.nodeOutbound(reality);
    expect(o['type'], 'vless');
    expect(o['flow'], 'xtls-rprx-vision');
    final tls = o['tls'] as Map<String, dynamic>;
    expect(tls['server_name'], 'www.apple.com');
    expect((tls['utls'] as Map)['fingerprint'], 'chrome');
    final r = tls['reality'] as Map;
    expect(r['enabled'], isTrue);
    expect(r['public_key'], fixturePbk);
    expect(r['short_id'], 'abcd');
  });

  test('local rule-set dir produces local rule-sets', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 'x',
      ruleSetDir: '/data/rules',
    );
    final rs = ((c['route'] as Map)['rule_set'] as List)
        .cast<Map<String, dynamic>>();
    expect(rs.every((r) => r['type'] == 'local'), isTrue);
    expect(rs.first['path'], '/data/rules/geoip-cn.srs');
  });

  test('per-app include packages land in tun inbound', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 'x',
      includePackages: ['com.example.app'],
    );
    final tun = ((c['inbounds'] as List).first as Map<String, dynamic>);
    expect(tun['include_package'], ['com.example.app']);
  });

  test('empty nodes throws', () {
    expect(
      () => SingBoxConfig.build(
        nodes: const [],
        mode: RouteMode.rule,
        clashSecret: 'x',
      ),
      throwsArgumentError,
    );
  });

  test('models parse portal shapes', () {
    final me = MeInfo.fromJson({
      'user': {'username': 'tester', 'is_admin': false},
      'site_name': '02 云',
      'announcement': {'text': 'hi', 'updated_at': 1},
      'traffic': {
        'up': 10,
        'down': 20,
        'used': 30,
        'total': 100,
        'expiry_time': 0,
        'enable': true,
        'limit_ip': 3,
      },
      'usage': {'today': 1, 'yesterday': 2, 'last7_total': 3},
      'warnings': [
        {'type': 'expiry', 'level': 'warn', 'message': '账号将在 3 天后到期'},
      ],
      'latest_client': {
        'android': {'version': '1.0.0'},
        'windows': {'version': '2.0.3'},
      },
    });
    expect(me.traffic.remaining, 70);
    expect(me.traffic.expiry, isNull);
    expect(me.traffic.isExpired, isFalse);
    expect(me.latestAndroidVersion, '1.0.0');
    expect(me.latestWindowsVersion, '2.0.3');
    expect(me.latestVersion(isWindows: true), '2.0.3');
    expect(me.latestVersion(isWindows: false), '1.0.0');
    expect(me.warnings.length, 1);
    expect(me.warnings.first.level, 'warn');
    expect(fmtBytes(1536), '1.5 KB');

    final expired = TrafficInfo.fromJson({
      'up': 0,
      'down': 0,
      'used': 0,
      'total': 100,
      'expiry_time': DateTime.now()
          .subtract(const Duration(days: 10))
          .millisecondsSinceEpoch,
      'enable': false,
      'limit_ip': 3,
    });
    expect(expired.isExpired, isTrue);
    expect(expired.daysLeft, 0);
    expect(expired.enable, isFalse);
  });

  test(
    'direct-dns uses HTTPS DoH to 223.5.5.5 for UDP-53-blocked networks',
    () {
      final c = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
      );
      final servers = ((c['dns'] as Map)['servers'] as List)
          .cast<Map<String, dynamic>>();
      final direct = servers.firstWhere((s) => s['tag'] == 'direct-dns');
      expect(direct['type'], 'https');
      expect(direct['server'], '223.5.5.5');
    },
  );

  test('backup direct resolver: second DoH, nodes alternate resolver', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 'x',
    );
    final servers = ((c['dns'] as Map)['servers'] as List)
        .cast<Map<String, dynamic>>();
    final backup = servers.firstWhere((s) => s['tag'] == 'direct-dns-backup');
    expect(backup['type'], 'https');
    expect(backup['server'], '223.6.6.6');
    expect((c['route'] as Map)['default_domain_resolver'], 'direct-dns');
    final outbounds = (c['outbounds'] as List).cast<Map<String, dynamic>>();
    final nodeOutbounds = outbounds
        .where((o) => o['type'] == 'hysteria2' || o['type'] == 'vless')
        .toList();
    expect(nodeOutbounds[0]['domain_resolver'], 'direct-dns');
    expect(nodeOutbounds[1]['domain_resolver'], 'direct-dns-backup');
    // Direct-domain DNS falls back: evaluate -> respond -> backup.
    final dnsRules = ((c['dns'] as Map)['rules'] as List)
        .cast<Map<String, dynamic>>();
    final evalIdx = dnsRules.indexWhere((r) => r['action'] == 'evaluate');
    final respondIdx = dnsRules.indexWhere((r) => r['action'] == 'respond');
    final backupIdx = dnsRules.indexWhere(
      (r) => r['server'] == 'direct-dns-backup',
    );
    expect(evalIdx, greaterThanOrEqualTo(0));
    expect(respondIdx, greaterThan(evalIdx));
    expect(backupIdx, greaterThan(respondIdx));
    expect(dnsRules[evalIdx]['timeout'], '3s');
  });

  test(
    'QUIC reject after CN direct, fakeip QUIC rejected, direct mode none',
    () {
      final c = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
        ruleSetDir: '/data/rules',
      );
      final rules = ((c['route'] as Map)['rules'] as List)
          .cast<Map<String, dynamic>>();
      bool isQuicReject(Map<String, dynamic> r) =>
          r['action'] == 'reject' && r['network'] == 'udp' && r['port'] == 443;
      final cnIdx = rules.indexWhere(
        (r) => (r['rule_set'] as List?)?.contains('geosite-cn') == true,
      );
      final lastQuicIdx = rules.lastIndexWhere(isQuicReject);
      expect(lastQuicIdx, greaterThan(cnIdx));
      expect(rules[lastQuicIdx]['no_drop'], isTrue);
      // Fakeip-destination QUIC is rejected before the fakeip rule.
      final fakeIpIdx = rules.indexWhere(
        (r) =>
            (r['ip_cidr'] as List?)?.contains('198.18.0.0/15') == true &&
            r['outbound'] == 'proxy',
      );
      final fakeIpQuicIdx = rules.indexWhere(
        (r) => isQuicReject(r) && r.containsKey('ip_cidr'),
      );
      expect(fakeIpQuicIdx, greaterThanOrEqualTo(0));
      expect(fakeIpQuicIdx, lessThan(fakeIpIdx));

      final direct = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.direct,
        clashSecret: 'x',
      );
      final directRules = ((direct['route'] as Map)['rules'] as List)
          .cast<Map<String, dynamic>>();
      expect(directRules.any(isQuicReject), isFalse);
    },
  );

  test('fakeip ranges route to proxy before ip_is_private', () {
    for (final mode in [RouteMode.rule, RouteMode.global]) {
      final c = SingBoxConfig.build(nodes: nodes, mode: mode, clashSecret: 'x');
      final rules = ((c['route'] as Map)['rules'] as List)
          .cast<Map<String, dynamic>>();
      final fakeIpIdx = rules.indexWhere(
        (r) =>
            (r['ip_cidr'] as List?)?.contains('fc00::/18') == true &&
            (r['ip_cidr'] as List).contains('198.18.0.0/15') &&
            r['outbound'] == 'proxy',
      );
      final privateIdx = rules.indexWhere((r) => r['ip_is_private'] == true);
      expect(fakeIpIdx, greaterThanOrEqualTo(0), reason: '$mode');
      expect(fakeIpIdx, lessThan(privateIdx), reason: '$mode');
    }
    // Direct mode has no fakeip server and no fakeip route rule
    // (309: LAN multicast ip_cidr rules still exist there).
    final direct = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.direct,
      clashSecret: 'x',
    );
    final directRules = ((direct['route'] as Map)['rules'] as List)
        .cast<Map<String, dynamic>>();
    expect(
      directRules.any(
        (r) => (r['ip_cidr'] as List?)?.contains('198.18.0.0/15') == true,
      ),
      isFalse,
    );
  });

  test('cache_file stores fakeip, selector/urltest interrupt connections', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 'x',
    );
    final cache = (c['experimental'] as Map)['cache_file'] as Map;
    expect(cache['enabled'], isTrue);
    expect(cache['store_fakeip'], isTrue);
    final outbounds = (c['outbounds'] as List).cast<Map<String, dynamic>>();
    expect(outbounds[0]['interrupt_exist_connections'], isTrue);
    expect(outbounds[1]['interrupt_exist_connections'], isFalse); // 307
  });

  test('HTTPS/SVCB DNS rejected for proxied catch-all (309 scoped), '
      'port 53 hijack fallback present', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 'x',
    );
    final dnsRules = ((c['dns'] as Map)['rules'] as List)
        .cast<Map<String, dynamic>>();
    // 309: local names resolve first; the HTTPS/SVCB reject is
    // scoped to proxied names (here the catch-all), not global.
    expect(dnsRules.first['server'], 'local-dns');
    final httpsReject = dnsRules.where(
      (r) =>
          r['action'] == 'reject' &&
          (r['query_type'] as List?)?.contains('HTTPS') == true,
    );
    expect(httpsReject, isNotEmpty);
    expect(
      httpsReject.any((r) => !r.containsKey('domain_suffix')),
      isTrue,
      reason: 'proxied catch-all HTTPS reject present',
    );
    final routeRules = ((c['route'] as Map)['rules'] as List)
        .cast<Map<String, dynamic>>();
    expect(
      routeRules.any((r) => r['port'] == 53 && r['action'] == 'hijack-dns'),
      isTrue,
    );
    expect(
      routeRules.any(
        (r) => r['protocol'] == 'dns' && r['action'] == 'hijack-dns',
      ),
      isTrue,
    );
  });

  test('sni != host alone never disables TLS verification', () {
    // Reality node: sni is camouflage, reality block kept, no insecure.
    final o = SingBoxConfig.nodeOutbound(reality);
    final tls = o['tls'] as Map<String, dynamic>;
    expect(tls.containsKey('insecure'), isFalse);
    expect((tls['reality'] as Map)['enabled'], isTrue);
    expect((tls['reality'] as Map)['public_key'], fixturePbk);
    // Plain TLS vless with differing SNI: still verified.
    const tlsNode = PortalNode(
      name: 'tls-node',
      protocol: 'vless',
      host: 'node.example.com',
      port: 443,
      credential: '00000000-0000-4000-8000-000000000002',
      params: {'sni': 'cdn.example.net'},
    );
    final tlsOut = SingBoxConfig.nodeOutbound(tlsNode)['tls'] as Map;
    expect(tlsOut['server_name'], 'cdn.example.net');
    expect(tlsOut.containsKey('insecure'), isFalse);
    // Hysteria2 with differing SNI: still verified.
    const hy2Sni = PortalNode(
      name: 'hy2-node',
      protocol: 'hysteria2',
      host: 'node.example.com',
      port: 443,
      credential: 'fixture-password',
      params: {'sni': 'other.example.net'},
    );
    final hy2Tls = SingBoxConfig.nodeOutbound(hy2Sni)['tls'] as Map;
    expect(hy2Tls.containsKey('insecure'), isFalse);
    // Explicit insecure flag is honored on both protocols.
    const hy2Insecure = PortalNode(
      name: 'hy2-insecure',
      protocol: 'hysteria2',
      host: 'node.example.com',
      port: 443,
      credential: 'fixture-password',
      params: {'insecure': 'true'},
    );
    expect(
      (SingBoxConfig.nodeOutbound(hy2Insecure)['tls'] as Map)['insecure'],
      isTrue,
    );
    const vlessInsecure = PortalNode(
      name: 'vless-insecure',
      protocol: 'vless',
      host: 'node.example.com',
      port: 443,
      credential: '00000000-0000-4000-8000-000000000003',
      params: {'insecure': '1', 'sni': 'node.example.com'},
    );
    expect(
      (SingBoxConfig.nodeOutbound(vlessInsecure)['tls'] as Map)['insecure'],
      isTrue,
    );
  });

  test('null params are dropped, never stringified to "null"', () {
    final node = PortalNode.fromJson({
      'name': 'n1',
      'protocol': 'hysteria2',
      'host': 'node.example.com',
      'port': 443,
      'credential': 'fixture-password',
      'params': {'sni': 'node.example.com', 'obfs': null, 'insecure': null},
    });
    expect(node.params, {'sni': 'node.example.com'});
    final o = SingBoxConfig.nodeOutbound(node);
    expect(o.containsKey('obfs'), isFalse);
    expect((o['tls'] as Map).containsKey('insecure'), isFalse);
    // Non-string scalar params still stringify; missing fields safe.
    final odd = PortalNode.fromJson({
      'name': 'n2',
      'protocol': 'vless',
      'host': 'node.example.com',
      'port': '8443',
      'credential': 'x',
      'params': {'insecure': true},
    });
    expect(odd.port, 8443);
    expect(odd.params['insecure'], 'true');
  });

  test('invalid/duplicate/reserved nodes are dropped, valid ones kept', () {
    PortalNode n(String name, String protocol, String host, int port) =>
        PortalNode(
          name: name,
          protocol: protocol,
          host: host,
          port: port,
          credential: '00000000-0000-4000-8000-000000000009',
          params: const {},
        );
    final c = SingBoxConfig.build(
      nodes: [
        n('good', 'hysteria2', 'node.example.com', 443),
        n('good', 'vless', 'node2.example.com', 443), // duplicate tag
        n('proxy', 'vless', 'node3.example.com', 443), // reserved tag
        n('bad-port', 'vless', 'node4.example.com', 70000),
        n('no-host', 'vless', '', 443),
        n('unknown', 'trojan', 'node5.example.com', 443),
      ],
      mode: RouteMode.rule,
      clashSecret: 'x',
    );
    final tags = (c['outbounds'] as List)
        .map((o) => (o as Map)['tag'])
        .toList();
    expect(tags, [
      'proxy',
      'auto',
      '人工智能',
      '谷歌服务',
      '电报消息',
      '海外抖音',
      '大陆抖音',
      '苹果服务',
      'good',
      'direct',
      'block',
    ]);
    expect(
      () => SingBoxConfig.build(
        nodes: [n('bad', 'trojan', 'node.example.com', 443)],
        mode: RouteMode.rule,
        clashSecret: 'x',
      ),
      throwsArgumentError,
    );
  });
}
