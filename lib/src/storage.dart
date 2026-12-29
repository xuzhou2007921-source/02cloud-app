import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';

/// Persists login token (encrypted at rest on Android via Keystore
/// AES-GCM through a platform channel; plaintext prefs fallback on
/// Windows until DPAPI lands in phase 2), cached nodes/me for offline
/// start, and user settings. Password is never stored.
class Storage {
  static const _secure = MethodChannel('com.portal02.cloud/secure');
  late final SharedPreferences _prefs;

  Future<void> init() async => _prefs = await SharedPreferences.getInstance();

  Future<String?> _encrypt(String plain) async {
    try {
      return await _secure.invokeMethod<String>('encrypt', {'value': plain});
    } catch (_) {
      return null;
    }
  }

  Future<String?> _decrypt(String cipher) async {
    try {
      return await _secure.invokeMethod<String>('decrypt', {'value': cipher});
    } catch (_) {
      return null;
    }
  }

  Future<void> saveToken(String token, int expiresAt, String username) async {
    final enc = await _encrypt(token);
    if (enc != null) {
      await _prefs.setString('token_enc', enc);
      await _prefs.remove('token_plain');
    } else {
      await _prefs.setString('token_plain', token);
      await _prefs.remove('token_enc');
    }
    await _prefs.setInt('token_expires_at', expiresAt);
    await _prefs.setString('username', username);
  }

  Future<String?> token() async {
    final exp = _prefs.getInt('token_expires_at') ?? 0;
    if (exp > 0 && DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp) {
      return null;
    }
    final enc = _prefs.getString('token_enc');
    if (enc != null) return _decrypt(enc);
    return _prefs.getString('token_plain');
  }

  String? get username => _prefs.getString('username');

  Future<void> clearLogin() async {
    for (final k in [
      'token_enc',
      'token_plain',
      'token_expires_at',
      'username',
      'nodes_cache',
      'me_cache',
    ]) {
      await _prefs.remove(k);
    }
  }

  Future<void> cacheNodes(List<PortalNode> nodes) => _prefs.setString(
    'nodes_cache',
    jsonEncode(nodes.map((n) => n.toJson()).toList()),
  );

  List<PortalNode> cachedNodes() {
    try {
      final raw = _prefs.getString('nodes_cache');
      if (raw == null) return [];
      return (jsonDecode(raw) as List)
          .map((e) => PortalNode.fromJson((e as Map).cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  RouteMode get routeMode =>
      RouteModeLabel.fromKey(_prefs.getString('route_mode'));
  Future<void> setRouteMode(RouteMode m) =>
      _prefs.setString('route_mode', m.key);

  String get selectedNode => _prefs.getString('selected_node') ?? 'auto';
  Future<void> setSelectedNode(String name) =>
      _prefs.setString('selected_node', name);

  bool get autoConnect => _prefs.getBool('auto_connect') ?? false;
  Future<void> setAutoConnect(bool v) => _prefs.setBool('auto_connect', v);

  String get themeMode => _prefs.getString('theme_mode') ?? 'system';
  Future<void> setThemeMode(String v) => _prefs.setString('theme_mode', v);

  int get dismissedAnnouncementAt =>
      _prefs.getInt('dismissed_announcement_at') ?? 0;
  Future<void> setDismissedAnnouncementAt(int v) =>
      _prefs.setInt('dismissed_announcement_at', v);

  List<String> get perAppPackages =>
      _prefs.getStringList('per_app_packages') ?? const [];
  Future<void> setPerAppPackages(List<String> v) =>
      _prefs.setStringList('per_app_packages', v);
}
