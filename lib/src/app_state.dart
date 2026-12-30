import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';

import 'config_gen.dart';
import 'core.dart';
import 'models.dart';
import 'portal_api.dart';
import 'storage.dart';
import 'windows_core.dart';
import 'windows_platform.dart';

class AppState extends ChangeNotifier {
  final PortalApi api = PortalApi();
  final Storage storage = Storage();
  late final ProxyCore core = Platform.isWindows
      ? WindowsCore(modePreference: () => storage.winConnectMode)
      : AndroidCore();

  bool ready = false;
  String? token;
  MeInfo? me;
  List<PortalNode> nodes = [];
  RoutingRules routingRules = RoutingRules.defaults();
  RoutingRules? _appliedRoutingRules;
  String? routingNotice;
  void Function(String message)? onNotice;
  String? loadError;
  bool busy = false;

  CoreState coreState = CoreState.stopped;
  String selectedNode = 'auto'; // 'auto' = urltest group
  Map<String, int?> latency = {};
  bool testingLatency = false;
  ({int up, int down}) sessionTraffic = (up: 0, down: 0);
  String? lastError;

  /// Windows HKCU Run-key autostart state (cached for the settings UI).
  bool autostart = false;

  Future<void> setAutostart(bool v) async {
    autostart = v;
    notifyListeners();
    final ok = await WindowsPlatform.instance.setAutostart(v);
    if (!ok) {
      autostart = await WindowsPlatform.instance.autostartEnabled();
      notifyListeners();
    }
  }

  String? _clashSecret;
  ClashApi? _clash;
  Timer? _trafficTimer;
  bool _switchingMode = false;

  void poke() => notifyListeners();

  bool get loggedIn => token != null;
  bool get connected => coreState == CoreState.running;

  /// Active transport label for the UI ('TUN' / '系统代理'), Windows
  /// mainly; null when not connected.
  String? get transportLabel => connected ? core.transportLabel : null;
  bool get transitioning =>
      coreState == CoreState.starting || coreState == CoreState.stopping;
  RouteMode get routeMode => storage.routeMode;

  String get currentNodeLabel {
    if (selectedNode == 'auto') {
      // Best-known node by latency when auto.
      String? best;
      int? bestMs;
      latency.forEach((name, ms) {
        if (ms != null && (bestMs == null || ms < bestMs!)) {
          best = name;
          bestMs = ms;
        }
      });
      return best == null ? '自动选择' : '自动 · $best';
    }
    return selectedNode;
  }

  Future<void> init() async {
    await storage.init();
    if (Platform.isWindows) {
      WindowsPlatform.instance.installHandler();
      await WindowsPlatform.instance.setCloseToTray(storage.closeToTray);
      // Restore a system proxy / stop a core left by a crashed session
      // before any auto-connect.
      await core.recoverStaleState();
      autostart = await WindowsPlatform.instance.autostartEnabled();
      _updateTray();
    }
    selectedNode = storage.selectedNode;
    nodes = await storage.cachedNodes();
    routingRules = storage.cachedRoutingRules() ?? RoutingRules.defaults();
    core.stateStream.listen((s) async {
      coreState = s;
      if (s == CoreState.error) {
        lastError = await core.lastError() ?? '核心启动失败';
        notifyListeners();
      } else if (s == CoreState.running) {
        lastError = null;
      }
      if (Platform.isWindows) _updateTray();
      if (s == CoreState.running) {
        _startTrafficPolling();
        if (_clash != null) refreshLatency();
      } else {
        _trafficTimer?.cancel();
        if (s == CoreState.stopped) sessionTraffic = (up: 0, down: 0);
      }
      notifyListeners();
    });
    token = await storage.token();
    if (token != null) {
      await refresh(silent: true);
      if (storage.autoConnect && nodes.isNotEmpty && !connected) {
        unawaited(connect());
      }
    }
    ready = true;
    notifyListeners();
  }

  Future<void> login(String username, String password) async {
    busy = true;
    loadError = null;
    notifyListeners();
    try {
      final r = await api.login(username.trim(), password);
      token = r.token;
      await storage.saveToken(r.token, r.tokenExpiresAt, r.username);
      await refresh();
    } on PortalException catch (e) {
      loadError = e.message;
      rethrow;
    } catch (e) {
      loadError = '$e';
      rethrow;
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> logout() async {
    if (connected || transitioning) {
      try {
        await disconnect();
      } catch (_) {}
    }
    final t = token;
    token = null;
    me = null;
    nodes = [];
    latency = {};
    _clash = null;
    await storage.clearLogin();
    await core.clearPersistedConfig();
    if (t != null) unawaited(api.logout(t));
    notifyListeners();
  }

  /// Refresh me + nodes from server. On auth failure (401), disconnect any
  /// active tunnel first, clear credentials, and drop to login.
  Future<void> refresh({bool silent = false}) async {
    final t = token;
    if (t == null) return;
    try {
      final results = await Future.wait([api.me(t), api.config(t)]);
      me = results[0] as MeInfo;
      nodes = results[1] as List<PortalNode>;
      if (selectedNode != 'auto' && !nodes.any((n) => n.name == selectedNode)) {
        selectedNode = 'auto';
        await storage.setSelectedNode('auto');
      }
      await storage.cacheNodes(nodes);
      loadError = null;
      await _applyIncomingRoutingRules(me?.clientConfig.routing);
    } on PortalException catch (e) {
      if (e.isAuth) {
        if (connected || transitioning) {
          try {
            await disconnect();
          } catch (_) {}
        }
        token = null;
        me = null;
        nodes = [];
        latency = {};
        _clash = null;
        await storage.clearLogin();
        await core.clearPersistedConfig();
        loadError = '登录已过期，请重新登录';
      } else if (!silent) {
        loadError = e.message;
      }
    }
    notifyListeners();
  }

  Future<void> connect() async {
    if (transitioning || connected) return;
    lastError = null;
    notifyListeners();
    if (nodes.isEmpty) {
      await refresh();
      if (nodes.isEmpty) throw CoreException(loadError ?? '暂无可用节点');
    }
    final granted = await core.prepare();
    if (!granted) throw CoreException('需要允许 VPN 权限才能连接');
    _clashSecret = ClashApi.newSecret();
    final ruleSetDir = await core.ruleSetDir();
    final logPath = await core.logFilePath();
    try {
      // The core decides the concrete inbound (Android TUN; Windows
      // TUN with system-proxy fallback) and ports, then asks us to
      // build the matching config.
      await core.start(
        (plan) => SingBoxConfig.buildJson(
          nodes: nodes,
          mode: routeMode,
          clashSecret: _clashSecret!,
          ruleSetDir: ruleSetDir,
          logPath: logPath,
          includePackages: storage.perAppPackages,
          inbound: plan.inbound,
          mixedPort: plan.mixedPort,
          clashPort: plan.clashPort,
          routing: routingRules,
        ),
        clashSecret: _clashSecret!,
      );
      _appliedRoutingRules = routingRules;
      _clash = ClashApi(_clashSecret!, port: core.clashPort);
    } on CoreException catch (e) {
      lastError = e.message;
      notifyListeners();
      rethrow;
    }
    // Wait for control plane readiness, apply remembered selection, then
    // trigger the initial latency check once _clash is confirmed alive.
    unawaited(_applySelectionAndPing());
  }

  Future<void> _applySelectionAndPing() async {
    var ready = false;
    for (var i = 0; i < 20; i++) {
      if (_clash != null && await _clash!.ping()) {
        ready = true;
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    if (!ready || _clash == null) return;
    if (selectedNode != 'auto') {
      try {
        await _clash!.select(selectedNode);
      } catch (_) {}
    }
    await refreshLatency();
  }

  Future<void> disconnect() => core.stop();

  Future<void> toggle() async {
    if (connected || coreState == CoreState.starting) {
      await disconnect();
    } else {
      await connect();
    }
  }

  Future<void> selectNode(String name) async {
    selectedNode = name;
    await storage.setSelectedNode(name);
    notifyListeners();
    if (connected && _clash != null) {
      await _clash!.select(name == 'auto' ? SingBoxConfig.autoTag : name);
    }
  }

  void _emitNotice(String message) {
    routingNotice = message;
    onNotice?.call(message);
    notifyListeners();
  }

  Future<void> _reconnectWithRules(RoutingRules nextRules) async {
    routingRules = nextRules;
    await disconnect();
    if (coreState != CoreState.stopped) {
      await core.stateStream
          .firstWhere((s) => s == CoreState.stopped || s == CoreState.error)
          .timeout(const Duration(seconds: 6), onTimeout: () => coreState);
    }
    await connect();
  }

  Future<void> _applyIncomingRoutingRules(RoutingRules? incoming) async {
    if (incoming == null) return;
    if (_switchingMode) {
      // Avoid racing with an in-progress mode switch; still cache the latest
      // rules so the next connect/refresh uses them.
      if (routingRules.shouldApplyUpdate(incoming)) {
        routingRules = incoming;
        await storage.saveRoutingRules(incoming);
      }
      return;
    }
    final baseline = connected ? (_appliedRoutingRules ?? routingRules) : routingRules;
    final hasCache = storage.cachedRoutingRules() != null;
    if (connected) _switchingMode = true;
    try {
      final outcome = await applyRoutingUpdate(
        current: baseline,
        incoming: incoming,
        isConnected: connected,
        hasExistingCache: hasCache,
        saveCache: storage.saveRoutingRules,
        reconnectWith: _reconnectWithRules,
      );
      routingRules = outcome.activeRules;
      if (outcome.notice != null) {
        _emitNotice(outcome.notice!);
      }
    } finally {
      _switchingMode = false;
    }
  }

  Future<void> setRouteMode(RouteMode mode) async {
    if (_switchingMode) return;
    await storage.setRouteMode(mode);
    notifyListeners();
    if (connected) {
      // Mode is baked into the generated config; wait for a clean stop
      // before reconnecting so Android VpnService does not race.
      _switchingMode = true;
      try {
        await disconnect();
        if (coreState != CoreState.stopped) {
          await core.stateStream
              .firstWhere((s) => s == CoreState.stopped || s == CoreState.error)
              .timeout(
                const Duration(seconds: 6),
                onTimeout: () => coreState,
              );
        }
        await connect();
      } finally {
        _switchingMode = false;
      }
    }
  }

  Future<void> refreshLatency() async {
    if (!connected || _clash == null || testingLatency) return;
    testingLatency = true;
    notifyListeners();
    try {
      latency = await _clash!.testLatency();
    } catch (_) {
      try {
        latency = (await _clash!.proxies()).latency;
      } catch (_) {}
    } finally {
      testingLatency = false;
      notifyListeners();
    }
  }

  bool get showAnnouncement {
    final m = me;
    return m != null &&
        m.announcement.isNotEmpty &&
        m.announcementUpdatedAt > storage.dismissedAnnouncementAt;
  }

  Future<void> dismissAnnouncement() async {
    final m = me;
    if (m == null) return;
    await storage.setDismissedAnnouncementAt(m.announcementUpdatedAt);
    notifyListeners();
  }

  Future<String> fetchLogs() => core.fetchLogs();
  Future<void> clearLogs() => core.clearLogs();

  void _updateTray() {
    final label = transportLabel;
    unawaited(
      WindowsPlatform.instance.setTrayState(
        connected: connected,
        tooltip: connected
            ? '02 云 · 已连接${label == null ? '' : '（$label）'}'
            : '02 云 · 未连接',
      ),
    );
  }

  void _startTrafficPolling() {
    _trafficTimer?.cancel();
    _trafficTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (_clash == null) return;
      try {
        sessionTraffic = await _clash!.trafficTotals();
        notifyListeners();
      } catch (_) {}
    });
  }
}
