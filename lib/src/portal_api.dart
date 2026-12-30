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
