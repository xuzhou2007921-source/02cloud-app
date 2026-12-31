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
  SharedPreferences? _prefs;

  /// Never throws: a broken prefs store must not wedge the app on the
  /// splash screen. Every getter below falls back to a default and
  /// every setter becomes a no-op when [_prefs] is null.
  Future<void> init() async {
    try {
      _prefs = await SharedPreferences.getInstance();
    } catch (_) {
      _prefs = null;
    }
    // Pink rebrand (3.0.0+301): first launch of this build forces
    // light pink once, overriding a stored dark/system choice —
    // same as the website. After that the user's own appearance
    // choice is respected again.
    if (_prefs != null &&
        !(_prefs!.getBool('theme_force_light_20261231') ?? false)) {
      await _prefs!.setString('theme_mode', 'light');
      await _prefs!.setBool('theme_force_light_20261231', true);
    }
  }

  bool get available => _prefs != null;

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
      throw StateError('登录信息保存失败，请重试');
    }
    if (enc != null) {
      await _prefs?.setString('token_enc', enc);
      await _prefs?.remove('token_plain');
    } else {
      await _prefs?.setString('token_plain', token);
      await _prefs?.remove('token_enc');
    }
    await _prefs?.setInt('token_expires_at', expiresAt);
    await _prefs?.setString('username', username);
  }

  Future<String?> token() async {
    final exp = _prefs?.getInt('token_expires_at') ?? 0;
    if (exp > 0 && DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp) {
      return null;
    }
    final enc = _prefs?.getString('token_enc');
    if (enc != null) return _decrypt(enc);
    final plain = _prefs?.getString('token_plain');
    if (plain != null && _requireEncryption) {
      // One-time migration from pre-v2.0.3 plaintext fallback: re-encrypt
      // and wipe the plaintext key.
      final migrated = await _encrypt(plain);
      await _prefs?.remove('token_plain');
      if (migrated != null) {
        await _prefs?.setString('token_enc', migrated);
        return plain;
      }
      return null;
    }
    return plain;
  }

  String? get username => _prefs?.getString('username');

  /// True when a stored token exists but its expiry has passed. The
  /// cached nodes/username are kept so a still-running tunnel can be
  /// preserved while the user logs in again (P1-17).
  bool get tokenExpired {
    final exp = _prefs?.getInt('token_expires_at') ?? 0;
    return exp > 0 && DateTime.now().millisecondsSinceEpoch ~/ 1000 > exp;
  }

  /// Drop only the auth token (401 / expiry). Username, cached nodes
  /// and their owner stay, so re-login as the same account can reuse
  /// them and a live tunnel is not torn down.
  Future<void> clearAuthToken() async {
    for (final k in ['token_enc', 'token_plain', 'token_expires_at']) {
      await _prefs?.remove(k);
    }
  }

  Future<void> clearLogin() async {
    for (final k in [
      'token_enc',
      'token_plain',
      'token_expires_at',
      'username',
      'nodes_cache',
      'nodes_cache_enc',
      'nodes_cache_at',
      'nodes_cache_owner',
      'clash_secret_enc',
      'clash_secret_plain',
      'resume_after_update',
      'me_cache',
      'latency_cache',
    ]) {
      await _prefs?.remove(k);
    }
  }

  /// When the cached node list was fetched from the server (null for
  /// legacy caches written before timestamps existed).
  DateTime? get nodesCacheUpdatedAt {
    final ms = _prefs?.getInt('nodes_cache_at') ?? 0;
    return ms <= 0 ? null : DateTime.fromMillisecondsSinceEpoch(ms);
  }

  /// Account the cached nodes belong to; null for legacy caches.
  String? get nodesCacheOwner => _prefs?.getString('nodes_cache_owner');

  Future<void> clearNodesCache() async {
    for (final k in [
      'nodes_cache',
      'nodes_cache_enc',
      'nodes_cache_at',
      'nodes_cache_owner',
    ]) {
      await _prefs?.remove(k);
    }
  }

  Future<void> cacheNodes(
    List<PortalNode> nodes, {
    String? owner,
    DateTime? at,
  }) async {
    final raw = jsonEncode(nodes.map((n) => n.toJson()).toList());
    // Always remove any legacy plaintext cache.
    await _prefs?.remove('nodes_cache');
    final enc = await _encrypt(raw);
    if (enc != null) {
      await _prefs?.setString('nodes_cache_enc', enc);
    } else if (!_requireEncryption) {
      await _prefs?.setString('nodes_cache', raw);
    } else {
      await _prefs?.remove('nodes_cache_enc');
    }
    await _prefs?.setInt(
      'nodes_cache_at',
      (at ?? DateTime.now()).millisecondsSinceEpoch,
    );
    final o = owner ?? username;
    if (o != null && o.isNotEmpty) {
      await _prefs?.setString('nodes_cache_owner', o);
    }
  }

  // ------------------------------------------------- clash secret
  /// Persist the Clash API secret (encrypted, same store as the login
  /// token) so a restarted app process can take over a VPN/core that
  /// kept running while the process was dead (P0-3). Returns false
  /// when encryption is required but unavailable — the secret is then
  /// kept in memory only and takeover falls back to stop+reconnect.
  Future<bool> saveClashSecret(String secret) async {
    final enc = await _encrypt(secret);
    if (enc != null) {
      await _prefs?.setString('clash_secret_enc', enc);
      await _prefs?.remove('clash_secret_plain');
      return true;
    }
    if (_requireEncryption) return false;
    // Dev/test platforms without a secure store only.
    await _prefs?.setString('clash_secret_plain', secret);
    return true;
  }

  Future<String?> clashSecret() async {
    final enc = _prefs?.getString('clash_secret_enc');
    if (enc != null) return _decrypt(enc);
    if (_requireEncryption) return null;
    return _prefs?.getString('clash_secret_plain');
  }

  Future<void> clearClashSecret() async {
    await _prefs?.remove('clash_secret_enc');
    await _prefs?.remove('clash_secret_plain');
  }

  /// Set before handing an update to the system installer while
  /// connected; the next launch (or return to foreground) reconnects
  /// automatically once, even if 打开自动连接 is off.
  bool get resumeAfterUpdate => _prefs?.getBool('resume_after_update') ?? false;
  Future<void> setResumeAfterUpdate(bool v) async =>
      _prefs?.setBool('resume_after_update', v);

  /// Version an in-app Windows update was installing when the app
  /// exited to let the installer run. At next launch, if the app
  /// is still older than this, the install did not take and the
  /// user is told instead of silently staying on the old version.
  String get pendingUpdateVersion =>
      _prefs?.getString('pending_update_version') ?? '';

  /// Build number of that pending update, 0 when unknown (recorded
  /// by an older app version, or the server reported no build).
  /// Lets the next launch tell a same-version re-release that did
  /// not install from one that did.
  int get pendingUpdateBuild => _prefs?.getInt('pending_update_build') ?? 0;
  Future<void> setPendingUpdateVersion(String v, {int buildCode = 0}) async {
    if (v.isEmpty) {
      await _prefs?.remove('pending_update_version');
      await _prefs?.remove('pending_update_build');
    } else {
      await _prefs?.setString('pending_update_version', v);
      if (buildCode > 0) {
        await _prefs?.setInt('pending_update_build', buildCode);
      } else {
        await _prefs?.remove('pending_update_build');
      }
    }
  }

  static List<PortalNode> _parseNodes(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    final out = <PortalNode>[];
    for (final e in decoded) {
      if (e is! Map) continue;
      try {
        final n = PortalNode.fromJson(e.cast<String, dynamic>());
        if (n.name.isNotEmpty && n.host.isNotEmpty) out.add(n);
      } catch (_) {
        // One malformed cached entry must not lose the rest.
      }
    }
    return out;
  }

  Future<List<PortalNode>> cachedNodes() async {
    try {
      final enc = _prefs?.getString('nodes_cache_enc');
      if (enc != null) {
        final raw = await _decrypt(enc);
        return raw == null ? [] : _parseNodes(raw);
      }
      final legacy = _prefs?.getString('nodes_cache');
      if (legacy != null) {
        final parsed = _parseNodes(legacy);
        // Migrate legacy plaintext cache to encrypted storage and
        // delete it. Keep any existing timestamp/owner metadata.
        final knownAt = nodesCacheUpdatedAt;
        await cacheNodes(parsed, owner: nodesCacheOwner, at: knownAt);
        if (knownAt == null) {
          // Legacy cache of unknown age: keep it marked unknown
          // (shown as 过期) instead of pretending it is fresh.
          await _prefs?.remove('nodes_cache_at');
        }
        return parsed;
      }
      return [];
    } catch (_) {
      return [];
    }
  }

  RouteMode get routeMode =>
      RouteModeLabel.fromKey(_prefs?.getString('route_mode'));
  Future<void> setRouteMode(RouteMode m) async =>
      _prefs?.setString('route_mode', m.key);

  String get selectedNode => _prefs?.getString('selected_node') ?? 'auto';
  Future<void> setSelectedNode(String name) async =>
      _prefs?.setString('selected_node', name);

  /// Saved strategy-group choices: group name -> 'auto' | 'direct'
  /// | node name. Groups the user never touched are absent and use
  /// their delivered/built-in default. The 默认分流 entry mirrors
  /// [selectedNode] (the historical node picker); both are written
  /// together so downgrading to an older app keeps the node choice.
  Map<String, String> get groupSelections {
    final raw = _prefs?.getString('group_selections');
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      return {
        for (final e in decoded.entries)
          if (e.value is String && (e.value as String).isNotEmpty)
            e.key.toString(): e.value as String,
      };
    } catch (_) {
      return {};
    }
  }

  Future<void> setGroupSelections(Map<String, String> selections) async =>
      _prefs?.setString('group_selections', jsonEncode(selections));

  bool get autoConnect => _prefs?.getBool('auto_connect') ?? false;
  Future<void> setAutoConnect(bool v) async =>
      _prefs?.setBool('auto_connect', v);

  String get themeMode => _prefs?.getString('theme_mode') ?? 'light';
  Future<void> setThemeMode(String v) async =>
      _prefs?.setString('theme_mode', v);

  /// Update the user tapped 暂不更新 on, as a ClientUpdate
  /// dismissKey ('version' or 'version+build'); the startup check
  /// stays quiet for that exact release (manual check still shows
  /// it, and a newer build of the same version prompts again).
  String get dismissedUpdateVersion =>
      _prefs?.getString('dismissed_update_version') ?? '';
  Future<void> setDismissedUpdateVersion(String v) async =>
      _prefs?.setString('dismissed_update_version', v);

  int get dismissedAnnouncementAt =>
      _prefs?.getInt('dismissed_announcement_at') ?? 0;
  Future<void> setDismissedAnnouncementAt(int v) async =>
      _prefs?.setInt('dismissed_announcement_at', v);

  List<String> get perAppPackages =>
      _prefs?.getStringList('per_app_packages') ?? const [];
  Future<void> setPerAppPackages(List<String> v) async =>
      _prefs?.setStringList('per_app_packages', v);

  /// Windows connect mode: 'auto' (TUN, fall back to system proxy when
  /// UAC is declined) | 'tun' | 'proxy'.
  String get winConnectMode => _prefs?.getString('win_connect_mode') ?? 'auto';
  Future<void> setWinConnectMode(String v) async =>
      _prefs?.setString('win_connect_mode', v);

  /// Windows: close button minimizes to tray instead of quitting.
  bool get closeToTray => _prefs?.getBool('close_to_tray') ?? true;
  Future<void> setCloseToTray(bool v) async =>
      _prefs?.setBool('close_to_tray', v);

  /// Cached server-delivered routing rules for offline / fetch-failure fallback.
  RoutingRules? cachedRoutingRules() {
    final raw = _prefs?.getString('routing_rules_cache');
    if (raw == null || raw.isEmpty) return null;
    try {
      return RoutingRules.tryFromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  Future<void> saveRoutingRules(RoutingRules rules) async =>
      _prefs?.setString('routing_rules_cache', jsonEncode(rules.toJson()));

  /// Last latency results (307): node name -> {ms, at, ok}.
  /// Survives disconnect/restart so the node page can show the
  /// previous result before connecting. No addresses/secrets.
  Map<String, ({int? ms, int at, bool ok})> get latencyCache {
    final raw = _prefs?.getString('latency_cache');
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      int? asInt(Object? v) => switch (v) {
        num n => n.toInt(),
        String s => int.tryParse(s.trim()),
        _ => null,
      };
      // 308: prune undated / ancient / future / malformed entries
      // on read so stale results cannot resurrect forever.
      final now = DateTime.now().millisecondsSinceEpoch;
      final cutoff = now - const Duration(days: 7).inMilliseconds;
      final out = <String, ({int? ms, int at, bool ok})>{};
      for (final e in decoded.entries) {
        if (e.value is! Map) continue;
        final m = e.value as Map;
        final at = asInt(m['at']) ?? 0;
        if (at < cutoff || at > now + 86400000) continue;
        final ms = asInt(m['ms']);
        out[e.key.toString()] = (
          ms: ms != null && ms > 0 ? ms : null,
          at: at,
          ok: m['ok'] == true && ms != null && ms > 0,
        );
      }
      return out;
    } catch (_) {
      return {};
    }
  }

  /// 308: latency results belong to an account's node list; clear
  /// them on logout / account switch.
  Future<void> clearLatencyCache() async => _prefs?.remove('latency_cache');

  Future<void> saveLatencyCache(
    Map<String, ({int? ms, int at, bool ok})> cache,
  ) async => _prefs?.setString(
    'latency_cache',
    jsonEncode({
      for (final e in cache.entries)
        e.key: {'ms': e.value.ms, 'at': e.value.at, 'ok': e.value.ok},
    }),
  );
}
