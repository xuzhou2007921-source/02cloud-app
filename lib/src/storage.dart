import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';

/// Persists login token (encrypted at rest: Android Keystore AES-GCM,
/// Windows DPAPI — both behind the same `com.portal02.cloud/secure`
/// platform channel), cached nodes/me for offline start, and user
/// settings. Password is never stored.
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

  bool get _requireEncryption => Platform.isWindows || Platform.isAndroid;

  Future<void> saveToken(String token, int expiresAt, String username) async {
    final enc = await _encrypt(token);
    if (enc == null && _requireEncryption) {
      // Refuse to silently downgrade the login token to plaintext on
      // platforms with built-in secure storage (Android Keystore /
      // Windows DPAPI).
      throw StateError('令牌加密存储失败，请重试');
    }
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
    final plain = _prefs.getString('token_plain');
    if (plain != null && _requireEncryption) {
      // One-time migration from pre-v2.0.3 plaintext fallback: re-encrypt
      // and wipe the plaintext key.
      final migrated = await _encrypt(plain);
      await _prefs.remove('token_plain');
      if (migrated != null) {
        await _prefs.setString('token_enc', migrated);
        return plain;
      }
      return null;
    }
    return plain;
  }

  String? get username => _prefs.getString('username');

  Future<void> clearLogin() async {
    for (final k in [
      'token_enc',
      'token_plain',
      'token_expires_at',
      'username',
      'nodes_cache',
      'nodes_cache_enc',
      'me_cache',
    ]) {
      await _prefs.remove(k);
    }
  }

  Future<void> cacheNodes(List<PortalNode> nodes) async {
    final raw = jsonEncode(nodes.map((n) => n.toJson()).toList());
    // Always remove any legacy plaintext cache.
    await _prefs.remove('nodes_cache');
    final enc = await _encrypt(raw);
    if (enc != null) {
      await _prefs.setString('nodes_cache_enc', enc);
    } else if (!_requireEncryption) {
      await _prefs.setString('nodes_cache', raw);
    } else {
      await _prefs.remove('nodes_cache_enc');
    }
  }

  Future<List<PortalNode>> cachedNodes() async {
    try {
      String? raw;
      final enc = _prefs.getString('nodes_cache_enc');
      if (enc != null) {
        raw = await _decrypt(enc);
      } else {
        final legacy = _prefs.getString('nodes_cache');
        if (legacy != null) {
          raw = legacy;
          final parsed = (jsonDecode(raw) as List)
              .map(
                (e) => PortalNode.fromJson((e as Map).cast<String, dynamic>()),
              )
              .toList();
          // Migrate legacy plaintext cache to encrypted storage and delete it.
          await cacheNodes(parsed);
          return parsed;
        }
      }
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

  /// Update version the user tapped 暂不更新 on; the startup check
  /// stays quiet for that version (manual check still shows it).
  String get dismissedUpdateVersion =>
      _prefs.getString('dismissed_update_version') ?? '';
  Future<void> setDismissedUpdateVersion(String v) =>
      _prefs.setString('dismissed_update_version', v);

  int get dismissedAnnouncementAt =>
      _prefs.getInt('dismissed_announcement_at') ?? 0;
  Future<void> setDismissedAnnouncementAt(int v) =>
      _prefs.setInt('dismissed_announcement_at', v);

  List<String> get perAppPackages =>
      _prefs.getStringList('per_app_packages') ?? const [];
  Future<void> setPerAppPackages(List<String> v) =>
      _prefs.setStringList('per_app_packages', v);

  /// Windows connect mode: 'auto' (TUN, fall back to system proxy when
  /// UAC is declined) | 'tun' | 'proxy'.
  String get winConnectMode => _prefs.getString('win_connect_mode') ?? 'auto';
  Future<void> setWinConnectMode(String v) =>
      _prefs.setString('win_connect_mode', v);

  /// Windows: close button minimizes to tray instead of quitting.
  bool get closeToTray => _prefs.getBool('close_to_tray') ?? true;
  Future<void> setCloseToTray(bool v) => _prefs.setBool('close_to_tray', v);

  /// Cached server-delivered routing rules for offline / fetch-failure fallback.
  RoutingRules? cachedRoutingRules() {
    final raw = _prefs.getString('routing_rules_cache');
    if (raw == null || raw.isEmpty) return null;
    try {
      return RoutingRules.tryFromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  Future<void> saveRoutingRules(RoutingRules rules) =>
      _prefs.setString('routing_rules_cache', jsonEncode(rules.toJson()));
}
