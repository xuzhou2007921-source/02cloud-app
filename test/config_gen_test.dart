import 'dart:convert';

import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

// Fixture nodes only — fake credentials, never real ones.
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
    'pbk': 'fixture-public-key',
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
    expect(r['public_key'], 'fixture-public-key');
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

  test('direct-dns uses HTTPS DoH to 223.5.5.5 for UDP-53-blocked networks', () {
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
  });
}
