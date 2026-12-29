import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/core.dart';
import 'package:cloud/src/models.dart';
import 'package:flutter_test/flutter_test.dart';

const node = PortalNode(
  name: '新加坡—01',
  protocol: 'hysteria2',
  host: 'node1.example.com',
  port: 443,
  credential: 'fixture-password',
  params: {'sni': 'node1.example.com'},
);

void main() {
  group('sanitizeLog', () {
    test('strips credentials, uuid, token and node IPs', () {
      final raw =
          'dial 103.14.79.180:443 password=hunter2 '
          'uuid 123e4567-e89b-12d3-a456-426614174000 '
          'Authorization: Bearer abcdef123456 '
          'secret: xyzsecretvalue1234567890abcd';
      final out = sanitizeLog(raw);
      expect(out, isNot(contains('103.14.79.180')));
      expect(out, isNot(contains('hunter2')));
      expect(out, isNot(contains('123e4567')));
      expect(out, isNot(contains('abcdef123456')));
      expect(out, isNot(contains('xyzsecretvalue')));
    });

    test('keeps loopback/fakeip/dns diagnostics', () {
      const raw = 'clash api 127.0.0.1:19090 dns 198.18.0.1 via 8.8.8.8';
      expect(sanitizeLog(raw), raw);
    });
  });

  group('compareVersions', () {
    test('portal older than current is not an update', () {
      expect(compareVersions('1.0.0', '2.0.1'), lessThan(0));
      expect(compareVersions('2.0.1', '2.0.1'), 0);
      expect(compareVersions('2.1.0', '2.0.1'), greaterThan(0));
      expect(compareVersions('2.0', '2.0.0'), 0);
    });
  });

  group('config rule-sets', () {
    test('no ruleSetDir means no remote download at startup', () {
      final cfg = SingBoxConfig.build(
        nodes: const [node],
        mode: RouteMode.rule,
        clashSecret: 'fixture',
      );
      final route = cfg['route'] as Map;
      expect(route.containsKey('rule_set'), isFalse);
      final rules = route['rules'] as List;
      expect(rules.any((r) => (r as Map).containsKey('rule_set')), isFalse);
      final dnsRules = (cfg['dns'] as Map)['rules'] as List;
      expect(dnsRules.any((r) => (r as Map).containsKey('rule_set')), isFalse);
    });

    test('logPath lands in log.output', () {
      final cfg = SingBoxConfig.build(
        nodes: const [node],
        mode: RouteMode.rule,
        clashSecret: 'fixture',
        ruleSetDir: '/data/rules',
        logPath: '/data/sing-box-core.log',
      );
      expect((cfg['log'] as Map)['output'], '/data/sing-box-core.log');
      expect((cfg['route'] as Map).containsKey('rule_set'), isTrue);
    });
  });
}
