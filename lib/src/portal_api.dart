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
/// everything (invite validity, name/QQ already taken) — those
/// answers come back as [PortalException] messages.
String? validateRegistration({
  required String inviteCode,
  required String qqEmail,
  required String username,
  required String password,
  required String confirmPassword,
}) {
  if (inviteCode.trim().isEmpty) return '请填写邀请码';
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
    Map<String, String>? extraHeaders,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final uri = Uri.parse('$baseUrl$path');
    final headers = {
      'Accept': 'application/json',
      if (body != null) 'Content-Type': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
      ...?extraHeaders,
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

  Future<LoginResult> login(String username, String password) async {
    final d = await _request(
      'POST',
      '/api/client/login',
      body: {'username': username, 'password': password},
    );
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
      tokenExpiresAt: (d['token_expires_at'] as num?)?.toInt() ?? 0,
      username: name.isNotEmpty ? name : username,
      isAdmin: user['is_admin'] == true,
      siteName: _asString(d['site_name'], '02 云'),
    );
  }

  /// Register a new account in-app, then log in with the same
  /// credentials so the caller lands on the home page directly.
  ///
  /// Uses the website's existing POST /api/register, which is
  /// guarded by a double-submit CSRF cookie: GET /api/me (anonymous)
  /// issues `portal_csrf` in the body and as a cookie, and the
  /// register POST must echo it in both the Cookie and the
  /// X-Portal-CSRF header. That endpoint creates a browser session,
  /// not a client token, so a normal client login follows. If the
  /// website later adds POST /api/client/register returning a token
  /// directly, this can collapse into one call.
  Future<LoginResult> register({
    required String inviteCode,
    required String qqEmail,
    required String username,
    required String password,
  }) async {
    final meResp = await _rawGet('/api/me');
    final csrf = _asString(meResp['csrf']);
    if (csrf.isEmpty) {
      throw PortalException('注册失败，请稍后再试');
    }
    await _request(
      'POST',
      '/api/register',
      body: {
        'username': username.trim(),
        'password': password,
        'invite_code': inviteCode.trim(),
        'qq_email': qqEmail.trim().toLowerCase(),
      },
      extraHeaders: {'Cookie': 'portal_csrf=$csrf', 'X-Portal-CSRF': csrf},
    );
    try {
      return await login(username.trim(), password);
    } on PortalException {
      // The account exists now; a login hiccup must not read as
      // "registration failed" or the user retries and hits
      // 用户名已被注册.
      throw PortalException('注册成功，但自动登录没成功，请回到登录页手动登录');
    }
  }

  /// GET that returns the decoded body without requiring
  /// success=true semantics beyond a 200 (used for the anonymous
  /// /api/me CSRF bootstrap).
  Future<Map<String, dynamic>> _rawGet(String path) async {
    http.Response resp;
    try {
      resp = await _client
          .get(
            Uri.parse('$baseUrl$path'),
            headers: const {'Accept': 'application/json'},
          )
          .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw PortalException('连接 02 云网站超时，请检查网络');
    } catch (_) {
      throw PortalException('连不上 02 云网站，请检查网络');
    }
    try {
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } catch (_) {}
    throw PortalException('02 云网站返回异常（${resp.statusCode}）', resp.statusCode);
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

  Future<void> logout(String token) async {
    try {
      await _request('POST', '/api/client/logout', token: token, body: {});
    } catch (_) {
      // Local logout proceeds regardless.
    }
  }
}
