import 'dart:convert';

import 'package:cloud/src/models.dart';
import 'package:cloud/src/portal_api.dart';
import 'package:cloud/src/storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

// 3.0.0+301: pink theme force-light once, in-app registration,
// Grok v3.0.0 review fixes (stale rules, group validation limits).

http.Response jsonResp(Object body, int status) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('validateRegistration mirrors the website', () {
    String? check({
      String invite = 'ABCD-EFGH-IJKL',
      String qq = '123456@qq.com',
      String user = 'friend_1',
      String pass = 'password8',
      String pass2 = 'password8',
    }) => validateRegistration(
      inviteCode: invite,
      qqEmail: qq,
      username: user,
      password: pass,
      confirmPassword: pass2,
    );

    test('valid form passes, QQ case-insensitive', () {
      expect(check(), isNull);
      expect(check(qq: ' 123456@QQ.COM '), isNull);
    });

    test('each bad field gets its plain-language message', () {
      expect(check(invite: ''), isNull); // invite code is optional
      expect(check(invite: ' '), isNull);
      expect(check(qq: 'abc@qq.com'), contains('QQ 邮箱'));
      expect(check(qq: '1234@qq.com'), contains('QQ 邮箱'));
      expect(check(qq: '123456@gmail.com'), contains('QQ 邮箱'));
      expect(check(user: 'ab'), contains('3-20'));
      expect(check(user: 'a b c'), contains('3-20'));
      expect(check(user: 'Admin'), '该用户名不可用');
      expect(check(pass: 'short', pass2: 'short'), '密码至少 8 位');
      expect(check(pass2: 'password9'), '两次输入的密码不一样');
    });
  });

  group('PortalApi.register', () {
    test('bootstraps CSRF, registers, then logs in for a token', () async {
      final seen = <http.Request>[];
      final api = PortalApi(
        MockClient((req) async {
          seen.add(req);
          switch (req.url.path) {
            case '/api/me':
              return jsonResp({
                'success': true,
                'user': null,
                'csrf': 'c1',
              }, 200);
            case '/api/register':
              return jsonResp({
                'success': true,
                'user': {'username': 'friend_1', 'is_admin': false},
              }, 200);
            case '/api/client/login':
              return jsonResp({
                'success': true,
                'token': 'tok',
                'token_expires_at': 9999999999,
                'user': {'username': 'friend_1', 'is_admin': false},
                'site_name': '02 云',
              }, 200);
          }
          return http.Response('{}', 404);
        }),
      );
      final r = await api.register(
        inviteCode: ' ABCD-EFGH-IJKL ',
        qqEmail: '123456@QQ.com',
        username: ' friend_1 ',
        password: 'password8',
      );
      expect(r.token, 'tok');
      expect(r.username, 'friend_1');
      expect(seen.map((e) => e.url.path), [
        '/api/me',
        '/api/register',
        '/api/client/login',
      ]);
      final reg = seen[1];
      expect(reg.headers['Cookie'], 'portal_csrf=c1');
      expect(reg.headers['X-Portal-CSRF'], 'c1');
      expect(jsonDecode(reg.body), {
        'username': 'friend_1',
        'password': 'password8',
        'invite_code': 'ABCD-EFGH-IJKL',
        'qq_email': '123456@qq.com',
      });
    });

    test('empty invite code registers with empty invite_code', () async {
      Map<String, dynamic>? regBody;
      final api = PortalApi(
        MockClient((req) async {
          switch (req.url.path) {
            case '/api/me':
              return jsonResp({'success': true, 'csrf': 'c1'}, 200);
            case '/api/register':
              regBody = jsonDecode(req.body) as Map<String, dynamic>;
              return jsonResp({'success': true}, 200);
            default:
              return jsonResp({
                'success': true,
                'token': 'tok',
                'token_expires_at': 9999999999,
                'user': {'username': 'friend_1', 'is_admin': false},
                'site_name': '02 云',
              }, 200);
          }
        }),
      );
      final r = await api.register(
        inviteCode: '  ',
        qqEmail: '123456@qq.com',
        username: 'friend_1',
        password: 'password8',
      );
      expect(r.token, 'tok');
      expect(regBody?['invite_code'], '');
    });

    test('server rejection surfaces its message, no login attempt', () async {
      var loginTried = false;
      final api = PortalApi(
        MockClient((req) async {
          if (req.url.path == '/api/me') {
            return jsonResp({'success': true, 'csrf': 'c1'}, 200);
          }
          if (req.url.path == '/api/client/login') loginTried = true;
          return jsonResp({'success': false, 'error': '邀请码无效、已用完或已过期'}, 400);
        }),
      );
      await expectLater(
        api.register(
          inviteCode: 'x',
          qqEmail: '123456@qq.com',
          username: 'friend_1',
          password: 'password8',
        ),
        throwsA(
          isA<PortalException>().having(
            (e) => e.message,
            'message',
            '邀请码无效、已用完或已过期',
          ),
        ),
      );
      expect(loginTried, isFalse);
    });

    test('registered but auto-login failed says so honestly', () async {
      final api = PortalApi(
        MockClient((req) async {
          switch (req.url.path) {
            case '/api/me':
              return jsonResp({'success': true, 'csrf': 'c1'}, 200);
            case '/api/register':
              return jsonResp({'success': true}, 200);
            default:
              return jsonResp({'success': false, 'error': '尝试太频繁，请稍后再试'}, 429);
          }
        }),
      );
      await expectLater(
        api.register(
          inviteCode: 'x',
          qqEmail: '123456@qq.com',
          username: 'friend_1',
          password: 'password8',
        ),
        throwsA(
          isA<PortalException>().having(
            (e) => e.message,
            'message',
            contains('注册成功'),
          ),
        ),
      );
    });
  });

  group('stale rules never overwrite newer (groups included)', () {
    RoutingRules rules(int version, String groupDomain) =>
        RoutingRules.tryFromJson({
          'direct_domains': <String>[],
          'proxy_domains': <String>[],
          'rules_version': version,
          'groups': [
            {
              'name': '默认分流',
              'default': 'auto',
              'domains': <String>[],
              'cidrs': <String>[],
            },
            {
              'name': '人工智能',
              'default': 'auto',
              'domains': [groupDomain],
              'cidrs': <String>[],
            },
          ],
        })!;

    test('lower version with different groups is stale', () {
      final current = rules(5, 'new.example.com');
      final stale = rules(4, 'old.example.com');
      expect(current.shouldApplyUpdate(stale), isFalse);
    });

    test('same version group change still applies', () {
      final current = rules(5, 'new.example.com');
      final changed = rules(5, 'other.example.com');
      expect(current.shouldApplyUpdate(changed), isTrue);
    });

    test('higher version applies', () {
      expect(
        rules(5, 'a.example.com').shouldApplyUpdate(rules(6, 'a.example.com')),
        isTrue,
      );
    });
  });

  group('group validation aligned with the website', () {
    RoutingRules withGroups(List<Map<String, dynamic>> groups) =>
        RoutingRules.tryFromJson({
          'direct_domains': <String>[],
          'proxy_domains': <String>[],
          'rules_version': 1,
          'groups': groups,
        })!;

    test('64-char group name accepted, 65 dropped', () {
      final ok = withGroups([
        {
          'name': '组' * 64,
          'default': 'auto',
          'domains': ['a.example.com'],
          'cidrs': <String>[],
        },
      ]);
      expect(ok.groups.any((g) => g.name.length == 64), isTrue);
      final bad = withGroups([
        {
          'name': '组' * 65,
          'default': 'auto',
          'domains': ['a.example.com'],
          'cidrs': <String>[],
        },
      ]);
      expect(bad.groups.any((g) => g.name.length == 65), isFalse);
    });

    test('reserved tag names stay dropped client-side', () {
      for (final name in ['proxy', 'direct', 'auto', 'block']) {
        final r = withGroups([
          {
            'name': name,
            'default': 'auto',
            'domains': ['a.example.com'],
            'cidrs': <String>[],
          },
        ]);
        expect(r.groups.any((g) => g.name == name), isFalse, reason: name);
      }
    });

    test('limits match website: 20 groups, 500 cidrs', () {
      expect(RoutingRules.maxGroups, 20);
      expect(RoutingRules.maxCidrsPerGroup, 500);
      expect(RoutingRules.maxDomainsPerGroup, 500);
    });
  });

  group('pink theme: force light once, then respect the user', () {
    test('stored dark is overridden on first 301 launch only', () async {
      SharedPreferences.setMockInitialValues({'theme_mode': 'dark'});
      final storage = Storage();
      await storage.init();
      expect(storage.themeMode, 'light');
      // User switches back to dark afterwards: kept.
      await storage.setThemeMode('dark');
      final again = Storage();
      await again.init();
      expect(again.themeMode, 'dark');
    });

    test('fresh install defaults to light', () async {
      SharedPreferences.setMockInitialValues({});
      final storage = Storage();
      await storage.init();
      expect(storage.themeMode, 'light');
    });
  });
}
