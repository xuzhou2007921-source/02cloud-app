import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/models.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

// Fixture nodes only — fake credentials, never real ones.
// 32 zero bytes in unpadded base64url: syntactically a valid Reality
// public key, not any real node's key.
const fixturePbk = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const fixtureUuid = '00000000-0000-4000-8000-000000000001';

PortalNode hy2({
  String name = 'good-hy2',
  String protocol = 'hysteria2',
  String host = 'node1.example.com',
  int port = 443,
  String credential = 'fixture-password',
  Map<String, String> params = const {'sni': 'node1.example.com'},
}) => PortalNode(
  name: name,
  protocol: protocol,
  host: host,
  port: port,
  credential: credential,
  params: params,
);

PortalNode vless({
  String name = 'good-vless',
  String protocol = 'vless',
  String host = '203.0.113.10',
  int port = 2053,
  String credential = fixtureUuid,
  Map<String, String> params = const {
    'security': 'reality',
    'sni': 'www.apple.com',
    'fp': 'chrome',
    'pbk': fixturePbk,
    'sid': 'abcd',
    'flow': 'xtls-rprx-vision',
  },
}) => PortalNode(
  name: name,
  protocol: protocol,
  host: host,
  port: port,
  credential: credential,
  params: params,
);

PortalNode vlessWith(Map<String, String> overrides, {String name = 'bad'}) {
  final params = Map<String, String>.of(vless().params)..addAll(overrides);
  return vless(name: name, params: params);
}

List<Map<String, dynamic>> outboundsOf(Map<String, dynamic> c) =>
    (c['outbounds'] as List).cast<Map<String, dynamic>>();

List<String> tagsOf(Map<String, dynamic> c) =>
    outboundsOf(c).map((o) => o['tag'] as String).toList();

Map<String, dynamic> outboundNamed(Map<String, dynamic> c, String name) =>
    outboundsOf(c).firstWhere((o) => o['tag'] == name);

/// Builds [nodes] with one known-good node appended, capturing drops.
({Map<String, dynamic> config, List<(String, String)> dropped}) buildWith(
  List<PortalNode> nodes, {
  RouteMode mode = RouteMode.rule,
  String? ruleSetDir,
}) {
  final dropped = <(String, String)>[];
  final config = SingBoxConfig.build(
    nodes: [
      ...nodes,
      hy2(name: 'keeper'),
    ],
    mode: mode,
    clashSecret: 'x',
    ruleSetDir: ruleSetDir,
    onNodeDropped: (name, reason) => dropped.add((name, reason)),
  );
  return (config: config, dropped: dropped);
}

/// [bad] must be dropped with [reason] while the keeper node stays.
void expectDropped(PortalNode bad, String reason) {
  final (:config, :dropped) = buildWith([bad]);
  expect(tagsOf(config), contains('keeper'), reason: bad.name);
  expect(tagsOf(config), isNot(contains(bad.name)), reason: bad.name);
  expect(dropped, contains((bad.name, reason)), reason: bad.name);
}

void main() {
  group('good nodes keep their exact outbound shape', () {
    test('hysteria2 + obfs hysteria2 + vless reality all kept', () {
      final c = SingBoxConfig.build(
        nodes: [
          hy2(name: '新加坡—01'),
          hy2(
            name: '新加坡—03',
            host: 'node3.example.com',
            params: const {
              'sni': 'node3.example.com',
              'obfs': 'salamander',
              'obfs-password': 'fixture-obfs-password',
            },
          ),
          vless(name: '新加坡—02'),
        ],
        mode: RouteMode.rule,
        clashSecret: 'x',
        ruleSetDir: '/data/rules',
      );
      expect(tagsOf(c), [
        'proxy',
        'auto',
        '人工智能',
        '谷歌服务',
        '电报消息',
        '海外抖音',
        '大陆抖音',
        '苹果服务',
        '新加坡—01',
        '新加坡—03',
        '新加坡—02',
        'direct',
        'block',
      ]);
      final obfs = outboundNamed(c, '新加坡—03')['obfs'] as Map;
      expect(obfs, {'type': 'salamander', 'password': 'fixture-obfs-password'});
      final reality =
          (outboundNamed(c, '新加坡—02')['tls'] as Map)['reality'] as Map;
      expect(reality['public_key'], fixturePbk);
      expect(reality['short_id'], 'abcd');
      expect(outboundNamed(c, '新加坡—02')['flow'], 'xtls-rprx-vision');
    });

    test('protocol case/whitespace and host whitespace normalize', () {
      final (:config, :dropped) = buildWith([
        vless(name: 'upper', protocol: ' VLESS ', host: '  node.example.com '),
        hy2(name: 'mixed', protocol: 'Hysteria2'),
      ]);
      expect(dropped, isEmpty);
      expect(outboundNamed(config, 'upper')['type'], 'vless');
      expect(outboundNamed(config, 'upper')['server'], 'node.example.com');
      expect(outboundNamed(config, 'mixed')['type'], 'hysteria2');
    });

    test('IPv6 hosts, bare and bracketed, dial the bare address', () {
      final (:config, :dropped) = buildWith([
        hy2(name: 'v6-bare', host: '2001:db8::1', params: const {}),
        hy2(name: 'v6-bracket', host: '[2001:db8::2]', params: const {}),
        hy2(name: 'trailing-dot', host: 'node.example.com.', params: const {}),
      ]);
      expect(dropped, isEmpty);
      expect(outboundNamed(config, 'v6-bare')['server'], '2001:db8::1');
      expect(outboundNamed(config, 'v6-bracket')['server'], '2001:db8::2');
      expect(
        outboundNamed(config, 'trailing-dot')['server'],
        'node.example.com.',
      );
    });
  });

  group('bad hosts are dropped, keeper stays', () {
    for (final host in [
      'https://node.example.com',
      'node.example.com:443',
      'node example.com',
      'node.example.com/path',
      '',
      '   ',
      '[2001:db8::1]:443',
      'gggg::1',
      '2001:db8:::1',
      'user@node.example.com',
    ]) {
      test('host "$host"', () {
        expectDropped(hy2(name: 'bad-host', host: host), 'invalid host');
      });
    }

    test('malformed sni', () {
      expectDropped(
        hy2(name: 'bad-sni', params: const {'sni': 'https://x.example.com'}),
        'invalid sni',
      );
    });
  });

  group('credentials', () {
    test('empty/whitespace credential on both protocols', () {
      expectDropped(hy2(name: 'b1', credential: ''), 'empty credential');
      expectDropped(hy2(name: 'b2', credential: '  '), 'empty credential');
      expectDropped(vless(name: 'b3', credential: ''), 'empty credential');
    });

    test('vless credential must be a UUID sing-box can parse', () {
      expectDropped(vless(name: 'b4', credential: 'fixture'), 'invalid uuid');
      final (:config, :dropped) = buildWith([
        vless(name: 'spaced-uuid', credential: ' $fixtureUuid '),
      ]);
      expect(dropped, isEmpty);
      expect(outboundNamed(config, 'spaced-uuid')['uuid'], fixtureUuid);
    });
  });

  group('vless flow / fingerprint', () {
    test('unknown flow dropped, empty flow kept without a flow key', () {
      expectDropped(vlessWith({'flow': 'xtls-rprx-direct'}), 'unknown flow');
      final (:config, :dropped) = buildWith([
        vlessWith({'flow': ''}, name: 'no-flow'),
      ]);
      expect(dropped, isEmpty);
      expect(outboundNamed(config, 'no-flow').containsKey('flow'), isFalse);
    });

    test('every sing-box fingerprint is kept as delivered', () {
      for (final fp in [
        'chrome',
        'firefox',
        'edge',
        'safari',
        '360',
        'qq',
        'ios',
        'android',
        'random',
        'randomized',
      ]) {
        final (:config, :dropped) = buildWith([
          vlessWith({'fp': fp}, name: 'fp-$fp'),
        ]);
        expect(dropped, isEmpty, reason: fp);
        final utls =
            (outboundNamed(config, 'fp-$fp')['tls'] as Map)['utls'] as Map;
        expect(utls['fingerprint'], fp);
      }
    });

    test('empty/upper-case/legacy fingerprint normalize, unknown drops', () {
      final (:config, :dropped) = buildWith([
        vlessWith({'fp': ''}, name: 'fp-empty'),
        vlessWith({'fp': 'Chrome'}, name: 'fp-upper'),
        vlessWith({'fp': 'chrome_psk'}, name: 'fp-legacy'),
      ]);
      expect(dropped, isEmpty);
      for (final name in ['fp-empty', 'fp-upper', 'fp-legacy']) {
        final utls = (outboundNamed(config, name)['tls'] as Map)['utls'] as Map;
        expect(utls['fingerprint'], 'chrome', reason: name);
      }
      expectDropped(vlessWith({'fp': 'opera'}), 'unknown utls fingerprint');
    });
  });

  group('reality public key / short id', () {
    test('non-base64 and wrong-length keys are dropped', () {
      for (final pbk in [
        'fixture-public-key',
        '!!!not-base64!!!',
        'AAAAAAAAAAAAAAAAAAAAAA==', // 16 bytes
        'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA', // 33 bytes
      ]) {
        expectDropped(vlessWith({'pbk': pbk}), 'invalid reality public key');
      }
    });

    test('standard base64 and padded forms normalize to base64url', () {
      // Same 32 bytes as -__7__v_-__7__v_-__7__v_-__7__v_-__7__v_-_8,
      // delivered in padded standard base64.
      final (:config, :dropped) = buildWith([
        vlessWith({
          'pbk': '+//7//v/+//7//v/+//7//v/+//7//v/+//7//v/+/8=',
        }, name: 'std-b64'),
        vlessWith({'pbk': '$fixturePbk='}, name: 'padded-url'),
      ]);
      expect(dropped, isEmpty);
      Map realityOf(String name) =>
          (outboundNamed(config, name)['tls'] as Map)['reality'] as Map;
      expect(
        realityOf('std-b64')['public_key'],
        '-__7__v_-__7__v_-__7__v_-__7__v_-__7__v_-_8',
      );
      expect(realityOf('padded-url')['public_key'], fixturePbk);
    });

    test('short id must be even-length hex of at most 16 chars', () {
      for (final sid in ['xy', 'abc', '0123456789abcdef01']) {
        expectDropped(vlessWith({'sid': sid}), 'invalid reality short id');
      }
      final (:config, :dropped) = buildWith([
        vlessWith({'sid': ''}, name: 'sid-empty'),
        vlessWith({'sid': '0123456789ABCDEF'}, name: 'sid-16'),
      ]);
      expect(dropped, isEmpty);
      expect(tagsOf(config), containsAll(['sid-empty', 'sid-16']));
    });

    test('reality without a public key drops, plain TLS vless stays', () {
      expectDropped(
        vlessWith({'pbk': '', 'sid': ''}),
        'reality without public key',
      );
      final (:config, :dropped) = buildWith([
        vless(
          name: 'plain-tls',
          params: const {'sni': 'node.example.com', 'fp': 'firefox'},
        ),
      ]);
      expect(dropped, isEmpty);
      final tls = outboundNamed(config, 'plain-tls')['tls'] as Map;
      expect(tls.containsKey('reality'), isFalse);
    });
  });

  group('hysteria2 obfs', () {
    test('unknown obfs type and salamander without password drop', () {
      expectDropped(
        hy2(
          name: 'obfs-xor',
          params: const {'obfs': 'xor', 'obfs-password': 'fixture'},
        ),
        'unknown obfs type',
      );
      expectDropped(
        hy2(name: 'obfs-nopw', params: const {'obfs': 'salamander'}),
        'obfs without password',
      );
      expectDropped(
        hy2(
          name: 'obfs-emptypw',
          params: const {'obfs': 'salamander', 'obfs-password': ''},
        ),
        'obfs without password',
      );
    });

    test('salamander case-normalizes, no obfs emits no obfs key', () {
      final (:config, :dropped) = buildWith([
        hy2(
          name: 'obfs-upper',
          params: const {
            'obfs': 'Salamander',
            'obfs-password': 'fixture-obfs-password',
          },
        ),
        hy2(name: 'obfs-none', params: const {}),
      ]);
      expect(dropped, isEmpty);
      expect(
        (outboundNamed(config, 'obfs-upper')['obfs'] as Map)['type'],
        'salamander',
      );
      expect(outboundNamed(config, 'obfs-none').containsKey('obfs'), isFalse);
    });
  });

  group('names, ports, protocols, duplicates', () {
    test('reserved/empty name, bad port, unknown protocol', () {
      // 'proxy' is also the selector tag, so assert on the drop
      // report and the exact tag list instead of tag absence.
      final (:config, :dropped) = buildWith([hy2(name: 'proxy')]);
      expect(dropped, [('proxy', 'reserved name')]);
      expect(tagsOf(config), [
        'proxy',
        'auto',
        '人工智能',
        '谷歌服务',
        '电报消息',
        '海外抖音',
        '大陆抖音',
        '苹果服务',
        'keeper',
        'direct',
        'block',
      ]);
      expectDropped(hy2(name: '  '), 'empty name');
      expectDropped(hy2(name: 'bad-port', port: 70000), 'invalid port');
      expectDropped(
        hy2(name: 'trojan-node', protocol: 'trojan'),
        'unknown protocol',
      );
    });

    test('good node reusing a dropped bad node name is kept', () {
      final (:config, :dropped) = buildWith([
        hy2(name: 'same', host: 'https://bad.example.com'),
        hy2(name: 'same'),
        hy2(name: 'same', host: 'other.example.com'),
      ]);
      expect(tagsOf(config).where((t) => t == 'same').length, 1);
      expect(dropped, [('same', 'invalid host'), ('same', 'duplicate name')]);
    });
  });

  group('all nodes bad', () {
    test('throws ArgumentError like empty input, drops are reported', () {
      final dropped = <(String, String)>[];
      expect(
        () => SingBoxConfig.build(
          nodes: [
            hy2(name: 'bad-1', credential: ''),
            vlessWith({'flow': 'nope'}, name: 'bad-2'),
          ],
          mode: RouteMode.rule,
          clashSecret: 'x',
          onNodeDropped: (name, reason) => dropped.add((name, reason)),
        ),
        throwsArgumentError,
      );
      expect(dropped.length, 2);
      expect(
        () => SingBoxConfig.build(
          nodes: const [],
          mode: RouteMode.rule,
          clashSecret: 'x',
        ),
        throwsArgumentError,
      );
    });

    test('drop log names the node and reason, never the credential', () {
      final lines = <String>[];
      final original = debugPrint;
      debugPrint = (message, {wrapWidth}) => lines.add(message ?? '');
      addTearDown(() => debugPrint = original);
      buildWith([
        hy2(
          name: 'leaky',
          host: 'https://bad.example.com',
          credential: 'super-secret-fixture',
        ),
      ]);
      expect(lines.length, 1);
      expect(lines.single, contains('leaky'));
      expect(lines.single, contains('invalid host'));
      expect(lines.single, isNot(contains('super-secret-fixture')));
    });
  });

  group('geosite-cn DNS fallback (P1-5)', () {
    List<Map<String, dynamic>> dnsRulesOf(Map<String, dynamic> c) =>
        ((c['dns'] as Map)['rules'] as List).cast<Map<String, dynamic>>();

    test('evaluate/respond/backup three stages in rule mode', () {
      final (:config, dropped: _) = buildWith(
        const [],
        ruleSetDir: '/data/rules',
      );
      final rules = dnsRulesOf(config);
      final geosite = rules
          .where((r) => r['rule_set'] == 'geosite-cn')
          .toList();
      expect(geosite.length, 3);
      expect(geosite[0]['action'], 'evaluate');
      expect(geosite[0]['server'], 'direct-dns');
      expect(geosite[0]['tag'], 'geosite-cn-primary');
      expect(geosite[0]['timeout'], '3s');
      expect(geosite[1]['action'], 'respond');
      expect(geosite[1]['match_response'], 'geosite-cn-primary');
      expect(geosite[1]['response_rcode'], 'NOERROR');
      expect(geosite[2]['server'], 'direct-dns-backup');
      expect(geosite[2].containsKey('action'), isFalse);
      // The three stages sit before the fakeip catch-all, and the
      // direct-domain three stages are still ahead of them.
      final fakeipIdx = rules.indexWhere(
        (r) =>
            r['server'] == 'fakeip' &&
            (r['query_type'] as List?)?.contains('A') == true &&
            !r.containsKey('domain_suffix'),
      );
      expect(rules.indexOf(geosite.last), lessThan(fakeipIdx));
      expect(
        rules.indexWhere((r) => r['tag'] == 'direct-primary'),
        lessThan(rules.indexOf(geosite.first)),
      );
    });

    test('no geosite-cn DNS rules without rule-sets or in global mode', () {
      for (final (mode, dir) in [
        (RouteMode.rule, null),
        (RouteMode.global, '/data/rules'),
        (RouteMode.direct, '/data/rules'),
      ]) {
        final (:config, dropped: _) = buildWith(
          const [],
          mode: mode,
          ruleSetDir: dir,
        );
        expect(
          dnsRulesOf(config).any((r) => r['rule_set'] == 'geosite-cn'),
          isFalse,
          reason: '$mode dir=$dir',
        );
      }
    });
  });
}
