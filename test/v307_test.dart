import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/core.dart';
import 'package:cloud/src/models.dart';

void main() {
  const nodes = [
    PortalNode(
      name: '新加坡—01',
      protocol: 'hysteria2',
      host: 'node1.example.com',
      port: 443,
      credential: 'fixture-password',
      params: {'sni': 'node1.example.com'},
    ),
  ];

  test('307 urltest does not interrupt connections, log warn', () {
    final cfg = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 's',
    );
    final outbounds = cfg['outbounds'] as List;
    final urltest =
        outbounds.firstWhere((o) => (o as Map)['type'] == 'urltest') as Map;
    // 309: 3m/50ms — 10m reacted too slowly to a degraded node.
    expect(urltest['interval'], '3m');
    expect(urltest['tolerance'], 50);
    expect(urltest['interrupt_exist_connections'], false);
    expect((cfg['log'] as Map)['level'], 'warn');
  });

  test('307 latency probe config has no TUN, no auto-detect, no cache', () {
    final cfg = SingBoxConfig.build(
      nodes: nodes,
      mode: RouteMode.rule,
      clashSecret: 's',
      inbound: InboundKind.latencyProbe,
      mixedPort: 17890,
      clashPort: 19091,
    );
    final inbounds = cfg['inbounds'] as List;
    expect(inbounds.length, 1);
    expect((inbounds.first as Map)['type'], 'mixed');
    expect((cfg['route'] as Map)['auto_detect_interface'], false);
    final exp = cfg['experimental'] as Map;
    expect((exp['cache_file'] as Map)['enabled'], false);
    expect(
      ((exp['clash_api'] as Map)['external_controller'] as String),
      contains('19091'),
    );
    // JSON round-trip (what the native probe core receives).
    expect(jsonDecode(jsonEncode(cfg)), isA<Map>());
  });

  test('307 diagnostic summary keeps trace lines', () {
    final body = [
      for (var i = 0; i < 50; i++) '01-01 00:00:0$i I [trace] step $i',
      'noise',
    ].join('\n');
    final summary = diagnosticLogSummary(body);
    expect(summary, contains('[trace] step 49'));
    expect(summary, contains('[trace] step 10'));
    expect(summary, isNot(contains('[trace] step 9\n')));
  });
}
