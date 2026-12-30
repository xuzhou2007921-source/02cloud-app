import 'dart:convert';

import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/models.dart';
import 'package:cloud/src/sha256.dart';
import 'package:flutter_test/flutter_test.dart';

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

void main() {
  group('Sha256', () {
    test('empty input', () {
      expect(
        Sha256().digestHex(),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
    });

    test('abc', () {
      final h = Sha256()..add(utf8.encode('abc'));
      expect(
        h.digestHex(),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });

    test('chunked input matches one-shot (block boundaries)', () {
      final data = List<int>.generate(100000, (i) => i % 251);
      final oneShot = (Sha256()..add(data)).digestHex();
      final chunked = Sha256();
      var off = 0;
      for (final n in [1, 63, 64, 65, 1000, 8192, 7]) {
        chunked.add(data.sublist(off, off + n));
        off += n;
      }
      chunked.add(data.sublist(off));
      expect(chunked.digestHex(), oneShot);
    });

    test('digestHex does not disturb further adds', () {
      final h = Sha256()..add(utf8.encode('ab'));
      h.digestHex();
      h.add(utf8.encode('c'));
      expect(
        h.digestHex(),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });
  });

  group('ClientUpdate', () {
    test('parses latest_client entry with sha256/size', () {
      final u = ClientUpdate.fromJson({
        'version': '2.0.4',
        'download_path': '/downloads/02cloud-2.0.4-android-arm64.apk',
        'sha256': 'A' * 64,
        'size': 12345,
      });
      expect(u.version, '2.0.4');
      expect(u.sha256, 'a' * 64);
      expect(u.size, 12345);
      expect(u.canInstallInApp, isTrue);
    });

    test('old server without sha256 cannot install in app', () {
      final u = ClientUpdate.fromJson({
        'version': '2.0.4',
        'download_path': '/downloads/x.apk',
      });
      expect(u.canInstallInApp, isFalse);
    });

    test('rejects off-site / traversal download paths', () {
      for (final path in [
        'https://evil.example/x.apk',
        '/downloads/../secret',
        '/api/client/config',
      ]) {
        final u = ClientUpdate(
          version: '2.0.4',
          downloadPath: path,
          sha256: 'a' * 64,
        );
        expect(u.canInstallInApp, isFalse, reason: path);
      }
    });
  });

  group('min_version / release_notes / client_config', () {
    test('parses min_version and release_notes, forced below minimum', () {
      final u = ClientUpdate.fromJson({
        'version': '2.0.4',
        'download_path': '/downloads/x.apk',
        'sha256': 'a' * 64,
        'min_version': '2.0.4',
        'release_notes': '修复已知问题',
      });
      expect(u.releaseNotes, '修复已知问题');
      expect(u.isForcedFor('2.0.3'), isTrue);
      expect(u.isForcedFor('2.0.4'), isFalse);
    });

    test('empty min_version never forces', () {
      const u = ClientUpdate(version: '2.0.4', downloadPath: '/downloads/x');
      expect(u.isForcedFor('1.0.0'), isFalse);
    });

    test('client_config parses and falls back when absent', () {
      final me = MeInfo.fromJson({
        'user': {'username': 'tester'},
        'client_config': {
          'support_qq': '12345',
          'announcement': '公告内容',
          'tips': {'contact_hint': '联系 QQ：12345'},
        },
      });
      expect(me.clientConfig.supportQq, '12345');
      expect(me.announcement, '公告内容');
      expect(me.clientConfig.contactHint, '联系 QQ：12345');
      expect(me.clientConfig.updateFallbackHint, contains('02yun.top'));

      final bare = MeInfo.fromJson({
        'user': {'username': 'tester'},
      });
      expect(bare.clientConfig.supportQq, '3309259623');
      expect(bare.clientConfig.websiteUrl, 'https://02yun.top');
    });
  });

  group('02yun.top always direct', () {
    for (final mode in RouteMode.values) {
      test('$mode: dns + route direct exception before fakeip/final', () {
        final c = SingBoxConfig.build(
          nodes: nodes,
          mode: mode,
          clashSecret: 'x',
          ruleSetDir: '/data/rules',
        );
        final dnsRules = ((c['dns'] as Map)['rules'] as List)
            .cast<Map<String, dynamic>>();
        // v2.0.6: direct DNS is evaluate(primary) -> respond on
        // NOERROR -> route to backup; in direct mode the matcher is
        // dropped so every query gets the fallback.
        final evaluate = dnsRules.firstWhere(
          (r) => r['action'] == 'evaluate' && r['server'] == 'direct-dns',
        );
        if (mode != RouteMode.direct) {
          expect(evaluate['domain_suffix'], contains('02yun.top'));
        }
        expect(
          dnsRules.any((r) => r['server'] == 'direct-dns-backup'),
          isTrue,
        );
        final routeRules = ((c['route'] as Map)['rules'] as List)
            .cast<Map<String, dynamic>>();
        final direct = routeRules.where(
          (r) =>
              (r['domain_suffix'] as List?)?.contains('02yun.top') == true &&
              r['outbound'] == 'direct',
        );
        expect(direct, hasLength(1));
      });
    }
  });
}
