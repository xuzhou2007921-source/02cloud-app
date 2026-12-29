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

/// Client for the portal /api/client/* endpoints. Portal base URL is the
/// only hardcoded endpoint; node credentials come from /api/client/config
/// at runtime.
class PortalApi {
  static const baseUrl = 'https://02yun.top';
  final http.Client _client;
  PortalApi([http.Client? client]) : _client = client ?? http.Client();

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    String? token,
    Map<String, dynamic>? body,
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
              .timeout(const Duration(seconds: 20));
    } on TimeoutException {
      throw PortalException('连接 02 云服务器超时，请检查网络');
    } catch (_) {
      throw PortalException('无法连接 02 云服务器，请检查网络');
    }
    Map<String, dynamic> data;
    try {
      data = (jsonDecode(utf8.decode(resp.bodyBytes)) as Map)
          .cast<String, dynamic>();
    } catch (_) {
      throw PortalException('02 云服务器响应异常（${resp.statusCode}）', resp.statusCode);
    }
    if (resp.statusCode != 200 || data['success'] != true) {
      throw PortalException(
        (data['error'] as String?) ?? '请求失败（${resp.statusCode}）',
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
    final user = (d['user'] as Map?) ?? const {};
    final token = d['token'] as String?;
    if (token == null || token.isEmpty) {
      throw PortalException('服务器未返回登录令牌，请稍后重试');
    }
    return LoginResult(
      token: token,
      tokenExpiresAt: (d['token_expires_at'] as num?)?.toInt() ?? 0,
      username: (user['username'] ?? username) as String,
      isAdmin: user['is_admin'] == true,
      siteName: (d['site_name'] ?? '02 云') as String,
    );
  }

  Future<MeInfo> me(String token) async =>
      MeInfo.fromJson(await _request('GET', '/api/client/me', token: token));

  Future<List<PortalNode>> config(String token) async {
    final d = await _request('GET', '/api/client/config', token: token);
    final nodes = ((d['nodes'] as List?) ?? const [])
        .map((e) => PortalNode.fromJson((e as Map).cast<String, dynamic>()))
        .where((n) => n.host.isNotEmpty && n.credential.isNotEmpty)
        .toList();
    if (nodes.isEmpty) throw PortalException('暂无可用节点，请联系管理员');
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
