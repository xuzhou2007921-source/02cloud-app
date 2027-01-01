import 'dart:convert';

import 'package:cloud/src/portal_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Registration email verification code: register-config fetch,
// send-code call, code validation, register payload.

http.Response jsonResp(Object body, int status) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('validateRegistration email code', () {
    String? check({String code = '', bool required = true}) =>
        validateRegistration(
          inviteCode: '',
          qqEmail: '123456@qq.com',
          username: 'friend_1',
          password: 'password8',
          confirmPassword: 'password8',
          emailCode: code,
          emailCodeRequired: required,
        );

    test('not required: empty code passes (old behaviour)', () {
      expect(check(required: false), isNull);
    });

    test('required: empty code asks to fetch one first', () {
      expect(check(), contains('获取验证码'));
    });

    test('required: malformed codes rejected', () {
      expect(check(code: '12345'), contains('6 位数字'));
      expect(check(code: '1234567'), contains('6 位数字'));
      expect(check(code: '12a456'), contains('6 位数字'));
    });

    test('invite required: empty invite rejected locally', () {
      expect(
        validateRegistration(
          inviteCode: ' ',
          qqEmail: '123456@qq.com',
          username: 'friend_1',
          password: 'password8',
          confirmPassword: 'password8',
          inviteRequired: true,
        ),
        contains('邀请码'),
      );
    });

    test('required: 6 digits pass, spaces trimmed', () {
      expect(check(code: '012345'), isNull);
      expect(check(code: ' 012345 '), isNull);
    });
  });

  group('PortalApi.fetchRegisterConfig', () {
    test('parses mode and code requirement', () async {
      final api = PortalApi(
        MockClient((req) async {
          expect(req.url.path, '/api/register-config');
          return jsonResp({
            'success': true,
            'registration_mode': 'invite',
            'email_code_required': true,
            'admin_qq': '3309259623',
          }, 200);
        }),
      );
      final config = await api.fetchRegisterConfig();
      expect(config.registrationMode, 'invite');
      expect(config.inviteOnly, isTrue);
      expect(config.emailCodeRequired, isTrue);
      expect(config.adminQq, '3309259623');
    });

    test('404 from an older server means no code required', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({'success': false, 'error': '页面不存在'}, 404),
        ),
      );
      final config = await api.fetchRegisterConfig();
      expect(config.emailCodeRequired, isFalse);
      expect(config.closed, isFalse);
    });

    test('malformed fields fall back safely', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({
            'success': true,
            'registration_mode': 'weird',
            'email_code_required': 'yes',
          }, 200),
        ),
      );
      final config = await api.fetchRegisterConfig();
      expect(config.registrationMode, 'open');
      expect(config.emailCodeRequired, isFalse);
    });

    test('mode case and numeric admin qq are tolerated', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({
            'success': true,
            'registration_mode': ' Invite ',
            'email_code_required': 1,
            'admin_qq': 3309259623,
          }, 200),
        ),
      );
      final config = await api.fetchRegisterConfig();
      expect(config.registrationMode, 'invite');
      expect(config.emailCodeRequired, isTrue);
      expect(config.adminQq, '3309259623');
    });

    test('server errors other than 404 surface', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({'success': false, 'error': '请求太频繁'}, 429),
        ),
      );
      await expectLater(
        api.fetchRegisterConfig(),
        throwsA(isA<PortalException>()),
      );
    });
  });

  group('PortalApi.sendEmailCode', () {
    test('posts qq email and invite, returns cooldown', () async {
      final seen = <http.Request>[];
      final api = PortalApi(
        MockClient((req) async {
          seen.add(req);
          return jsonResp({
            'success': true,
            'sent': true,
            'cooldown_seconds': 60,
            'expires_in_seconds': 600,
          }, 200);
        }),
      );
      final sent = await api.sendEmailCode(
        qqEmail: '123456@QQ.com',
        inviteCode: ' ABCD-EFGH ',
      );
      expect(sent.cooldownSeconds, 60);
      expect(sent.expiresInSeconds, 600);
      expect(seen.single.url.path, '/api/client/register/email-code');
      expect(jsonDecode(seen.single.body), {
        'qq_email': '123456@qq.com',
        'invite_code': 'ABCD-EFGH',
      });
    });

    test('cooldown error carries retryAfter', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({
            'success': false,
            'error': '验证码刚发过，请 42 秒后再试。',
            'retry_after': 42,
          }, 429),
        ),
      );
      await expectLater(
        api.sendEmailCode(qqEmail: '123456@qq.com', inviteCode: ''),
        throwsA(
          isA<PortalException>()
              .having((e) => e.retryAfter, 'retryAfter', 42)
              .having((e) => e.message, 'message', contains('42 秒')),
        ),
      );
    });

    test('missing cooldown falls back to 60', () async {
      final api = PortalApi(
        MockClient(
          (req) async => jsonResp({'success': true, 'sent': true}, 200),
        ),
      );
      final sent = await api.sendEmailCode(
        qqEmail: '123456@qq.com',
        inviteCode: '',
      );
      expect(sent.cooldownSeconds, 60);
      expect(sent.expiresInSeconds, 600);
    });
  });

  group('PortalApi.register with email code', () {
    test('code is sent in the register payload', () async {
      Map<String, dynamic>? body;
      final api = PortalApi(
        MockClient((req) async {
          body = jsonDecode(req.body) as Map<String, dynamic>;
          return jsonResp({
            'success': true,
            'token': 'tok',
            'token_expires_at': 9999999999,
            'user': {'username': 'friend_1', 'is_admin': false},
            'site_name': '02 云',
          }, 200);
        }),
      );
      final r = await api.register(
        inviteCode: '',
        qqEmail: '123456@qq.com',
        username: 'friend_1',
        password: 'password8',
        emailCode: ' 012345 ',
      );
      expect(r.token, 'tok');
      expect(body?['email_code'], '012345');
    });

    test('wrong-code server message surfaces unchanged', () async {
      final api = PortalApi(
        MockClient(
          (req) async =>
              jsonResp({'success': false, 'error': '验证码不对，请检查后重新输入。'}, 400),
        ),
      );
      await expectLater(
        api.register(
          inviteCode: '',
          qqEmail: '123456@qq.com',
          username: 'friend_1',
          password: 'password8',
          emailCode: '000000',
        ),
        throwsA(
          isA<PortalException>().having(
            (e) => e.message,
            'message',
            contains('验证码不对'),
          ),
        ),
      );
    });
  });
}
