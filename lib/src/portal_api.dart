import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'models.dart';

class PortalException implements Exception {
  final String message;
  final int? status;
  PortalException(this.message, [this.status]);
  bool get isAuth => status == 401;
  @override
  String toString() => message;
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
String? validateRegistration({
  required String inviteCode,
  required String qqEmail,
  required String username,
  required String password,
  required String confirmPassword,
}) {
  if (!RegExp(r'^[1-9][0-9]{4,10}@qq\.com$')
      .hasMatch(qqEmail.trim().toLowerCase())) {
    return '请输入正确的 QQ 邮箱（数字@qq.com）';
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
    final name = _asString(user['username']);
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
    final d = await _request(
      'POST',
      '/api/client/login',
      body: {'username': username, 'password': password},
    );
    return _loginResult(d, username);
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
