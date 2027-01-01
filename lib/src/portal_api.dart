import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'models.dart';

class PortalException implements Exception {
  final String message;
  final int? status;

  /// Seconds to wait before retrying, when the server sent
  /// retry_after (email-code resend cooldown).
  final int? retryAfter;
  PortalException(this.message, [this.status, this.retryAfter]);
  bool get isAuth => status == 401;
  @override
  String toString() => message;
}

/// What the register page needs to match the server's current rules:
/// registration mode (open/invite/closed) and whether an email
/// verification code is required. Fetched from the public
/// GET /api/register-config; an older server without that endpoint
/// (404) means no code was required when it shipped.
class RegisterConfig {
  final String registrationMode;
  final bool emailCodeRequired;
  final String adminQq;
  const RegisterConfig({
    this.registrationMode = 'open',
    this.emailCodeRequired = false,
    this.adminQq = '',
  });
  bool get closed => registrationMode == 'closed';
  bool get inviteOnly => registrationMode == 'invite';
}

class LoginResult {
  final String token;
  final int tokenExpiresAt;
  final String username;
  final bool isAdmin;
  final String siteName;
  const LoginResult({
    required this.token,
    required this.tokenExpiresAt,
    required this.username,
    required this.isAdmin,
    required this.siteName,
  });
}

String _asString(Object? v, [String fallback = '']) =>
    v is String ? v : fallback;

/// Registration field checks, mirroring the website's register()
/// exactly so the app never sends a form the website would reject
/// with a different message. Returns a plain-language error, or
/// null when the form is ready to send. The website re-checks
/// everything (invite validity when one is given, name/QQ taken) — those
/// answers come back as [PortalException] messages.
/// QQ email shape the website accepts (digits@qq.com).
final qqEmailRegExp = RegExp(r'^[1-9][0-9]{4,10}@qq\.com$');

String? validateRegistration({
  required String inviteCode,
  required String qqEmail,
  required String username,
  required String password,
  required String confirmPassword,
  String emailCode = '',
  bool emailCodeRequired = false,
  bool inviteRequired = false,
}) {
  if (inviteRequired && inviteCode.trim().isEmpty) {
    return '请输入邀请码';
  }
  if (!qqEmailRegExp.hasMatch(qqEmail.trim().toLowerCase())) {
    return '请输入正确的 QQ 邮箱（数字@qq.com）';
  }
  if (emailCodeRequired) {
    final code = emailCode.trim();
    if (code.isEmpty) {
      return '请先点「获取验证码」，再填邮箱里收到的 6 位数字';
    }
    if (!RegExp(r'^[0-9]{6}$').hasMatch(code)) {
      return '验证码是 6 位数字，请检查后重新输入';
    }
  }
  final name = username.trim();
  if (!RegExp(r'^[A-Za-z0-9_]{3,20}$').hasMatch(name)) {
    return '用户名需为 3-20 位字母、数字或下划线';
  }
  const reserved = {'admin', 'root', 'system', 'portal', 'support', 'api'};
  if (reserved.contains(name.toLowerCase())) return '该用户名不可用';
  if (password.length < 8) return '密码至少 8 位';
  if (password != confirmPassword) return '两次输入的密码不一样';
  return null;
}

/// Client for the portal /api/client/* endpoints. Portal base URL is the
/// only hardcoded endpoint; node credentials come from /api/client/config
/// at runtime.
///
/// Parsing is deliberately tolerant (P1-13): a malformed field or one
/// bad node entry must surface as a plain-language [PortalException]
/// (or be skipped), never as a TypeError that wedges startup.
class PortalApi {
  static const baseUrl = 'https://02yun.top';
  final http.Client _client;
  PortalApi([http.Client? client]) : _client = client ?? http.Client();

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    String? token,
    Map<String, dynamic>? body,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final uri = Uri.parse('$baseUrl$path');
    final headers = {
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
    };
    http.Response resp;
    try {
      resp =
          await (method == 'GET'
                  ? _client.get(uri, headers: headers)
                  : _client.post(uri, headers: headers, body: jsonEncode(body)))
              .timeout(timeout);
    } on TimeoutException {
      throw PortalException('连接 02 云网站超时，请检查网络');
    } catch (_) {
      throw PortalException('连不上 02 云网站，请检查网络');
    }
    Map<String, dynamic> data;
    try {
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! Map) throw const FormatException('not an object');
      data = decoded.cast<String, dynamic>();
    } catch (_) {
      throw PortalException('02 云网站返回异常（${resp.statusCode}）', resp.statusCode);
    }
    if (resp.statusCode != 200 || data['success'] != true) {
      final err = _asString(data['error']);
      throw PortalException(
        err.isNotEmpty ? err : '请求失败（${resp.statusCode}）',
        resp.statusCode,
        switch (data['retry_after']) {
          num n => n.toInt(),
          String v => int.tryParse(v.trim()),
          _ => null,
        },
      );
    }
    return data;
  }

  LoginResult _loginResult(Map<String, dynamic> d, String fallbackName) {
    final user = d['user'] is Map
        ? (d['user'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    final token = _asString(d['token']);
    if (token.isEmpty) {
      throw PortalException('登录失败，请稍后再试');
    }
    final name = _asString(user['username']).trim();
    // Email login must never store the typed email as the username:
    // without the canonical name from the server the login fails
    // instead of falling back to the input text.
    if (name.contains('@') ||
        (name.isEmpty && fallbackName.contains('@'))) {
      throw PortalException('登录没成功，请改用用户名登录试试');
    }
    return LoginResult(
      token: token,
      tokenExpiresAt: switch (d['token_expires_at']) {
        num n => n.toInt(),
        String v => int.tryParse(v.trim()) ?? 0,
        _ => 0,
      },
      username: name.isNotEmpty ? name : fallbackName,
      isAdmin: user['is_admin'] == true,
      siteName: _asString(d['site_name'], '02 云'),
    );
  }

  Future<LoginResult> login(String username, String password) async {
    // The account field takes the username or the registered QQ
    // email; emails are case-insensitive, usernames are sent as-is.
    final account = username.trim();
    final normalized = account.contains('@') ? account.toLowerCase() : account;
    final d = await _request(
      'POST',
      '/api/client/login',
      body: {'username': normalized, 'password': password},
    );
    return _loginResult(d, normalized);
  }

  /// Current registration rules from the server, so the register
  /// page shows the invite/email-code fields only when they apply.
  /// A 404 means an older server that predates email codes.
  Future<RegisterConfig> fetchRegisterConfig() async {
    try {
      final d = await _request('GET', '/api/register-config');
      final mode = _asString(
        d['registration_mode'],
        'open',
      ).trim().toLowerCase();
      final requiredRaw = d['email_code_required'];
      return RegisterConfig(
        registrationMode: const {'open', 'invite', 'closed'}.contains(mode)
            ? mode
            : 'open',
        emailCodeRequired:
            requiredRaw == true || requiredRaw == 1 || requiredRaw == 'true',
        adminQq: switch (d['admin_qq']) {
          num n => n.toInt().toString(),
          _ => _asString(d['admin_qq']),
        },
      );
    } on PortalException catch (e) {
      if (e.status == 404) return const RegisterConfig();
      rethrow;
    }
  }

  /// Ask the server to mail a 6-digit registration code to the QQ
  /// email. Returns the resend cooldown and code lifetime, both in
  /// seconds. Server errors (cooldown, daily caps, invite problems)
  /// arrive as plain-language [PortalException] messages; a
  /// cooldown also carries retryAfter.
  Future<({int cooldownSeconds, int expiresInSeconds})> sendEmailCode({
    required String qqEmail,
    required String inviteCode,
  }) async {
    final d = await _request(
      'POST',
      '/api/client/register/email-code',
      body: {
        'qq_email': qqEmail.trim().toLowerCase(),
        'invite_code': inviteCode.trim(),
      },
    );
    int seconds(Object? raw, int fallback) => switch (raw) {
      num n => n.toInt(),
      String v => int.tryParse(v.trim()) ?? fallback,
      _ => fallback,
    };
    return (
      cooldownSeconds: seconds(d['cooldown_seconds'], 60),
      expiresInSeconds: seconds(d['expires_in_seconds'], 600),
    );
  }

  /// Register a new account in-app and land logged in: the website's
  /// POST /api/client/register validates like the web form (invite
  /// code optional while registration is open) and returns a client
  /// token in the same response, same shape as /api/client/login.
  Future<LoginResult> register({
    required String inviteCode,
    required String qqEmail,
    required String username,
    required String password,
    String emailCode = '',
  }) async {
    final name = username.trim();
    try {
      final d = await _request(
        'POST',
        '/api/client/register',
        body: {
          'username': name,
          'password': password,
          'invite_code': inviteCode.trim(),
          'qq_email': qqEmail.trim().toLowerCase(),
          'email_code': emailCode.trim(),
        },
      );
      return _loginResult(d, name);
    } on PortalException catch (e) {
      // Timeout / network drop / 5xx after the request left the app:
      // the account may already exist server-side. Say so plainly
      // instead of inviting a second registration that then fails
      // with 用户名已被注册 (Grok 301 review).
      if (e.status == null || e.status! >= 500) {
        throw PortalException(
          '注册可能已经成功，只是没收到结果。请直接用刚才的用户名和密码登录试试；登录不了再重新注册。',
          e.status,
        );
      }
      rethrow;
    }
  }

  /// Upload sanitized connection logs for the admin to inspect.
  /// The server identifies the account from the Bearer token, so
  /// the payload carries no password/token/subscription material —
  /// only the (already sanitized) log text and plain context.
  /// Success returns ok with no ticket number (owner's choice).
  Future<void> uploadLog(
    String token, {
    required String logText,
    required String appVersion,
    required int buildCode,
    required String platform,
    required String osVersion,
    required String node,
    required String mode,
    required String health,
  }) async {
    await _request(
      'POST',
      '/api/client/log-upload',
      token: token,
      body: {
        'log_text': logText,
        'app_version': appVersion,
        'build_code': buildCode,
        'platform': platform,
        'os_version': osVersion,
        'node': node,
        'mode': mode,
        'health': health,
      },
      timeout: const Duration(seconds: 30),
    );
  }

  Future<MeInfo> me(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final d = await _request(
      'GET',
      '/api/client/me',
      token: token,
      timeout: timeout,
    );
    try {
      return MeInfo.fromJson(d);
    } catch (_) {
      throw PortalException('账号信息读不出来，请稍后再试');
    }
  }

  /// Node list for this account. An empty list is a real answer
  /// (server took the nodes offline) and is returned as-is so the
  /// caller can drop stale cached nodes instead of using them
  /// forever; individual malformed entries are skipped.
  Future<List<PortalNode>> config(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final d = await _request(
      'GET',
      '/api/client/config',
      token: token,
      timeout: timeout,
    );
    final raw = d['nodes'];
    if (raw != null && raw is! List) {
      throw PortalException('节点信息读不出来，请稍后再试');
    }
    final nodes = <PortalNode>[];
    for (final e in (raw as List?) ?? const []) {
      if (e is! Map) continue;
      try {
        final n = PortalNode.fromJson(e.cast<String, dynamic>());
        if (n.name.isNotEmpty && n.host.isNotEmpty && n.credential.isNotEmpty) {
          nodes.add(n);
        }
      } catch (_) {
        // Skip the bad entry, keep the rest.
      }
    }
    return nodes;
  }

  /// Reset the subscription from inside the app (310): the website
  /// rotates the subscription link AND the node credentials, so
  /// old configs on other devices stop working. The app then
  /// pulls the new nodes via [config]. A timeout/5xx is ambiguous
  /// (the rotation may already have happened server-side) — the
  /// caller checks by refreshing the node list instead of assuming
  /// the old credentials still work.
  /// Returns true when the server deduped this reset (same account
  /// reset within the last 20s, nothing rotated again) — the caller
  /// must not treat unchanged nodes as a failed pull in that case.
  Future<bool> resetSubscription(String token) async {
    final data = await _request(
      'POST',
      '/api/client/reset-subscription',
      token: token,
      body: {},
      timeout: const Duration(seconds: 30),
    );
    return data['deduped'] == true;
  }

  Future<void> logout(String token) async {
    try {
      await _request('POST', '/api/client/logout', token: token, body: {});
    } catch (_) {
      // Local logout proceeds regardless.
    }
  }
}
