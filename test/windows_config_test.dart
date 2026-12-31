import 'dart:convert';

import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

// Fixture nodes only — fake credentials, never real ones.
const nodes = [
  PortalNode(
    name: '新加坡—01',
    protocol: 'hysteria2',
    host: 'node1.example.com',
    port: 443,
    credential: 'fixture-password',
    params: {'sni': 'node1.example.com'},
  ),
  PortalNode(
    name: '新加坡—02',
    protocol: 'vless',
    host: '203.0.113.10',
    port: 2053,
    credential: '00000000-0000-4000-8000-000000000001',
    params: {
      'security': 'reality',
      'sni': 'www.apple.com',
      'fp': 'chrome',
      'pbk': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      'sid': 'abcd',
      'flow': 'xtls-rprx-vision',
    },
  ),
];

Map<String, dynamic> inboundOf(Map<String, dynamic> c) =>
    ((c['inbounds'] as List).single as Map).cast<String, dynamic>();

void main() {
  test('default inbound stays the Android TUN shape', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 'x',
      ruleSetDir: '/data/rules',
    );
    final tun = inboundOf(c);
    expect(tun['type'], 'tun');
    expect(tun['platform'], {
      'http_proxy': {'enabled': false},
    });
    expect(
      ((c['experimental'] as Map)['clash_api'] as Map)['external_controller'],
      '127.0.0.1:19090',
    );
  });

  test('windows TUN: wintun adapter, no platform/packages', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 'x',
      ruleSetDir: r'C:\Users\u\AppData\Roaming\02Cloud\rules',
      inbound: InboundKind.windowsTun,
      includePackages: const ['com.example.app'],
    );
    final tun = inboundOf(c);
    expect(tun['type'], 'tun');
    expect(tun['auto_route'], isTrue);
    expect(tun['strict_route'], isTrue);
    expect(tun['stack'], 'mixed');
    expect(tun['address'], ['172.19.0.1/30', 'fdfe:dcba:9876::1/126']);
    expect(tun.containsKey('platform'), isFalse);
    expect(tun.containsKey('include_package'), isFalse);
    expect(tun.containsKey('exclude_package'), isFalse);
    // Routing/DNS/control plane identical to Android rule mode.
    expect((c['route'] as Map)['final'], 'proxy');
    final rs = ((c['route'] as Map)['rule_set'] as List)
        .cast<Map<String, dynamic>>();
    expect(
      rs.first['path'],
      r'C:\Users\u\AppData\Roaming\02Cloud\rules/geoip-cn.srs',
    );
    expect(() => jsonEncode(c), returnsNormally);
  });

  test('windows proxy: mixed inbound on loopback, no TUN', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 'x',
      ruleSetDir: r'C:\rules',
      inbound: InboundKind.windowsProxy,
    );
    final mixed = inboundOf(c);
    expect(mixed['type'], 'mixed');
    expect(mixed['listen'], '127.0.0.1');
    expect(mixed['listen_port'], 7890);
    // App manages the WinINET proxy itself (exact restore semantics).
    expect(mixed['set_system_proxy'], isFalse);
    expect((c['route'] as Map)['final'], 'proxy');
    expect(() => jsonEncode(c), returnsNormally);
  });

  test('windows proxy honors probed mixed/clash ports', () {
    final c = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.global,
      clashSecret: 'x',
      inbound: InboundKind.windowsProxy,
      mixedPort: 17890,
      clashPort: 19091,
    );
    expect(inboundOf(c)['listen_port'], 17890);
    expect(
      ((c['experimental'] as Map)['clash_api'] as Map)['external_controller'],
      '127.0.0.1:19091',
    );
  });

  test('windows variants keep group selectors/urltest/direct/block', () {
    for (final kind in [InboundKind.windowsTun, InboundKind.windowsProxy]) {
      final c = SingBoxConfig.build(
        nodes: nodes,
        mode: RouteMode.rule,
        clashSecret: 'x',
        inbound: kind,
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
        '新加坡—01',
        '新加坡—02',
        'direct',
        'block',
      ]);
    }
  });
}
