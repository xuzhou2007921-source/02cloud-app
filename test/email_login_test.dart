import 'dart:convert';

import 'package:cloud/src/portal_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Login with QQ email + original password (build 312): the account
// field is sent as-is in the username field, the server resolves
// "@" inputs by qq_email and returns the canonical username.

http.Response jsonResp(Object body, int status) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('PortalApi.login account field', () {
    test('QQ email is sent and canonical username comes back', () async {
      Map<String, dynamic>? sent;
      final api = PortalApi(
        MockClient((req) async {
          expect(req.url.path, '/api/client/login');
          sent = jsonDecode(req.body) as Map<String, dynamic>;
          return jsonResp({
            'success': true,
            'user': {'username': 'mailuser', 'is_admin': false},
            'token': 'tok-1',
            'token_expires_at': 1893456000,
          }, 200);
        }),
      );
      final r = await api.login('123456789@qq.com', 'password-123');
      expect(sent?['username'], '123456789@qq.com');
      expect(sent?['password'], 'password-123');
      expect(r.username, 'mailuser');
    });

    test('username login unchanged, case preserved', () async {
      Map<String, dynamic>? sent;
      final api = PortalApi(
        MockClient((req) async {
          sent = jsonDecode(req.body) as Map<String, dynamic>;
          return jsonResp({
            'success': true,
            'user': {'username': 'MailUser', 'is_admin': false},
            'token': 'tok-2',
            'token_expires_at': 1893456000,
          }, 200);
        }),
      );
      final r = await api.login(' MailUser ', 'password-123');
      expect(sent?['username'], 'MailUser');
      expect(r.username, 'MailUser');
    });

    test('canonical username containing @ is rejected', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({
            'success': true,
            'user': {'username': '123456789@qq.com', 'is_admin': false},
            'token': 'tok-5',
            'token_expires_at': 1893456000,
          }, 200),
        ),
      );
      await expectLater(
        api.login('123456789@qq.com', 'password-123'),
        throwsA(isA<PortalException>()),
      );
    });

    test('uppercase QQ email is lowercased before sending', () async {
      Map<String, dynamic>? sent;
      final api = PortalApi(
        MockClient((req) async {
          sent = jsonDecode(req.body) as Map<String, dynamic>;
          return jsonResp({
            'success': true,
            'user': {'username': 'mailuser', 'is_admin': false},
            'token': 'tok-3',
            'token_expires_at': 1893456000,
          }, 200);
        }),
      );
      await api.login(' 123456789@QQ.COM ', 'password-123');
      expect(sent?['username'], '123456789@qq.com');
    });

    test('email login without canonical username fails, no fallback', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({
            'success': true,
            'token': 'tok-4',
            'token_expires_at': 1893456000,
          }, 200),
        ),
      );
      await expectLater(
        api.login('123456789@qq.com', 'password-123'),
        throwsA(isA<PortalException>()),
      );
    });

    test('wrong password surfaces the generic server error', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({'success': false, 'error': '账号或密码错误'}, 401),
        ),
      );
      await expectLater(
        api.login('123456789@qq.com', 'wrong-password'),
        throwsA(
          isA<PortalException>().having((e) => e.message, 'm', '账号或密码错误'),
        ),
      );
    });
  });
}
