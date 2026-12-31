// 309: node-protocol bug batch (P1-P3 client side).
// DNS reverse mapping / local hostnames / DoH-DoT leak / QUIC
// consistency / manual-proxy under all-direct / selector cache /
// dropped-node selection / gecko obfs / parameter handling /
// declared Hy2 bandwidth / direct-mode background testing /
// real latency fallback target / urltest interval / Douyin domains.
import 'dart:async';
import 'dart:convert';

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

PortalNode hy2(String name, Map<String, String> params) => PortalNode(
  name: name,
  protocol: 'hysteria2',
  host: 'h.example.com',
  port: 443,
  credential: 'cred',
  params: params,
);

PortalNode vless(String name, Map<String, String> params) => PortalNode(
  name: name,
  protocol: 'vless',
  host: 'v.example.com',
  port: 443,
  credential: '11111111-2222-3333-4444-555555555555',
  params: params,
);

List<Map<String, dynamic>> dnsRules(Map<String, dynamic> c) =>
    ((c['dns'] as Map)['rules'] as List).cast<Map<String, dynamic>>();
List<Map<String, dynamic>> routeRules(Map<String, dynamic> c) =>
    ((c['route'] as Map)['rules'] as List).cast<Map<String, dynamic>>();
List<Map<String, dynamic>> outbounds(Map<String, dynamic> c) =>
    (c['outbounds'] as List).cast<Map<String, dynamic>>();
Map<String, dynamic> outboundNamed(Map<String, dynamic> c, String tag) =>
    outbounds(c).firstWhere((o) => o['tag'] == tag);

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

  group('309 DNS', () {
    test('reverse_mapping on, local hostnames via local-dns + direct', () {
      final c = SingBoxConfig.build(
        nodes: const [nodeA, nodeB],
        mode: RouteMode.rule,
        clashSecret: 'x',
      );
      final dns = c['dns'] as Map;
      expect(dns['reverse_mapping'], isTrue);
      final servers = (dns['servers'] as List).cast<Map<String, dynamic>>();
      final local = servers.firstWhere((s) => s['tag'] == 'local-dns');
      expect(local['type'], 'local');
      expect(local['neighbor_domain'], contains('.lan'));
      final rules = dnsRules(c);
      // Local rules come before direct/fakeip rules.
      final localIdx = rules.indexWhere((r) => r['server'] == 'local-dns');
      final fakeIdx = rules.indexWhere((r) => r['server'] == 'fakeip');
      expect(localIdx, greaterThanOrEqualTo(0));
      expect(localIdx, lessThan(fakeIdx));
      expect(
        rules.any(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('lan') == true &&
              r['server'] == 'local-dns',
        ),
        isTrue,
      );
      expect(
        rules.any(
          (r) =>
              (r['domain'] as List?)?.contains('localhost') == true &&
              r['server'] == 'local-dns',
        ),
        isTrue,
      );
      expect(
        rules.any((r) => r.containsKey('domain_regex')),
        isTrue,
        reason: 'single-label names go local',
      );
      final route = routeRules(c);
      expect(
        route.any(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('local') == true &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
      // mDNS/LLMNR + multicast stay on LAN.
      expect(
        route.any(
          (r) =>
              r['port'] is List &&
              (r['port'] as List).contains(5353) &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
      expect(
        route.any(
          (r) =>
              (r['ip_cidr'] as List?)?.contains('224.0.0.0/4') == true &&
              r['outbound'] == 'direct',
        ),
        isTrue,
      );
    });

    test('DoT/known DoH rejected in rule/global, kept in direct', () {
      for (final mode in [RouteMode.rule, RouteMode.global]) {
        final c = SingBoxConfig.build(
          nodes: const [nodeA, nodeB],
          mode: mode,
          clashSecret: 'x',
        );
        final route = routeRules(c);
        expect(
          route.any((r) => r['port'] == 853 && r['action'] == 'reject'),
          isTrue,
          reason: '$mode DoT',
        );
        expect(
          route.any(
            (r) =>
                (r['domain_suffix'] as List?)?.contains('dns.google') == true &&
                r['action'] == 'reject',
          ),
          isTrue,
          reason: '$mode DoH domain',
        );
        expect(
          route.any(
            (r) =>
                (r['ip_cidr'] as List?)?.contains('8.8.8.8/32') == true &&
                r['action'] == 'reject',
          ),
          isTrue,
          reason: '$mode DoH IP',
        );
      }
      final direct = SingBoxConfig.build(
        nodes: const [nodeA, nodeB],
        mode: RouteMode.direct,
        clashSecret: 'x',
      );
      expect(
        routeRules(direct)
            .any((r) => r['port'] == 853 && r['action'] == 'reject'),
        isFalse,
      );
      // Direct mode keeps HTTPS records (no scoped reject at all).
      expect(
        dnsRules(direct).any(
          (r) =>
              r['action'] == 'reject' &&
              (r['query_type'] as List?)?.contains('HTTPS') == true,
        ),
        isFalse,
      );
    });

    test(
      'all groups direct + manual proxy: DNS/route via auto, no Google leak',
      () {
        final routing = RoutingRules.sanitized(proxyDomains: ['example.org']);
        final selections = {for (final g in routing.groups) g.name: 'direct'};
        final c = SingBoxConfig.build(
          nodes: const [nodeA, nodeB],
          mode: RouteMode.rule,
          clashSecret: 'x',
          routing: routing,
          groupSelections: selections,
        );
        final dns = c['dns'] as Map;
        final remote = (dns['servers'] as List)
            .cast<Map<String, dynamic>>()
            .firstWhere((s) => s['tag'] == 'remote');
        // Remote DoH detours through a node (auto), never the
        // direct 默认分流 selector.
        expect(remote['detour'], 'auto');
        final route = routeRules(c);
        final manual = route.firstWhere(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('example.org') == true &&
              r.containsKey('outbound'),
        );
        expect(manual['outbound'], 'auto');
        // Manual proxy QUIC rejected, like proxied groups.
        expect(
          route.any(
            (r) =>
                (r['domain_suffix'] as List?)?.contains('example.org') ==
                    true &&
                r['network'] == 'udp' &&
                r['port'] == 443 &&
                r['action'] == 'reject',
          ),
          isTrue,
        );
        // Fakeip destinations go to a node, never dialed direct.
        final fake = route.firstWhere(
          (r) =>
              (r['ip_cidr'] as List?)?.contains('198.18.0.0/15') == true &&
              r.containsKey('outbound'),
        );
        expect(fake['outbound'], 'auto');
        // No generic QUIC reject: unclassified QUIC is direct.
        expect(
          route.any(
            (r) =>
                r['network'] == 'udp' &&
                r['port'] == 443 &&
                r['action'] == 'reject' &&
                r['domain_suffix'] == null &&
                r['ip_cidr'] == null,
          ),
          isFalse,
        );
      },
    );

    test('IPv6: fakeip inet6 + TUN v6 + strategy; ipv6 off consistent', () {
      final c = SingBoxConfig.build(
        nodes: const [nodeA, nodeB],
        mode: RouteMode.rule,
        clashSecret: 'x',
      );
      final dns = c['dns'] as Map;
      expect(dns['strategy'], 'prefer_ipv4');
      final fakeip = (dns['servers'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((s) => s['tag'] == 'fakeip');
      expect(fakeip['inet6_range'], 'fc00::/18');
      final tun = (c['inbounds'] as List).first as Map;
      expect((tun['address'] as List).length, 2);
      final off = SingBoxConfig.build(
        nodes: const [nodeA, nodeB],
        mode: RouteMode.rule,
        clashSecret: 'x',
        ipv6: false,
      );
      expect((off['dns'] as Map)['strategy'], 'ipv4_only');
      final offFake = ((off['dns'] as Map)['servers'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((s) => s['tag'] == 'fakeip');
      expect(offFake.containsKey('inet6_range'), isFalse);
    });
  });

  group('309 selector cache / dropped nodes', () {
    test('cache_id changes with selections, stable otherwise', () {
      String cacheId(Map<String, String> sel) {
        final c = SingBoxConfig.build(
          nodes: const [nodeA, nodeB],
          mode: RouteMode.rule,
          clashSecret: 'x',
          groupSelections: sel,
        );
        return ((c['experimental'] as Map)['cache_file'] as Map)['cache_id']
            as String;
      }

      final a = cacheId(const {});
      expect(cacheId(const {}), a);
      expect(cacheId(const {'默认分流': 'direct'}), isNot(a));
      expect(cacheId(const {'默认分流': '新加坡—01'}), isNot(a));
      // A dropped-node choice falls back to the group default, so
      // its cache store matches the default selection's store.
      expect(cacheId(const {'默认分流': '不存在的节点'}), a);
    });

    test('usableNodes excludes dropped; selector default falls back', () {
      final bad = hy2('坏节点', {'obfs': 'xor', 'obfs-password': 'x'});
      final usable = SingBoxConfig.usableNodes([nodeA, bad]);
      expect(usable.map((n) => n.name), ['新加坡—01']);
      final c = SingBoxConfig.build(
        nodes: [nodeA, bad],
        mode: RouteMode.rule,
        clashSecret: 'x',
        groupSelections: const {'默认分流': '坏节点'},
      );
      expect(outboundNamed(c, 'proxy')['default'], 'auto');
      expect(outbounds(c).any((o) => o['tag'] == '坏节点'), isFalse);
    });
  });

  group('309 node parameters', () {
    test('gecko obfs kept with packet sizes; salamander unchanged', () {
      final c = SingBoxConfig.build(
        nodes: [
          hy2('gecko节点', {
            'obfs': 'gecko',
            'obfs-password': 'pw',
            'obfs-min-packet-size': '600',
            'obfs-max-packet-size': '1000',
          }),
          hy2('salamander节点', {'obfs': 'salamander', 'obfs-password': 'pw'}),
        ],
        mode: RouteMode.rule,
        clashSecret: 'x',
      );
      final gecko = outboundNamed(c, 'gecko节点')['obfs'] as Map;
      expect(gecko['type'], 'gecko');
      expect(gecko['min_packet_size'], 600);
      expect(gecko['max_packet_size'], 1000);
      final sal = outboundNamed(c, 'salamander节点')['obfs'] as Map;
      expect(sal['type'], 'salamander');
      expect(sal.containsKey('min_packet_size'), isFalse);
    });

    test('Hy2 bandwidth only when declared, never hard-coded', () {
      final plain = SingBoxConfig.nodeOutbound(hy2('a', {}));
      expect(plain.containsKey('up_mbps'), isFalse);
      expect(plain.containsKey('down_mbps'), isFalse);
      final c = SingBoxConfig.build(
        nodes: [
          hy2('declared', {'up': '50', 'down': '200 Mbps'}),
          hy2('garbage', {'up': 'fast!', 'down_mbps': '0'}),
        ],
        mode: RouteMode.rule,
        clashSecret: 'x',
      );
      final declared = outboundNamed(c, 'declared');
      expect(declared['up_mbps'], 50);
      expect(declared['down_mbps'], 200);
      final garbage = outboundNamed(c, 'garbage');
      expect(garbage.containsKey('up_mbps'), isFalse);
      expect(garbage.containsKey('down_mbps'), isFalse);
    });

    test('port hopping, alpn, cert pin emitted', () {
      final pin = base64Encode(List<int>.filled(32, 7));
      final c = SingBoxConfig.build(
        nodes: [
          hy2('hop', {
            'ports': '2080:3000,4000',
            'hop-interval': '30',
            'alpn': 'h3',
            'pinSHA256': pin,
          }),
        ],
        mode: RouteMode.rule,
        clashSecret: 'x',
      );
      final o = outboundNamed(c, 'hop');
      expect(o['server_ports'], ['2080:3000', '4000:4000']);
      expect(o['hop_interval'], '30s');
      final tls = o['tls'] as Map;
      expect(tls['alpn'], ['h3']);
      expect(tls['certificate_public_key_sha256'], [pin]);
    });

    test('vless transports emitted; unsupported drops with reason', () {
      final dropped = <String>[];
      final c = SingBoxConfig.build(
        nodes: [
          vless('ws节点', {
            'type': 'ws',
            'security': 'tls',
            'sni': 'v.example.com',
            'host': 'cdn.example.com',
            'path': '/ws?ed=2048',
          }),
          vless('grpc节点', {
            'type': 'grpc',
            'security': 'tls',
            'serviceName': 'GunService',
          }),
          vless('xhttp节点', {'type': 'xhttp', 'security': 'tls'}),
          vless('plain节点', {'type': 'tcp', 'security': 'none'}),
          nodeA,
        ],
        mode: RouteMode.rule,
        clashSecret: 'x',
        onNodeDropped: (name, reason) => dropped.add('$name:$reason'),
      );
      final ws = outboundNamed(c, 'ws节点');
      final wsTransport = ws['transport'] as Map;
      expect(wsTransport['type'], 'ws');
      expect(wsTransport['path'], '/ws');
      expect(wsTransport['max_early_data'], 2048);
      expect((wsTransport['headers'] as Map)['Host'], 'cdn.example.com');
      final grpc = outboundNamed(c, 'grpc节点')['transport'] as Map;
      expect(grpc, {'type': 'grpc', 'service_name': 'GunService'});
      expect(outbounds(c).any((o) => o['tag'] == 'xhttp节点'), isFalse);
      expect(dropped, contains('xhttp节点:unsupported transport'));
      // security=none emits no TLS block.
      expect(outboundNamed(c, 'plain节点').containsKey('tls'), isFalse);
    });

    test('unknown params warn by name, never silently ignored', () {
      final warnings = <String>[];
      SingBoxConfig.build(
        nodes: [
          vless('v', {
            'security': 'reality',
            'pbk': base64UrlEncode(List<int>.filled(32, 1)).replaceAll('=', ''),
            'sid': 'abcd',
            'spx': '/spider',
            'mysteryParam': 'whatever',
          }),
          nodeA,
        ],
        mode: RouteMode.rule,
        clashSecret: 'x',
        onNodeWarning: (name, warning) => warnings.add('$name:$warning'),
      );
      expect(warnings.any((w) => w.contains('spx')), isTrue);
      expect(warnings.any((w) => w.contains('mysteryParam')), isTrue);
      // Values never leak into warnings.
      expect(warnings.join(' '), isNot(contains('whatever')));
      expect(warnings.join(' '), isNot(contains('/spider')));
    });

    test('vless encryption / vision-over-ws drop explicitly', () {
      final dropped = <String>[];
      SingBoxConfig.build(
        nodes: [
          vless('enc', {'encryption': 'mlkem768x25519plus'}),
          vless('vision-ws', {
            'type': 'ws',
            'security': 'tls',
            'flow': 'xtls-rprx-vision',
          }),
          nodeA,
        ],
        mode: RouteMode.rule,
        clashSecret: 'x',
        onNodeDropped: (name, reason) => dropped.add('$name:$reason'),
      );
      expect(dropped, contains('enc:unsupported vless encryption'));
      expect(dropped, contains('vision-ws:vision flow needs tcp transport'));
    });
  });

  group('309 urltest / direct mode', () {
    test('interval 3m tolerance 50, no interrupt', () {
      final c = SingBoxConfig.build(
        nodes: const [nodeA, nodeB],
        mode: RouteMode.rule,
        clashSecret: 'x',
      );
      final auto = outboundNamed(c, 'auto');
      expect(auto['interval'], '3m');
      expect(auto['tolerance'], 50);
      expect(auto['interrupt_exist_connections'], isFalse);
      expect(auto['outbounds'], ['新加坡—01', '新加坡—02']);
    });

    test('direct mode auto points at direct (no background node test)', () {
      final c = SingBoxConfig.build(
        nodes: const [nodeA, nodeB],
        mode: RouteMode.direct,
        clashSecret: 'x',
      );
      final auto = outboundNamed(c, 'auto');
      expect(auto['outbounds'], ['direct']);
      expect(auto['interval'], '24h');
      // Latency probe config is exempt: user explicitly tests nodes.
      final probe = SingBoxConfig.build(
        nodes: const [nodeA, nodeB],
        mode: RouteMode.direct,
        clashSecret: 'x',
        inbound: InboundKind.latencyProbe,
      );
      expect(outboundNamed(probe, 'auto')['outbounds'], ['新加坡—01', '新加坡—02']);
    });
  });

  group('309 latency fallback target is real', () {
    ClashApi makeClash({
      required Map<String, int?> group,
      required Map<String, int?> perNode,
      List<String>? seenTargets,
    }) {
      return ClashApi(
        's',
        client: MockClient((req) async {
          final path = req.url.path;
          http.Response json(Object body) => http.Response.bytes(
            utf8.encode(jsonEncode(body)),
            200,
            headers: {'content-type': 'application/json'},
          );
          if (path == '/group/auto/delay') {
            // Core ignores url for urltest groups.
            expect(req.url.queryParameters.containsKey('url'), isFalse);
            return json({for (final e in group.entries) e.key: e.value ?? 0});
          }
          if (path.startsWith('/proxies/') && path.endsWith('/delay')) {
            seenTargets?.add(req.url.queryParameters['url'] ?? '');
            final name = req.url.pathSegments[1];
            final ms = perNode[name];
            if (ms == null) return http.Response('', 504);
            return json({'delay': ms});
          }
          return http.Response('', 404);
        }),
      );
    }

    test('group timeout filled by per-node fallback target', () async {
      final targets = <String>[];
      final api = makeClash(
        group: {'新加坡—01': null, '新加坡—02': 80},
        perNode: {'新加坡—01': 66},
        seenTargets: targets,
      );
      final r = await api.testLatency(nodeNames: ['新加坡—01', '新加坡—02']);
      expect(r['新加坡—01'], 66);
      expect(r['新加坡—02'], 80);
      expect(targets, ['https://cp.cloudflare.com/generate_204']);
      expect(api.lastLatencyTarget, contains('cloudflare'));
    });

    test('empty group result (urltest collision) still really tests', () async {
      final api = makeClash(group: {}, perNode: {'新加坡—01': 42, '新加坡—02': 43});
      final r = await api.testLatency(nodeNames: ['新加坡—01', '新加坡—02']);
      expect(r, {'新加坡—01': 42, '新加坡—02': 43});
    });

    test(
      'direct-mode manual test goes per-node primary then fallback',
      () async {
        final targets = <String>[];
        final api = makeClash(
          group: {'direct': 5},
          perNode: {'新加坡—01': 42},
          seenTargets: targets,
        );
        final r = await api.testLatency(
          nodeNames: ['新加坡—01', '新加坡—02'],
          groupIsNodes: false,
        );
        expect(r['新加坡—01'], 42);
        expect(r['新加坡—02'], isNull);
        expect(targets.first, 'https://www.gstatic.com/generate_204');
        expect(targets.last, 'https://cp.cloudflare.com/generate_204');
      },
    );
  });

  group('309 Douyin domains', () {
    test('builtin mainland/overseas Douyin lists completed', () {
      final groups = {for (final g in RoutingRules.builtinGroups) g.name: g};
      final mainland = groups['大陆抖音']!.domains;
      for (final d in [
        'douyin.com',
        'douyincdn.com',
        'byteimg.com',
        'pstatp.com',
        'bytedanceapi.com',
        'bytecdn.cn',
        'zjcdn.com',
        'toutiao.com',
        'ixigua.com',
        'huoshan.com',
      ]) {
        expect(mainland, contains(d), reason: d);
      }
      expect(groups['大陆抖音']!.defaultSelection, 'direct');
      final overseas = groups['海外抖音']!.domains;
      for (final d in ['muscdn.com', 'ibytedtos.com', 'ibyteimg.com']) {
        expect(overseas, contains(d), reason: d);
      }
    });
  });

  group('309 app state', () {
    test('direct mode health probe does not test nodes', () async {
      final env = await makeEnv();
      await env.state.setRouteMode(RouteMode.direct);
      await env.state.connect();
      expect(env.state.health, HealthState.healthy);
      expect(env.clash.groupDelayCalls, 0);
      expect(env.clash.nodeDelayCalls, 0);
      // Manual test still really tests nodes per-node.
      final ok = await env.state.refreshLatency();
      expect(ok, isTrue);
      expect(env.clash.nodeDelayCalls, greaterThan(0));
    });

    test('dropped node cannot be selected; selection falls back', () async {
      final env = await makeEnv(
        nodes: [
          nodeA,
          hy2('坏节点', {'obfs': 'xor', 'obfs-password': 'x'}),
        ],
      );
      expect(env.state.isNodeUsable('坏节点'), isFalse);
      expect(() => env.state.selectNode('坏节点'), throwsA(isA<CoreException>()));
      env.state.groupSelections = {'默认分流': '坏节点'};
      expect(env.state.selectedNode, 'auto');
      expect(
        env.state.selectionForGroup(env.state.routingRules.defaultGroup),
        'auto',
      );
    });
  });
}

// --- minimal fakes for app-state tests ---

class FakeApi extends PortalApi {
  final List<PortalNode> nodes;
  FakeApi(this.nodes);
  @override
  Future<MeInfo> me(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async => const MeInfo(
    username: 'alice',
    isAdmin: false,
    siteName: '02 云',
    announcement: '',
    announcementUpdatedAt: 0,
    traffic: TrafficInfo(
      up: 0,
      down: 0,
      used: 0,
      total: 100,
      expiryTimeMs: 0,
      enable: true,
      limitIp: 3,
    ),
    usageToday: 0,
    usageYesterday: 0,
    usageLast7: 0,
    latestAndroidVersion: null,
  );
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
  final _c = StreamController<CoreState>.broadcast();
  void _set(CoreState s) {
    _state = s;
    _c.add(s);
  }

  @override
  Stream<CoreState> get stateStream async* {
    yield _state;
    yield* _c.stream;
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
    buildConfig(const StartPlan(inbound: InboundKind.androidTun));
    _set(CoreState.running);
  }

  @override
  Future<void> recoverStaleState() async {}
  @override
  Future<void> stop() async => _set(CoreState.stopped);
  @override
  Future<void> clearPersistedConfig() async {}
  @override
  Future<String?> ruleSetDir() async => null;
  @override
  Future<String?> logFilePath() async => null;
  @override
  Future<String> fetchLogs() async => 'fake log';
  @override
  Future<void> clearLogs() async {}
  @override
  Future<String?> lastError() async => null;
}

class FakeClash {
  int groupDelayCalls = 0;
  int nodeDelayCalls = 0;
  ClashApi make(String secret, int port) => ClashApi(
    secret,
    port: port,
    client: MockClient((req) async {
      final path = req.url.path;
      http.Response json(Object body) => http.Response.bytes(
        utf8.encode(jsonEncode(body)),
        200,
        headers: {'content-type': 'application/json'},
      );
      if (path == '/version') return http.Response('{}', 200);
      if (path == '/proxies' && req.method == 'GET') {
        return json({
          'proxies': {
            'proxy': {'now': 'auto'},
            'auto': {'now': '新加坡—01'},
          },
        });
      }
      if (path.startsWith('/proxies/') && req.method == 'PUT') {
        return http.Response('', 204);
      }
      if (path == '/group/auto/delay') {
        groupDelayCalls++;
        return json({'新加坡—01': 50, '新加坡—02': 80});
      }
      if (path.startsWith('/proxies/') && path.endsWith('/delay')) {
        nodeDelayCalls++;
        return json({'delay': 42});
      }
      if (path == '/connections') {
        return json({'uploadTotal': 10, 'downloadTotal': 20});
      }
      return http.Response('', 404);
    }),
  );
}

Future<({AppState state, FakeClash clash})> makeEnv({
  List<PortalNode> nodes = const [nodeA, nodeB],
}) async {
  SharedPreferences.setMockInitialValues({});
  final storage = Storage();
  await storage.init();
  await storage.saveToken(
    'tok-alice',
    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400,
    'alice',
  );
  await storage.cacheNodes(nodes, owner: 'alice');
  final clash = FakeClash();
  final state = AppState(
    api: FakeApi(nodes),
    storage: storage,
    core: FakeCore(),
    clashFactory: clash.make,
  );
  await state.init();
  addTearDown(state.dispose);
  return (state: state, clash: clash);
}
