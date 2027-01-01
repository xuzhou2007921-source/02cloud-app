import 'dart:async';
import 'dart:io' show Directory, File, Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;

import 'config_gen.dart';
import 'core.dart';
import 'models.dart';
import 'portal_api.dart';
import 'storage.dart';
import 'windows_core.dart';
import 'windows_platform.dart';

/// Truthful connection health (P0-4). `connected` (core process
/// running) alone never means the node works:
/// - [checking]: core is up, first probe has not succeeded yet;
/// - [healthy]: core running + Clash API reachable + at least one
///   probe through the current selection succeeded;
/// - [problem]: core running but the control interface is dead or
///   every probe failed — the UI must say so and offer recovery.
enum HealthState { disconnected, connecting, checking, healthy, problem }

/// 304 start/checking watchdog limits (pure, unit-tested).
Duration? connectWatchdogLimit({
  required bool transitioning,
  required HealthState health,
}) {
  if (transitioning || health == HealthState.connecting) {
    return const Duration(seconds: 30);
  }
  if (health == HealthState.checking) return const Duration(seconds: 60);
  return null;
}

bool connectWatchdogShouldFire({
  required bool transitioning,
  required HealthState health,
}) =>
    transitioning ||
    health == HealthState.connecting ||
    health == HealthState.checking;

/// 308: first-verdict grace is a TIME WINDOW, not a one-shot: for
/// 90s after the core starts, a never-yet-healthy connection stays
/// in checking instead of being judged problem / auto-reconnected
/// on the second probe (307 consumed the grace on the first probe
/// and judged ~15s later, still inside the warm-up window).
bool firstProbeGraceActive({
  required DateTime? startedAt,
  required DateTime now,
  required bool everHealthyThisCore,
}) =>
    !everHealthyThisCore &&
    startedAt != null &&
    !now.isBefore(startedAt) &&
    now.difference(startedAt) < const Duration(seconds: 90);

/// Per-node latency state. The UI must never show 测速中 unless a
/// test is actually running, nor a red dot for "not tested yet".
enum LatencyStatus { untested, testing, ok, timeout, interfaceDown }

class LatencyInfo {
  final LatencyStatus status;
  final int? ms;
  final DateTime? testedAt;
  const LatencyInfo(this.status, {this.ms, this.testedAt});
  const LatencyInfo.untested() : this(LatencyStatus.untested);

  bool get isStale {
    final t = testedAt;
    return t != null && DateTime.now().difference(t).inMinutes >= 5;
  }
}

/// Plain-language latency label. [testing] is whether a test is
/// running right now; a stale/failed/untested value must never be
/// dressed up as 测速中… (Grok's LatencyPill finding).
String latencyLabel(LatencyInfo? info, {required bool testing}) {
  if (testing && (info == null || info.status != LatencyStatus.ok)) {
    return '测速中…';
  }
  return switch (info?.status) {
    LatencyStatus.ok => info!.ms == null ? '未测速' : '${info.ms} ms',
    LatencyStatus.timeout => '连不上',
    LatencyStatus.interfaceDown => '连接异常',
    LatencyStatus.testing => testing ? '测速中…' : '未测速',
    _ => '未测速',
  };
}

/// Content signature of a node list, to detect "the server changed
/// the nodes" after a refresh (address/port/credential/params).
String nodesSignature(List<PortalNode> nodes) {
  final parts = nodes.map((n) {
    final keys = n.params.keys.toList()..sort();
    final params = keys.map((k) => '$k=${n.params[k]}').join('&');
    return '${n.name}|${n.protocol}|${n.host}|${n.port}|'
        '${n.credential}|$params';
  }).toList()..sort();
  return parts.join('\n');
}

bool nodesChanged(List<PortalNode> a, List<PortalNode> b) =>
    nodesSignature(a) != nodesSignature(b);

typedef ClashFactory = ClashApi Function(String secret, int port);

class AppState extends ChangeNotifier with WidgetsBindingObserver {
  final PortalApi api;
  final Storage storage;
  late final ProxyCore core;
  final ClashFactory _clashFactory;

  AppState({
    PortalApi? api,
    Storage? storage,
    ProxyCore? core,
    ClashFactory? clashFactory,
  }) : api = api ?? PortalApi(),
       storage = storage ?? Storage(),
       _clashFactory =
           clashFactory ?? ((secret, port) => ClashApi(secret, port: port)) {
    this.core =
        core ??
        (Platform.isWindows
            ? WindowsCore(modePreference: () => this.storage.winConnectMode)
            : AndroidCore());
  }

  /// Set by main() so log exports carry the real app version.
  String appVersion = '';

  /// Build number matching [appVersion] (pubspec `+N`), set by
  /// main(). Same-version re-releases are told apart by this.
  int appBuild = 0;

  String get appVersionLabel =>
      appBuild > 0 ? '$appVersion+$appBuild' : appVersion;

  bool ready = false;
  String? token;
  MeInfo? me;
  List<PortalNode> nodes = [];
  RoutingRules routingRules = RoutingRules.defaults();
  RoutingRules? _appliedRoutingRules;
  String? routingNotice;
  void Function(String message)? onNotice;
  String? loadError;

  /// Visible refresh failure (banner on home/nodes), e.g. node list
  /// could not be updated and stale data is in use. Never silent.
  String? refreshError;
  bool refreshing = false;
  bool busy = false;

  /// Login expired (401) but a live tunnel was deliberately kept.
  /// UI shows the login page with an explanation; logging in again
  /// as the same account restores everything without dropping it.
  bool authExpired = false;

  /// Whether [nodes] are known to belong to the current account
  /// (fetched this session, or cached under the same username).
  /// Connecting with another account's cached nodes is refused.
  bool nodesVerified = false;
  DateTime? nodesUpdatedAt;

  CoreState coreState = CoreState.stopped;
  HealthState health = HealthState.disconnected;
  String? healthMessage;
  bool clashReachable = false;
  DateTime? lastProbeOkAt;

  /// Saved strategy-group choices: group name -> 'auto' | 'direct'
  /// | node name. Groups absent here use their own default.
  Map<String, String> groupSelections = {};

  /// The 默认分流 group's choice — exactly what the historical node
  /// picker edits, so the two can never disagree. 'auto' = urltest
  /// group, 'direct' = no node, otherwise a node name. Persisted
  /// both inside [groupSelections] and under the legacy
  /// selected_node key (see Storage.groupSelections).
  String get selectedNode {
    final chosen =
        groupSelections[StrategyGroup.defaultGroupName] ??
        StrategyGroup.autoSelection;
    // 309: a saved choice naming a dropped/missing node reads as
    // the group default everywhere (UI, health, labels), matching
    // the selector default the config actually carries.
    if (chosen != StrategyGroup.autoSelection &&
        chosen != StrategyGroup.directSelection &&
        nodes.isNotEmpty &&
        !usableNodeNames.contains(chosen)) {
      return routingRules.defaultGroup.defaultSelection;
    }
    return chosen;
  }

  set selectedNode(String name) =>
      groupSelections[StrategyGroup.defaultGroupName] = name;

  /// Selector's actual current outbound / auto group's actual node,
  /// from the Clash API — the only truthful "current node".
  String? selectorNow;
  String? autoNow;

  /// Every group selector's actual current outbound by group name,
  /// from the Clash API; empty while disconnected. The strategy
  /// page shows this when available so a taken-over core cannot be
  /// mislabeled with a stale saved choice.
  Map<String, String> groupNow = {};

  Map<String, LatencyInfo> latencyInfo = {};
  bool testingLatency = false;
  ({int up, int down}) sessionTraffic = (up: 0, down: 0);

  /// Traffic interface failed: show 读不到， never a fake 0 B.
  bool trafficError = false;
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
  Timer? _healthTimer;
  Timer? _nodesTimer;
  int _healthTick = 0;
  DateTime? _lastInterfaceRefreshAt;

  /// Serializes connect/disconnect/mode-switch/reconnect so they can
  /// never race each other (P1-16). Rejected attempts get feedback.
  bool _opBusy = false;

  /// 308: every acquire takes a new operation id and every release
  /// goes through [_releaseOp], which drains (or expires) a queued
  /// disconnect. 307 had release points that never drained, so a
  /// queued disconnect could linger and fire after a later,
  /// unrelated operation — or never fire at all.
  int _opId = 0;
  String _opKind = '';

  bool _acquireOp(String kind) {
    if (_opBusy) return false;
    _opBusy = true;
    _opId++;
    _opKind = kind;
    return true;
  }

  void _releaseOp() {
    _opBusy = false;
    _opKind = '';
    if (!_disposed) notifyListeners();
    unawaited(_drainQueuedDisconnect());
  }

  /// 307: disconnect requested while an operation holds the lock.
  /// Honored as soon as THAT operation frees the lock (308:
  /// generation-checked, so a stale queue can never fire late).
  bool _queuedDisconnect = false;
  int _queuedDisconnectOpId = -1;
  int _queuedDisconnectSessionGen = -1;

  void _queueDisconnect() {
    _queuedDisconnect = true;
    _queuedDisconnectOpId = _opId;
    _queuedDisconnectSessionGen = _sessionGen;
  }

  DateTime? _lastRefreshOkAt;
  int _healthyGen = -1;
  ({int up, int down})? _lastTrafficSample;
  DateTime? _lastTrafficAt;
  ({double up, double down}) speedBps = (up: 0, down: 0);
  bool _switchingMode = false;
  RouteMode? _routeModeOverride;
  int _refreshGen = 0;
  bool _autoHealAttempted = false;
  bool _healing = false;
  bool _takeoverAttempted = false;
  bool _disposed = false;

  /// A connect/reconnect operation is in flight (holds [_opBusy]).
  /// Core-state events during it must not trigger takeover or health
  /// verdicts — the operation itself probes when the core is up
  /// (v2.0.7: status checks racing ahead of the core).
  bool _connectInProgress = false;

  /// Logout requested while an operation holds the lock: the
  /// in-flight connect must not leave a tunnel behind (P1-2).
  bool _logoutPending = false;

  /// 308: _authenticate mutex (double Enter / double tap).
  bool _authInFlight = false;

  /// 310: a subscription reset is in flight (UI spinner/disable).
  bool resettingSubscription = false;

  /// 310: confirm/progress dialog flow is open (double-tap guard).
  bool resetFlowActive = false;

  /// Bumped on every logout. A connect that started under an older
  /// session generation must abort instead of bringing the tunnel
  /// up after logout — even when logout's 90s wait timed out while
  /// a UAC/VPN consent dialog was still open (v2.0.8).
  int _sessionGen = 0;

  /// Bumped whenever the core stops or a new core starts. Latency
  /// probes and health checks from an older generation are stale:
  /// their results must never be written back or judge the new
  /// connection (2026-12-31 Windows 连接异常 false alarm).
  int _coreGen = 0;
  Future<bool>? _latencyInFlight;
  int _latencyInFlightGen = -1;
  DateTime? _lastLatencyProbeAt;
  String? _lastLatencyProbeDetail;

  /// When the core last reached running, and when an automatic
  /// reconnect last fired — auto-reconnect cooldown bookkeeping so
  /// a flapping probe cannot restart the core every few seconds
  /// (2026-12-31 Windows log: 3 starts in 22s).
  DateTime? _lastCoreStartedAt;

  /// Signature of the node list the running core was started with
  /// ('' = unknown, e.g. takeover). The reset recheck only skips
  /// its reconnect when the tunnel provably runs current nodes.
  String _coreStartNodesSig = '';
  DateTime? _lastAutoReconnectAt;
  Timer? _deferredHealTimer;
  Timer? _connectWatchdogTimer;
  Timer? _deferredNodeReconnectTimer;
  Timer? _resetRecheckTimer;

  /// Recent reconnects (time + plain reason), newest last, kept in
  /// memory for the log export header. No secrets, no addresses.
  final List<({DateTime at, String reason})> reconnectHistory = [];

  /// Persistent plain-language note about the active transport,
  /// e.g. Windows fell back to system proxy after UAC was declined.
  /// Shown on the home page while connected; never silent (P1-3).
  String? transportNotice;

  /// Set when a previous in-app Windows update apparently did not
  /// take (still on the old version at next launch).
  String? updateFailureNotice;

  void _recordReconnect(String reason) {
    reconnectHistory.add((at: DateTime.now(), reason: reason));
    if (reconnectHistory.length > 8) {
      reconnectHistory.removeRange(0, reconnectHistory.length - 8);
    }
  }

  void poke() => notifyListeners();

  /// Test hook: pretend the core started at [t] (grace window).
  @visibleForTesting
  void debugSetCoreStartedAt(DateTime t) => _lastCoreStartedAt = t;

  /// 307 full-chain trace into the persistent native log.
  /// Never pass secrets or node addresses.
  void _trace(String message) {
    final c = core;
    if (c is CoreExtras) unawaited((c as CoreExtras).trace(message));
  }

  Future<void> _reconcileCoreState() async {
    final c = core;
    if (c is CoreExtras) await (c as CoreExtras).refreshState();
    _syncCoreState();
  }

  bool get loggedIn => token != null;

  /// Core process running. NOT proof the node works — see [health].
  bool get connected => coreState == CoreState.running;
  bool get healthy => health == HealthState.healthy;
  bool get hasProblem => health == HealthState.problem;

  /// Active transport label for the UI ('TUN' / '系统代理'), Windows
  /// mainly; null when not connected.
  String? get transportLabel => connected ? core.transportLabel : null;
  bool get transitioning =>
      coreState == CoreState.starting || coreState == CoreState.stopping;
  RouteMode get routeMode => _routeModeOverride ?? storage.routeMode;

  /// Cached nodes are stale when we don't know their age, they are
  /// over 30 minutes old, or the last refresh failed.
  bool get nodesStale {
    if (nodes.isEmpty) return false;
    if (refreshError != null) return true;
    final at = nodesUpdatedAt;
    if (at == null) return true;
    return DateTime.now().difference(at).inMinutes >= 30;
  }

  String get nodesUpdatedLabel {
    final at = nodesUpdatedAt;
    if (at == null) return '节点更新时间未知，可能已过期';
    String two(int v) => v.toString().padLeft(2, '0');
    final now = DateTime.now();
    final sameDay =
        at.year == now.year && at.month == now.month && at.day == now.day;
    final stamp = sameDay
        ? '${two(at.hour)}:${two(at.minute)}'
        : '${at.month}月${at.day}日 ${two(at.hour)}:${two(at.minute)}';
    return '节点更新于 $stamp${nodesStale ? '（可能已过期）' : ''}';
  }

  /// Back-compat ms view of [latencyInfo].
  Map<String, int?> get latency => {
    for (final e in latencyInfo.entries) e.key: e.value.ms,
  };

  String get currentNodeLabel {
    if (selectedNode == StrategyGroup.directSelection) return '直连';
    if (selectedNode == 'auto') {
      final now = autoNow;
      if (now != null && now.isNotEmpty && usableNodeNames.contains(now)) {
        return '自动 · $now';
      }
      return '自动选择';
    }
    return selectedNode;
  }

  /// Latency of the node traffic actually uses right now.
  LatencyInfo? get currentLatency {
    if (selectedNode == StrategyGroup.directSelection) return null;
    final name = selectedNode == 'auto' ? autoNow : selectedNode;
    if (name == null) return null;
    return latencyInfo[name];
  }

  /// Groups currently in effect (server-delivered or built-in),
  /// in classification order. The UI renders this list as-is.
  List<StrategyGroup> get strategyGroups => routingRules.groups;

  /// 309: names of nodes that would actually reach the core
  /// config. A delivered node dropped by validation (bad params,
  /// unsupported transport, reserved/duplicate name) is not
  /// usable: it must not stay selectable or be restored into a
  /// selector, or selector state and DNS/QUIC rules disagree
  /// with what the UI shows.
  Set<String> get usableNodeNames => {
    for (final n in SingBoxConfig.usableNodes(nodes, routing: routingRules))
      n.name,
  };

  bool isNodeUsable(String name) =>
      nodes.isEmpty || usableNodeNames.contains(name);

  /// The choice [group] runs with: the saved choice when it still
  /// names a real member, otherwise the group's own default. A
  /// saved node name is kept while the node list is still empty
  /// (startup, before the first refresh) so it is not forgotten.
  String selectionForGroup(StrategyGroup group) {
    final chosen = groupSelections[group.name];
    if (chosen == StrategyGroup.autoSelection ||
        chosen == StrategyGroup.directSelection) {
      return chosen!;
    }
    if (chosen != null &&
        chosen.isNotEmpty &&
        (nodes.isEmpty || usableNodeNames.contains(chosen))) {
      return chosen;
    }
    return group.defaultSelection;
  }

  /// Plain-language label for a group's current choice, preferring
  /// the core's actual selector state while connected.
  String groupSelectionLabel(StrategyGroup group) {
    final actual = connected ? groupNow[group.name] : null;
    final selection = actual ?? selectionForGroup(group);
    return switch (selection) {
      StrategyGroup.autoSelection =>
        autoNow != null &&
                autoNow!.isNotEmpty &&
                usableNodeNames.contains(autoNow)
            ? '自动测速 · $autoNow'
            : '自动测速',
      StrategyGroup.directSelection => '直连',
      _ => selection,
    };
  }

  void _emitNotice(String message) {
    routingNotice = message;
    onNotice?.call(message);
    if (!_disposed) notifyListeners();
  }

  // ------------------------------------------------------------ init

  Future<void> init() async {
    try {
      await _initInner();
    } catch (e) {
      // Startup must never wedge on the splash screen (P1-13).
      loadError ??= '启动时出了点问题，请检查网络后点刷新';
      debugPrint('AppState.init failed: $e');
    } finally {
      ready = true;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _initInner() async {
    await storage.init();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isWindows) {
      WindowsPlatform.instance.installHandler();
      await WindowsPlatform.instance.setCloseToTray(storage.closeToTray);
      await core.recoverStaleState();
      autostart = await WindowsPlatform.instance.autostartEnabled();
      _updateTray();
    }
    groupSelections = storage.groupSelections;
    // The legacy selected_node key wins for 默认分流： it is what an
    // older app version (downgrade) would have updated, and every
    // change here writes both keys, so they agree in normal use.
    // This is also the migration path for pre-3.0.0 installs,
    // which have no group_selections at all.
    selectedNode = storage.selectedNode;
    nodes = await storage.cachedNodes();
    nodesUpdatedAt = storage.nodesCacheUpdatedAt;
    final owner = storage.nodesCacheOwner;
    final knownUser = storage.username;
    if (owner != null && knownUser != null && owner != knownUser) {
      // Cached nodes belong to a different account: never use them.
      nodes = [];
      nodesVerified = false;
      await storage.clearNodesCache();
    } else {
      // Same owner, or a legacy cache with no owner recorded under
      // the known username: usable, but connect still refreshes
      // first and the age is shown honestly.
      nodesVerified = nodes.isNotEmpty && knownUser != null;
    }
    routingRules = storage.cachedRoutingRules() ?? RoutingRules.defaults();
    latencyInfo = {
      for (final e in storage.latencyCache.entries)
        e.key: LatencyInfo(
          e.value.ok ? LatencyStatus.ok : LatencyStatus.timeout,
          ms: e.value.ms,
          testedAt: e.value.at > 0
              ? DateTime.fromMillisecondsSinceEpoch(e.value.at)
              : null,
        ),
    };
    coreState = core.state;
    // Subscribe first, then read the current value, so no state
    // event can be lost in between (P0-3).
    core.stateStream.listen(_onCoreState);
    _onCoreState(core.state);
    if (storage.tokenExpired) {
      authExpired = true;
      loadError = '登录已过期，请重新登录';
      await storage.clearAuthToken();
    }
    token = await storage.token();
    if (token != null) {
      await refresh(silent: true);
    }
    // Process-restart takeover / stale-core recovery before any
    // auto-connect decision.
    if (connected) {
      await _takeoverRunningCore();
    }
    // Did the last in-app update actually take? If we are still
    // older than what the installer was installing — a lower
    // version, or the same version with a lower build — say so
    // instead of silently staying on the old build. A pending
    // build of 0 (recorded before build numbers existed) can only
    // be judged by version.
    final pendingUpdate = storage.pendingUpdateVersion;
    final pendingBuild = storage.pendingUpdateBuild;
    if (pendingUpdate.isNotEmpty && appVersion.isNotEmpty) {
      await storage.setPendingUpdateVersion('');
      final byVersion = compareVersions(appVersion, pendingUpdate);
      final stillOlder =
          byVersion < 0 ||
          (byVersion == 0 && pendingBuild > 0 && pendingBuild > appBuild);
      if (stillOlder) {
        updateFailureNotice = byVersion == 0
            ? '上次那个更新没装上，现在还是 $appVersion。'
                  '可以再点一次「检查更新」，或打开 02yun.top 登录后下载安装。'
            : '上次更新到 $pendingUpdate 没装上，现在还是 $appVersion。'
                  '可以再点一次「检查更新」，或打开 02yun.top 登录后下载安装。';
      }
    }
    final resume = storage.resumeAfterUpdate;
    if (resume) await storage.setResumeAfterUpdate(false);
    if (!connected &&
        token != null &&
        nodes.isNotEmpty &&
        nodesVerified &&
        (storage.autoConnect || resume)) {
      unawaited(connect());
    }
    _nodesTimer?.cancel();
    _nodesTimer = Timer.periodic(const Duration(minutes: 30), (_) {
      if (token != null) unawaited(refresh(silent: true));
    });
  }

  /// 304: a core wedged in starting (interface-monitor deadlock on
  /// vivo PD2230) left the UI in checking forever with no way out.
  /// Starting/connecting gets 30s, checking gets 60s; on expiry the
  /// state falls to problem so the user can disconnect/reconnect.
  void _armConnectWatchdog() {
    _connectWatchdogTimer?.cancel();
    final limit = connectWatchdogLimit(
      transitioning: transitioning,
      health: health,
    );
    if (limit == null) return;
    _connectWatchdogTimer = Timer(limit, () {
      if (_disposed) return;
      // 308: wedged stopping is judged too, even though health
      // still says healthy from before the disconnect.
      if (coreState == CoreState.stopping) {
        health = HealthState.problem;
        healthMessage = '断开卡住了，请再点一次断开';
        notifyListeners();
        return;
      }
      if (health == HealthState.healthy ||
          health == HealthState.disconnected ||
          health == HealthState.problem) {
        return;
      }
      // 308: inside the 90s first-probe grace window the watchdog
      // re-arms instead of judging problem at 60s.
      if (firstProbeGraceActive(
        startedAt: _lastCoreStartedAt,
        now: DateTime.now(),
        everHealthyThisCore: _healthyGen == _coreGen,
      )) {
        _armConnectWatchdog();
        return;
      }
      if (connectWatchdogShouldFire(
        transitioning: transitioning,
        health: health,
      )) {
        health = HealthState.problem;
        healthMessage = '连接启动超时，点重新连接试试';
        notifyListeners();
      }
    });
  }

  void _onCoreState(CoreState s) {
    final was = coreState;
    coreState = s;
    if (s == was) {
      // 308: duplicate state must not reset the connect watchdog
      // or restart polling timers. Only make sure polling exists
      // for a core that was already running at init (takeover).
      if (s == CoreState.running && _trafficTimer == null) {
        _startPolling();
      }
      return;
    }
    if (s != was &&
        (s == CoreState.starting ||
            s == CoreState.stopped ||
            s == CoreState.error)) {
      // A new core lifecycle begins (or the old one ended): probes
      // still in flight belong to the previous core.
      _coreGen++;
    }
    if (s == CoreState.error) {
      health = HealthState.disconnected;
      unawaited(() async {
        lastError = await core.lastError() ?? '连接没启动起来';
        if (!_disposed) notifyListeners();
      }());
    } else if (s == CoreState.running) {
      lastError = null;
      if (was != CoreState.running) {
        _lastCoreStartedAt = DateTime.now();
        if (!_connectInProgress) _coreStartNodesSig = '';
      }
      if (health == HealthState.disconnected ||
          health == HealthState.connecting) {
        health = HealthState.checking;
        healthMessage = '正在检查节点能不能用…';
      }
      _startPolling();
      if (_clash == null && was != CoreState.running && !_connectInProgress) {
        // Core running but this process has no control handle:
        // restarted process, or an externally started core. During
        // our own connect the handle is assigned right after start
        // returns — racing takeover here caused false alarms.
        unawaited(_takeoverRunningCore());
      }
    } else if (s == CoreState.starting) {
      health = HealthState.connecting;
      healthMessage = null;
    } else if (s == CoreState.stopping) {
      // 308: health follows native state while stopping instead
      // of keeping a stale healthy/problem verdict.
      healthMessage = '正在断开…';
      speedBps = (up: 0, down: 0);
      _lastTrafficSample = null;
      _lastTrafficAt = null;
    } else if (s == CoreState.stopped) {
      health = HealthState.disconnected;
      healthMessage = null;
      clashReachable = false;
      trafficError = false;
      sessionTraffic = (up: 0, down: 0);
      selectorNow = null;
      autoNow = null;
      groupNow = {};
      // 307: keep last latency results after disconnect.
      testingLatency = false;
      speedBps = (up: 0, down: 0);
      _lastTrafficSample = null;
      transportNotice = null;
      _trafficTimer?.cancel();
      _healthTimer?.cancel();
    }
    _armConnectWatchdog();
    if (Platform.isWindows) _updateTray();
    if (!_disposed) notifyListeners();
  }

  /// The core's own state is the source of truth; the stream event
  /// can lag a microtask behind a stop/start we just performed.
  void _syncCoreState() {
    if (coreState != core.state) _onCoreState(core.state);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(onAppResumed());
    }
  }

  /// Back in the foreground: silently refresh account/nodes, and if
  /// the connection was unhealthy, re-probe (the network may have
  /// recovered while we were away — P0-2/P0-5).
  Future<void> onAppResumed() async {
    if (_disposed) return;
    // 308: first traffic sample after backgrounding must not be
    // averaged over the whole time away.
    _lastTrafficSample = null;
    _lastTrafficAt = null;
    speedBps = (up: 0, down: 0);
    // 307: reconcile with native state first — the local copy can
    // be stale after backgrounding/process restart.
    await _reconcileCoreState();
    if (storage.resumeAfterUpdate && !connected && token != null) {
      await storage.setResumeAfterUpdate(false);
      if (nodes.isNotEmpty && nodesVerified) {
        try {
          await connect();
        } catch (_) {}
        return;
      }
    }
    if (token != null) {
      await refresh(silent: true);
    }
    if (connected) {
      if (hasProblem) _autoHealAttempted = false;
      await _probeHealth();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _trafficTimer?.cancel();
    _healthTimer?.cancel();
    _nodesTimer?.cancel();
    _deferredHealTimer?.cancel();
    _connectWatchdogTimer?.cancel();
    _deferredNodeReconnectTimer?.cancel();
    _resetRecheckTimer?.cancel();
    super.dispose();
  }

  // ------------------------------------------------------ login/out

  Future<void> login(String username, String password) =>
      _authenticate(() => api.login(username.trim(), password));

  /// Register in-app (invite code + QQ email) and land logged in:
  /// /api/client/register returns the token directly, so the
  /// rest is exactly the login path.
  Future<void> register({
    required String inviteCode,
    required String qqEmail,
    required String username,
    required String password,
    String emailCode = '',
  }) => _authenticate(
    () => api.register(
      inviteCode: inviteCode,
      qqEmail: qqEmail,
      username: username,
      password: password,
      emailCode: emailCode,
    ),
  );

  /// Registration rules (mode + email-code requirement) for the
  /// register page; thin pass-through, no auth state involved.
  Future<RegisterConfig> fetchRegisterConfig() => api.fetchRegisterConfig();

  /// Mail a registration code to the QQ email; returns the resend
  /// cooldown and code lifetime in seconds.
  Future<({int cooldownSeconds, int expiresInSeconds})> sendEmailCode({
    required String qqEmail,
    required String inviteCode,
  }) => api.sendEmailCode(qqEmail: qqEmail, inviteCode: inviteCode);

  Future<void> _authenticate(Future<LoginResult> Function() attempt) async {
    // 308: mutex — double Enter / double tap must not run two
    // logins racing each other (the second finally cleared busy
    // while the first was still in flight).
    if (_authInFlight) return;
    _authInFlight = true;
    _logoutPending = false;
    busy = true;
    loadError = null;
    notifyListeners();
    try {
      final r = await attempt();
      final previousUser = storage.username;
      final sameUser = previousUser != null && previousUser == r.username;
      if (!sameUser) {
        // Account switch (P1-18): drop the previous account's nodes
        // BEFORE refreshing, and never keep its tunnel up. If the
        // refresh then fails, there are simply no nodes to misuse.
        if (connected || transitioning || _opBusy) {
          try {
            await disconnectAndWait();
          } catch (_) {}
        }
        nodes = [];
        me = null;
        latencyInfo = {};
        await storage.clearLatencyCache();
        nodesVerified = false;
        nodesUpdatedAt = null;
        groupSelections = {};
        selectedNode = 'auto';
        await storage.setSelectedNode('auto');
        await storage.setGroupSelections(groupSelections);
        await storage.clearNodesCache();
      }
      token = r.token;
      authExpired = false;
      await storage.saveToken(r.token, r.tokenExpiresAt, r.username);
      final ok = await refresh();
      if (!ok && nodes.isEmpty) {
        loadError = '登录成功，但节点没拿到，请检查网络后点刷新';
        _emitNotice(loadError!);
      }
      if (storage.resumeAfterUpdate && !connected && nodes.isNotEmpty) {
        await storage.setResumeAfterUpdate(false);
        unawaited(connect());
      }
    } on PortalException catch (e) {
      loadError = e.message;
      rethrow;
    } catch (e) {
      loadError = '$e';
      rethrow;
    } finally {
      busy = false;
      _authInFlight = false;
      notifyListeners();
    }
  }

  /// Disconnect and wait for the operation lock instead of being
  /// turned away by it. Returns true only when the core is really
  /// stopped. Used by logout and the update flow, where "probably
  /// disconnected" is not good enough (P1-2, Windows P1-2).
  Future<bool> disconnectAndWait() async {
    // Wait for any in-flight connect/reconnect to finish first.
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    while (_opBusy && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (_opBusy) {
      // Still busy after a long wait: stop the core directly rather
      // than leave a tunnel running behind the caller's back.
      try {
        await core.stop();
      } catch (_) {}
      _syncCoreState();
      return !connected && !transitioning;
    }
    _acquireOp('disconnect');
    try {
      if (connected || transitioning) {
        await _disconnectInternal();
      }
    } catch (_) {
      // Not stopped: the return value below says so truthfully.
    } finally {
      _releaseOp();
    }
    _syncCoreState();
    return !connected && !transitioning;
  }

  Future<void> logout() async {
    // P1-2: connecting holds the operation lock for a while; a
    // logout in that window used to clear the login while the
    // tunnel came up behind it, with no way to disconnect.
    // Flag it, wait for the lock, then really stop the tunnel
    // before clearing anything.
    _logoutPending = true;
    _sessionGen++;
    try {
      await disconnectAndWait();
    } finally {
      // If a connect is still stuck (e.g. consent dialog open past
      // the 90s wait), keep the flag up: clearing it here let that
      // connect finish and raise the tunnel after logout. login()
      // clears it for the next session; _sessionGen guards the
      // in-flight connect either way.
      if (!_opBusy) _logoutPending = false;
    }
    final t = token;
    token = null;
    me = null;
    nodes = [];
    latencyInfo = {};
    nodesVerified = false;
    nodesUpdatedAt = null;
    authExpired = false;
    refreshError = null;
    _clash = null;
    _clashSecret = null;
    _queuedDisconnect = false;
    await storage.clearLatencyCache();
    await storage.clearLogin();
    await core.clearPersistedConfig();
    if (t != null) unawaited(api.logout(t));
    notifyListeners();
  }

  /// 401 handling (P1-17): keep a live tunnel running, drop only the
  /// auth token, and ask the user to log in again. Re-login as the
  /// same account restores control without a reconnect unless the
  /// nodes changed meanwhile.
  Future<void> markAuthExpired() async {
    if (authExpired && token == null) return;
    token = null;
    authExpired = true;
    loadError = connected ? '登录已过期，连接先保留，请重新登录' : '登录已过期，请重新登录';
    await storage.clearAuthToken();
    _emitNotice(loadError!);
    notifyListeners();
  }

  // --------------------------------------------------------- refresh

  /// Refresh account info and nodes. The two halves apply
  /// independently (P1-13): one failing never discards the other.
  /// Overlapping refreshes are generation-guarded so a slow older
  /// response can never overwrite a newer one. Failures are always
  /// visible via [refreshError]; [silent] only suppresses the
  /// snackbar. Returns true when the node list was refreshed.
  Future<bool> refresh({
    bool silent = false,
    Duration timeout = const Duration(seconds: 20),
    bool allowReconnect = true,
  }) async {
    final t = token;
    if (t == null) return false;
    final gen = ++_refreshGen;
    refreshing = true;
    notifyListeners();
    var configOk = false;
    var meOk = false;
    var authFailed = false;
    String? meError;
    String? configError;
    MeInfo? newMe;
    List<PortalNode>? newNodes;

    Future<void> fetchMe() async {
      try {
        newMe = await api.me(t, timeout: timeout);
        meOk = true;
      } on PortalException catch (e) {
        if (e.isAuth) {
          authFailed = true;
        } else {
          meError = e.message;
        }
      } catch (_) {
        meError = '账号信息更新失败';
      }
    }

    Future<void> fetchConfig() async {
      try {
        newNodes = await api.config(t, timeout: timeout);
        configOk = true;
      } on PortalException catch (e) {
        if (e.isAuth) {
          authFailed = true;
        } else {
          configError = e.message;
        }
      } catch (_) {
        configError = '节点更新失败';
      }
    }

    await Future.wait([fetchMe(), fetchConfig()]);
    if (gen != _refreshGen) return configOk; // superseded; discard
    refreshing = false;

    if (authFailed) {
      await markAuthExpired();
      notifyListeners();
      return false;
    }

    RoutingRules? incomingRules;
    if (meOk && newMe != null) {
      me = newMe;
      incomingRules = newMe!.clientConfig.routing;
    }

    var changed = false;
    if (configOk) _lastRefreshOkAt = DateTime.now();
    if (configOk && newNodes != null) {
      changed = nodesChanged(nodes, newNodes!);
      nodes = newNodes!;
      // 308: drop latency entries for nodes that no longer exist
      // so the persisted cache cannot grow stale entries forever.
      final liveNames = nodes.map((n) => n.name).toSet();
      if (latencyInfo.keys.any((k) => !liveNames.contains(k))) {
        latencyInfo = {
          for (final e in latencyInfo.entries)
            if (liveNames.contains(e.key)) e.key: e.value,
        };
        unawaited(_saveLatencyCache());
      }
      nodesVerified = true;
      nodesUpdatedAt = DateTime.now();
      // A group choice naming a node that no longer exists falls
      // back to that group's default instead of pointing at a
      // missing outbound.
      var selectionsPruned = false;
      final usable = usableNodeNames;
      for (final entry in groupSelections.entries.toList()) {
        final choice = entry.value;
        // 309: a choice naming a dropped (unusable) node prunes
        // the same as a missing one, so saved selection, selector
        // default and DNS/QUIC rules all fall back together.
        if (choice != StrategyGroup.autoSelection &&
            choice != StrategyGroup.directSelection &&
            !usable.contains(choice)) {
          groupSelections.remove(entry.key);
          selectionsPruned = true;
        }
      }
      if (selectionsPruned) {
        if (!groupSelections.containsKey(StrategyGroup.defaultGroupName)) {
          selectedNode = StrategyGroup.autoSelection;
        }
        await storage.setSelectedNode(selectedNode);
        await storage.setGroupSelections(groupSelections);
      }
      if (nodes.isEmpty) {
        await storage.clearNodesCache();
        loadError = '暂时没有可用节点，请稍后再试';
        if (connected) {
          _emitNotice('节点已被下线，连接已断开');
          try {
            await disconnect();
          } catch (_) {}
        }
      } else {
        await storage.cacheNodes(
          nodes,
          owner: me?.username ?? storage.username,
          at: nodesUpdatedAt,
        );
        if (loadError != null && !authExpired) loadError = null;
      }
    }

    // Compose the visible error state.
    if (!configOk && nodes.isNotEmpty) {
      refreshError = '节点更新失败，正在用上次的节点（$nodesUpdatedLabel）。${configError ?? ''}';
    } else if (!configOk) {
      refreshError = '节点更新失败：${configError ?? '请检查网络'}';
    } else if (!meOk) {
      refreshError = '节点已更新，账号信息更新失败：${meError ?? ''}';
    } else {
      refreshError = null;
    }
    if (refreshError != null && !silent) {
      _emitNotice(refreshError!);
    }
    notifyListeners();

    // Apply routing rules and/or node changes to a live tunnel,
    // reconnecting at most once for both.
    if (connected && changed && allowReconnect) {
      if (incomingRules != null &&
          routingRules.shouldApplyUpdate(incomingRules)) {
        routingRules = incomingRules;
        await storage.saveRoutingRules(incomingRules);
      }
      // Cooldown: a node-change reconnect right after the last
      // (re)connect is merged into one deferred reconnect instead
      // of restarting the core again seconds later.
      final lastAuto = _lastAutoReconnectAt;
      if (!_opBusy &&
          lastAuto != null &&
          DateTime.now().difference(lastAuto) < const Duration(seconds: 30)) {
        _emitNotice('节点有更新，稍后会自动重新连接一次');
        _deferredNodeReconnectTimer?.cancel();
        _deferredNodeReconnectTimer = Timer(const Duration(seconds: 30), () {
          if (_disposed || !connected || _opBusy || token == null) return;
          _acquireOp('op');
          unawaited(() async {
            try {
              _lastAutoReconnectAt = DateTime.now();
              await _reconnectInternal(reason: '节点有更新（延后）');
            } catch (_) {
              health = HealthState.problem;
              healthMessage = '节点更新后自动重连失败，请点重新连接';
              _emitNotice('节点更新后自动重连失败，请点重新连接');
            } finally {
              _releaseOp();
            }
          }());
        });
      } else if (_opBusy) {
        _emitNotice('正在处理上一次操作，节点更新将在下次连接时生效');
      } else {
        _emitNotice('节点有更新，正在自动重连');
        _acquireOp('op');
        try {
          await _reconnectInternal(reason: '节点有更新');
        } catch (_) {
          health = HealthState.problem;
          healthMessage = '节点更新后自动重连失败，请点重新连接';
          _emitNotice('节点更新后自动重连失败，请点重新连接');
        } finally {
          _releaseOp();
        }
      }
    } else if (incomingRules != null) {
      await _applyIncomingRoutingRules(
        incomingRules,
        allowReconnect: allowReconnect,
      );
    }
    notifyListeners();
    return configOk;
  }

  // --------------------------------------------------------- connect

  Future<void> connect() async {
    if (_opBusy) {
      _emitNotice('正在处理上一次操作，请稍等');
      return;
    }
    _acquireOp('op');
    try {
      _autoHealAttempted = false;
      await _connectInternal(refreshFirst: true);
    } finally {
      _releaseOp();
    }
  }

  /// 308: honor a queued disconnect only when it was queued
  /// against the operation that just released the lock, in the
  /// same login session, and there is still something to stop.
  /// Anything else is stale and dropped, never fired late.
  Future<void> _drainQueuedDisconnect() async {
    if (!_queuedDisconnect || _opBusy) return;
    final opId = _queuedDisconnectOpId;
    final sessionGen = _queuedDisconnectSessionGen;
    _queuedDisconnect = false;
    _queuedDisconnectOpId = -1;
    if (opId != _opId || sessionGen != _sessionGen || _logoutPending) {
      _trace('queued disconnect expired (stale), dropped');
      return;
    }
    _syncCoreState();
    if (!connected && !transitioning) {
      _trace('queued disconnect dropped (already stopped)');
      return;
    }
    _trace('queued disconnect honored');
    await disconnect();
  }

  /// Connect assuming the operation lock is held (or during init).
  /// Refreshes nodes first with a short timeout (P0-2); on failure
  /// it says so plainly and only then falls back to verified cached
  /// nodes of the same account.
  Future<void> _connectInternal({
    required bool refreshFirst,
    bool healInline = true,
  }) async {
    _syncCoreState();
    if (transitioning || connected) return;
    _connectInProgress = true;
    try {
      await _connectInternalInner(
        refreshFirst: refreshFirst,
        healInline: healInline,
      );
    } finally {
      _connectInProgress = false;
    }
  }

  Future<void> _connectInternalInner({
    required bool refreshFirst,
    bool healInline = true,
  }) async {
    final sessionGen = _sessionGen;
    bool sessionStale() => sessionGen != _sessionGen || _logoutPending;
    lastError = null;
    final freshRefresh =
        _lastRefreshOkAt != null &&
        DateTime.now().difference(_lastRefreshOkAt!) <
            const Duration(seconds: 60) &&
        nodes.isNotEmpty &&
        nodesVerified;
    if (refreshFirst && token != null && !freshRefresh) {
      _trace('connect refresh start');
      final ok = await refresh(
        timeout: const Duration(seconds: 6),
        allowReconnect: false,
      );
      _trace('connect refresh done ok=$ok');
      if (!ok && nodes.isNotEmpty && nodesVerified) {
        _emitNotice('没连上 02 云网站，先用上次的节点连接');
      }
    } else if (freshRefresh) {
      _trace('connect refresh skipped (fresh)');
    }
    if (sessionStale()) {
      throw CoreException('正在退出登录，已取消连接');
    }
    if (authExpired || token == null) {
      throw CoreException('登录已过期，请先重新登录');
    }
    if (nodes.isEmpty) {
      throw CoreException(loadError ?? '暂无可用节点，请点刷新试试');
    }
    if (!nodesVerified) {
      throw CoreException('还没拿到这个账号的节点，请检查网络后点刷新');
    }
    notifyListeners();
    _trace('prepare start');
    final granted = await core.prepare();
    _trace('prepare result granted=$granted');
    if (!granted) throw CoreException('需要允许 VPN 权限才能连接');
    if (sessionStale()) {
      throw CoreException('正在退出登录，已取消连接');
    }
    _clashSecret = ClashApi.newSecret();
    // Persist before starting so a restarted process can take over
    // this exact core later (P0-3). Failure to persist only loses
    // takeover, never blocks connecting.
    await storage.saveClashSecret(_clashSecret!);
    var ruleSetDir = await core.ruleSetDir();
    final logPath = await core.logFilePath();
    if (ruleSetDir == null && routeMode == RouteMode.rule) {
      // Visible, not silent (P1-4): rule mode without the CN
      // rule-sets sends domestic traffic through the node too.
      _emitNotice('连接规则文件没准备好，这次国内网站也会走节点，可能会慢一点');
    }
    health = HealthState.connecting;
    healthMessage = null;
    notifyListeners();

    final droppedNodes = <String>[];
    // Pin the signature of the nodes the config was actually built
    // from, captured inside the build callback: core.start can
    // take tens of seconds (UAC), and a refresh landing meanwhile
    // must not make the tunnel look like it runs the new nodes.
    var builtNodesSig = '';
    Future<void> startOnce(String? dir) => core.start((plan) {
      builtNodesSig = nodesSignature(nodes);
      return SingBoxConfig.buildJson(
        nodes: nodes,
        mode: routeMode,
        clashSecret: _clashSecret!,
        ruleSetDir: dir,
        logPath: logPath,
        includePackages: storage.perAppPackages,
        inbound: plan.inbound,
        mixedPort: plan.mixedPort,
        clashPort: plan.clashPort,
        routing: routingRules,
        groupSelections: groupSelections,
        onNodeDropped: (name, reason) {
          if (!droppedNodes.contains(name)) droppedNodes.add(name);
        },
        // 309: unsupported parameters are logged by name, never
        // silently ignored (trace lands in the log export).
        onNodeWarning: (name, warning) {
          _trace('node "$name": $warning');
        },
      );
    }, clashSecret: _clashSecret!);

    try {
      try {
        await startOnce(ruleSetDir);
      } on CoreException catch (e) {
        if (ruleSetDir == null ||
            routeMode != RouteMode.rule ||
            e.kind != CoreErrorKind.ruleSetInvalid) {
          rethrow;
        }
        // Rule-set self-heal (P1-4): a corrupt .srs makes the core
        // refuse the whole config. Retry once without rule-sets
        // and say so, instead of failing every connect forever.
        // Only when the error actually points at the rule-set files
        // (v2.0.8): a UAC decline or other start failure must not be
        // misreported as a corrupt rule file or retried.
        _emitNotice('连接规则文件可能损坏，已先不用它重新连接，国内网站可能会慢一点');
        ruleSetDir = null;
        _syncCoreState();
        if (connected || transitioning) {
          await core.stop();
          _syncCoreState();
        }
        if (sessionStale()) {
          throw CoreException('正在退出登录，已取消连接');
        }
        await startOnce(null);
      }
      if (droppedNodes.isNotEmpty) {
        _emitNotice('节点「${droppedNodes.join('、')}」设置有问题，已跳过，其余节点照常连接');
      }
      _appliedRoutingRules = routingRules;
      _clash = _clashFactory(_clashSecret!, core.clashPort);
      _takeoverAttempted = false;
      _lastCoreStartedAt = DateTime.now();
      _coreStartNodesSig = builtNodesSig;
      // Windows UAC-declined fallback must never be silent.
      final c = core;
      if (c is WindowsCore && c.fellBackToSystemProxy) {
        transportNotice =
            '现在用的是系统代理方式（刚才授权时点了「否」），'
            '有些应用可能不走 02 云。断开后重新连接、授权时点「是」，就能恢复全部应用都走。';
        _emitNotice('已改用系统代理方式连接，有些应用可能不走 02 云');
      } else {
        transportNotice = null;
      }
    } on CoreException catch (e) {
      lastError = e.message;
      health = HealthState.disconnected;
      _clash = null;
      _clashSecret = null;
      await storage.clearClashSecret();
      notifyListeners();
      rethrow;
    }
    if (sessionStale()) {
      // Logout arrived while connecting: do not leave the tunnel up.
      try {
        await _disconnectInternal();
      } catch (_) {
        // Still stopping; logout's disconnectAndWait keeps at it.
      }
      throw CoreException('正在退出登录，已断开连接');
    }
    health = HealthState.checking;
    healthMessage = '正在检查节点能不能用…';
    _armConnectWatchdog();
    notifyListeners();
    await _applySelectionAndProbe(healInline: healInline);
  }

  /// Wait for the core to answer, apply the remembered group
  /// selections, then probe. The core can take a few seconds to
  /// come up on a slow device; judging failure before it is up
  /// caused false 连接异常 + needless auto-reconnects, so wait up
  /// to ~10s and even then stay in checking — the periodic health
  /// check makes the final call with confirmation, not this first
  /// look.
  ///
  /// Selections are re-applied through the Clash API even though
  /// the generated config already carries them as selector
  /// defaults: the core's cache file can restore a previous
  /// session's selector state over the config default, and a
  /// choice changed while disconnected must win.
  Future<void> _applySelectionAndProbe({bool healInline = false}) async {
    var ready = false;
    for (var i = 0; i < 20; i++) {
      if (_clash != null && await _clash!.ping()) {
        ready = true;
        break;
      }
      if (!connected && !transitioning) return;
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    clashReachable = ready;
    _trace('clash api ready=$ready');
    if (!ready) {
      if (!connected && !transitioning) return;
      health = HealthState.checking;
      healthMessage = '连接启动有点慢，正在继续检查…';
      notifyListeners();
      return;
    }
    var applyFailed = false;
    for (final group in routingRules.groups) {
      try {
        await _clash!.select(selectionForGroup(group), tag: group.tag);
      } catch (_) {
        applyFailed = true;
      }
    }
    if (applyFailed) {
      _emitNotice('恢复上次的策略组选择失败，先用默认选择');
    }
    await _probeHealth(healInline: healInline);
  }

  Future<void> disconnect() async {
    _syncCoreState();
    if (coreState == CoreState.stopping || _opKind == 'disconnect') {
      // 308: already stopping — queueing another disconnect here
      // left a stale queue that fired after the next connect.
      _emitNotice('正在断开，请稍等');
      return;
    }
    if (_opBusy) {
      // 307: queue it, never swallow a disconnect.
      _queueDisconnect();
      _trace('disconnect queued (op busy)');
      _emitNotice('正在处理上一次操作，完成后会自动断开');
      return;
    }
    _acquireOp('disconnect');
    try {
      await _disconnectInternal();
    } on CoreException catch (e) {
      // 308: stop did not finish — health already reflects the
      // native state; say so instead of pretending disconnected.
      _emitNotice(e.message);
    } finally {
      _releaseOp();
    }
  }

  /// Throws [CoreException] when the core did not actually stop
  /// (308): callers must not proceed as if disconnected, the
  /// Clash secret is kept so the still-running core stays
  /// controllable, and health follows the native state.
  Future<void> _disconnectInternal() async {
    // Note: does not reset _autoHealAttempted — reconnect paths go
    // through here and must not re-arm auto-healing in a loop.
    _trace('disconnect start');
    try {
      await core.stop();
    } catch (_) {
      // Fall through to the native-state truth check below.
    }
    await _reconcileCoreState();
    _trace('disconnect done coreState=$coreState');
    if (connected || transitioning) {
      health = HealthState.problem;
      healthMessage = coreState == CoreState.stopping
          ? '正在断开，还没停干净，请稍等再试'
          : '断开没完成，连接还在，请再点一次断开';
      trafficError = true;
      notifyListeners();
      throw CoreException(healthMessage!);
    }
    _clash = null;
    _clashSecret = null;
    await storage.clearClashSecret();
    health = HealthState.disconnected;
    healthMessage = null;
    clashReachable = false;
    trafficError = false;
    // 307: latency results persist across disconnect.
    speedBps = (up: 0, down: 0);
    _lastTrafficSample = null;
    selectorNow = null;
    autoNow = null;
    groupNow = {};
    notifyListeners();
  }

  Future<void> toggle() async {
    await _reconcileCoreState();
    if (hasProblem && transitioning && !_opBusy) {
      // Start-timeout escape hatch (304): never trap the user in a
      // wedged starting state with no way to disconnect.
      await disconnect();
      return;
    }
    if (transitioning || _opBusy) {
      if (coreState == CoreState.stopping) {
        _emitNotice('正在断开，请稍等');
      } else {
        // Connecting/starting: queue a disconnect (307).
        _queueDisconnect();
        _trace('toggle during connect: disconnect queued');
        _emitNotice('连接完成后会自动断开');
      }
      return;
    }
    if (connected) {
      await disconnect();
    } else {
      await connect();
    }
  }

  /// One-tap recovery from the problem state (also used by UI).
  Future<void> reconnect() async {
    if (_opBusy) {
      _emitNotice('正在处理上一次操作，请稍等');
      return;
    }
    _acquireOp('op');
    try {
      _autoHealAttempted = true;
      await _reconnectInternal(reason: '手动重新连接', healInline: false);
    } finally {
      _releaseOp();
    }
  }

  /// 310: reset the subscription from inside the app. The website
  /// rotates the subscription link and the node credentials, so
  /// configs already imported on other devices stop working; this
  /// device pulls the new nodes right away and, when connected,
  /// reconnects with the new credentials. A failed reset keeps
  /// the old nodes untouched. Returns true when the reset is done
  /// (even if the automatic reconnect still needs a manual tap).
  Future<bool> resetSubscription() async {
    final t = token;
    if (t == null) {
      _emitNotice('请先登录再重置订阅');
      return false;
    }
    if (_opBusy) {
      _emitNotice('正在处理上一次操作，请稍等');
      return false;
    }
    _syncCoreState();
    if (transitioning) {
      // A wedged start/stop holds no op lock; resetting now would
      // leave that tunnel on dead credentials with nobody to
      // reconnect it.
      _emitNotice('正在连接或断开，请稍等再重置订阅');
      return false;
    }
    _acquireOp('reset-subscription');
    resettingSubscription = true;
    // A deferred node-change reconnect must not fire on top of
    // the reset reconnect.
    _deferredNodeReconnectTimer?.cancel();
    notifyListeners();

    // Pull the node list and prove the credentials actually
    // changed. A concurrent refresh can supersede ours and make
    // refresh() report success without applying anything, so
    // "refresh ok" alone never counts as "new nodes pulled".
    Future<({bool changed, bool refreshOk})> pullNewNodes(
      List<PortalNode> before,
    ) async {
      var refreshOk = false;
      for (var attempt = 0; attempt < 2; attempt++) {
        // refresh() can report success while superseded (nothing
        // applied). Only a moved _lastRefreshOkAt proves this pull
        // actually landed fresh server data.
        final stampBefore = _lastRefreshOkAt;
        final ok = await refresh(silent: true, allowReconnect: false);
        // OR-accumulate: one landed pull already proves the state
        // at that moment; a later failed attempt must not downgrade
        // the conclusion.
        refreshOk = refreshOk || (ok && _lastRefreshOkAt != stampBefore);
        if (nodesChanged(before, nodes)) {
          return (changed: true, refreshOk: refreshOk);
        }
      }
      return (changed: nodesChanged(before, nodes), refreshOk: refreshOk);
    }

    Future<void> invalidateNodeFreshness() async {
      // The cached nodes may be dead; force the next connect to
      // refresh instead of trusting them as fresh — in memory and
      // on disk, so an app restart cannot resurrect them.
      _lastRefreshOkAt = null;
      nodesVerified = false;
      await storage.clearNodesCache();
    }

    // Set once rotation is confirmed (or proven by changed nodes):
    // an unexpected error after that point must still stop a tunnel
    // running on dead credentials instead of only showing a notice.
    var rotationConfirmed = false;
    var wasConnected = false;
    try {
      wasConnected = connected;
      // Fresh baseline first: "nodes changed" only proves THIS
      // reset rotated if the snapshot was current. A stale local
      // list (rotated on another device, node dropped) would make
      // an ambiguous 409/timeout look like a proven rotation.
      final preBaseline = List<PortalNode>.of(nodes);
      final baselineStamp = _lastRefreshOkAt;
      final baselineOk = await refresh(
        silent: true,
        allowReconnect: false,
        timeout: const Duration(seconds: 8),
      );
      final baselineLanded = baselineOk && _lastRefreshOkAt != baselineStamp;
      bool disconnectQueued() =>
          _queuedDisconnect &&
          _queuedDisconnectOpId == _opId &&
          _queuedDisconnectSessionGen == _sessionGen;
      // Baseline absorbed a prior rotation and the tunnel is not
      // (yet) on the fresh nodes. Kept separate from wasConnected:
      // overwriting wasConnected with the post-failure state lost
      // the reconnect intent and every later branch then claimed
      // success over a dead/disconnected tunnel.
      var baselineReconnectFailed = false;
      Future<bool> retryBaselineReconnect() async {
        try {
          await _reconnectInternal(reason: '节点已更新，用新节点重连', healInline: false);
          baselineReconnectFailed = false;
          return true;
        } catch (_) {
          return false;
        }
      }

      if (wasConnected && nodesChanged(preBaseline, nodes)) {
        // The baseline absorbed a rotation done elsewhere: the
        // tunnel still runs dead credentials. Reconnect onto the
        // fresh nodes BEFORE resetting, or every later branch
        // (deduped/ambiguous/definite-failure) would wrongly
        // conclude "unchanged, old config still works". A queued
        // disconnect wins: never resurrect a tunnel (or pop UAC)
        // the user just asked to stop.
        _trace('reset subscription baseline absorbed prior rotation');
        if (!disconnectQueued()) {
          baselineReconnectFailed = !(await retryBaselineReconnect());
        }
      }
      final before = List<PortalNode>.of(nodes);
      var nodesPulled = false;
      var deduped = false;
      var ambiguousUncertain = false;
      _trace('reset subscription start connected=$wasConnected');
      try {
        deduped = await api.resetSubscription(t);
        if (!deduped) rotationConfirmed = true;
        // This reset's outcome supersedes any pending recheck from
        // an earlier ambiguous attempt. (Definite failure below
        // deliberately keeps it: that earlier rotation may still
        // land, and the recheck is the only safety net.)
        _resetRecheckTimer?.cancel();
      } on PortalException catch (e) {
        if (e.isAuth) {
          _resetRecheckTimer?.cancel();
          await markAuthExpired();
          return false;
        }
        if (e.status == null || e.status! >= 500 || e.status == 409) {
          // Ambiguous: the rotation may already have happened and
          // only the answer was lost. Changed credentials prove
          // it did; unchanged proves nothing either way.
          final pull = await pullNewNodes(before);
          if (!pull.changed) {
            _trace('reset subscription ambiguous, nodes unchanged');
            if (pull.refreshOk && !authExpired) {
              // Refresh landed and credentials are unchanged: the
              // rotation has not happened yet (e.g. another reset
              // held the lock). It could still land seconds later
              // (409 = someone else's reset in flight), so keep the
              // working tunnel for now but re-check shortly and
              // reconnect if the credentials do change.
              _scheduleResetRecheck(before);
              if (baselineReconnectFailed && !disconnectQueued()) {
                final ok = await retryBaselineReconnect();
                _emitNotice(
                  !ok
                      ? '重置可能没执行，节点已经更新过，自动重连没成功，请点连接。'
                      : hasProblem
                      ? '重置可能没执行，已用最新节点重新连接，但节点暂时测不通，请稍等或换个节点。'
                      : '重置可能没执行，已用最新节点重新连接。请稍后再试。',
                );
              } else {
                _emitNotice('重置可能没执行，旧配置暂时还能用。请稍后再试；如果之后连不上，回首页点刷新再重新连接。');
              }
            } else {
              await invalidateNodeFreshness();
              _emitNotice(
                authExpired
                    ? '登录已过期，请重新登录后再确认节点。旧配置可能已经失效。'
                    : '重置结果不确定，旧配置可能已经失效。请回首页点刷新确认节点，连接不上就重新连接。',
              );
            }
            return false;
          }
          _trace('reset subscription ambiguous, new nodes pulled');
          nodesPulled = true;
          rotationConfirmed = true;
          _resetRecheckTimer?.cancel();
          if (!baselineLanded) {
            // Baseline never landed, so "changed" may be a prior
            // rotation, not this reset — which may still land
            // later. Reconnect with the pulled nodes now, and let
            // the recheck catch a second change.
            ambiguousUncertain = true;
            _scheduleResetRecheck(List<PortalNode>.of(nodes));
          }
        } else {
          _trace('reset subscription failed status=${e.status}');
          if (baselineReconnectFailed && !disconnectQueued()) {
            final ok = await retryBaselineReconnect();
            _emitNotice(
              !ok
                  ? '重置失败：${e.message}。节点已经更新过，自动重连没成功，请点连接。'
                  : hasProblem
                  ? '重置失败：${e.message}。已用新节点重新连接，但节点暂时测不通，请稍等或换个节点。'
                  : '重置失败：${e.message}。节点已经更新过，已用新节点重新连接。',
            );
          } else {
            _emitNotice(
              e.status == 400
                  ? '重置失败：${e.message}。'
                  : '重置失败：${e.message}。旧配置还能用。',
            );
          }
          return false;
        }
      }
      // Reset done server-side: old credentials are dead. Pull the
      // new nodes before doing anything else, and verify they
      // really are the new ones.
      final pull = nodesPulled
          ? (changed: true, refreshOk: true)
          : await pullNewNodes(before);
      if (deduped && !pull.changed) {
        // Server deduped: this account was reset seconds ago and
        // nothing rotated again. Unchanged nodes here mean "already
        // latest" when the pull landed — never disconnect a working
        // tunnel over it. If the pull did not land we cannot tell
        // whether our nodes predate that rotation, so force a
        // refresh before the next connect but keep the tunnel.
        _trace('reset subscription deduped, nodes unchanged');
        if (baselineReconnectFailed && !disconnectQueued()) {
          // Nodes are latest but the tunnel never made it onto
          // them (baseline reconnect failed): retry now instead
          // of claiming everything is fine.
          final ok = await retryBaselineReconnect();
          _emitNotice(
            !ok
                ? '刚刚已经重置过，节点已是最新，但自动重连没成功，请点连接。其他设备要重新导入。'
                : hasProblem
                ? '刚刚已经重置过，已用最新节点重新连接，但节点暂时测不通，请稍等或换个节点。其他设备要重新导入。'
                : '刚刚已经重置过，已用最新节点重新连接。其他设备要重新导入。',
          );
        } else if (pull.refreshOk && !authExpired) {
          _emitNotice('刚刚已经重置过，当前配置就是最新的。其他设备要重新导入。');
        } else {
          try {
            await invalidateNodeFreshness();
          } catch (_) {}
          _emitNotice(
            authExpired
                ? '刚刚已经重置过，但登录已过期。请重新登录拉新节点。其他设备要重新导入。'
                : '刚刚已经重置过，但新节点没确认下来。请回首页点刷新确认节点。其他设备要重新导入。',
          );
        }
        return true;
      }
      if (!pull.changed) {
        _trace('reset subscription done, new nodes not pulled');
        if (wasConnected) {
          // The running tunnel uses dead credentials; stop it
          // instead of leaving a black hole that looks connected.
          // Stop first: invalidate must not block the disconnect.
          try {
            await _disconnectInternal();
          } catch (_) {}
        }
        try {
          await invalidateNodeFreshness();
        } catch (_) {}
        final reason = refreshError ?? '';
        _emitNotice(
          authExpired
              ? '已重置，但登录已过期。请重新登录拉新节点。其他设备要重新导入。'
              : reason.contains('到期')
              ? '已重置，但账号已到期，请联系管理员延期。其他设备要重新导入。'
              : reason.contains('停用')
              ? '已重置，但账号已停用，请联系管理员。其他设备要重新导入。'
              : reason.contains('流量')
              ? '已重置，但本月流量已用完。其他设备要重新导入。'
              : '已重置，但新节点没拉下来。请检查网络，回首页点刷新后再连接。其他设备要重新导入。',
        );
        return true;
      }
      if (nodes.isEmpty) {
        _emitNotice('已重置，但暂时没有可用节点。其他设备要重新导入。');
        return true;
      }
      final disconnectQueuedForThisOp =
          _queuedDisconnect &&
          _queuedDisconnectOpId == _opId &&
          _queuedDisconnectSessionGen == _sessionGen;
      if (wasConnected && !disconnectQueuedForThisOp) {
        try {
          await _reconnectInternal(reason: '重置订阅后用新节点重连', healInline: false);
          _emitNotice(
            ambiguousUncertain
                ? '重置结果不确定，已用最新节点重新连接。如果之后连不上，回首页点刷新再重新连接。'
                : hasProblem
                ? '已重置订阅并重新连接，但节点暂时测不通，请稍等或换个节点。其他设备要重新导入。'
                : '已重置订阅，并用新节点重新连接。其他设备要重新导入。',
          );
        } catch (_) {
          _emitNotice('已重置订阅并拉到新节点，自动重连没成功，请点连接。其他设备要重新导入。');
        }
      } else {
        // Not connected, or the user queued a disconnect during
        // the reset: do not reconnect just to be disconnected.
        _emitNotice(
          ambiguousUncertain
              ? '重置结果不确定，新节点已拉好。如果之后连不上，回首页点刷新再重新连接。'
              : disconnectQueuedForThisOp
              ? '已重置订阅，新节点已拉好，马上按你的操作断开。其他设备要重新导入。'
              : '已重置订阅，新节点已拉好。其他设备要重新导入。',
        );
      }
      _trace('reset subscription done');
      return true;
    } catch (_) {
      _trace('reset subscription unexpected error');
      if (rotationConfirmed) {
        // Rotation already happened: do not leave a tunnel on dead
        // credentials or stale nodes marked verified.
        if (wasConnected) {
          try {
            await _disconnectInternal();
          } catch (_) {}
        }
        try {
          _lastRefreshOkAt = null;
          nodesVerified = false;
          await storage.clearNodesCache();
        } catch (_) {}
        _emitNotice('已重置，但处理时出了点问题，旧配置已经失效。请回首页点刷新拉新节点再连接。其他设备要重新导入。');
      } else {
        _emitNotice('重置时出了点问题，请回首页点刷新确认节点。');
      }
      return false;
    } finally {
      resettingSubscription = false;
      _releaseOp();
    }
  }

  /// After an ambiguous reset that looked unexecuted: the rotation
  /// may still land seconds later (409 = another reset in flight).
  /// Re-check once; if credentials changed under a live tunnel,
  /// reconnect with the new ones instead of black-holing.
  void _scheduleResetRecheck(List<PortalNode> before, [int attempt = 0]) {
    _resetRecheckTimer?.cancel();
    final gen = _sessionGen;
    // _sessionGen only moves on logout; an auth-expired re-login as
    // another account keeps it. Pin the account too, or the old
    // account's nodes always read as "changed".
    final account = storage.username;
    bool stale() =>
        _disposed ||
        token == null ||
        gen != _sessionGen ||
        storage.username != account;
    _resetRecheckTimer = Timer(const Duration(seconds: 35), () async {
      if (stale()) return;
      if (_opBusy || transitioning) {
        if (attempt < 3) _scheduleResetRecheck(before, attempt + 1);
        return;
      }
      final stampBefore = _lastRefreshOkAt;
      final ok = await refresh(silent: true, allowReconnect: false);
      if (stale()) return;
      if (!ok || _lastRefreshOkAt == stampBefore) {
        // Refresh failed or was superseded (nothing applied): the
        // safety net must not vanish on one network hiccup.
        if (attempt < 3) _scheduleResetRecheck(before, attempt + 1);
        return;
      }
      if (!nodesChanged(before, nodes)) return;
      _trace('reset recheck: credentials changed after ambiguous reset');
      if (nodes.isEmpty) {
        _emitNotice('订阅已重置，但暂时没有可用节点。其他设备要重新导入。');
        return;
      }
      if (!connected) {
        _emitNotice('订阅已重置，新节点已拉好。其他设备要重新导入。');
        return;
      }
      if (!hasProblem &&
          _coreStartNodesSig.isNotEmpty &&
          _coreStartNodesSig == nodesSignature(nodes)) {
        // Tunnel provably runs the current nodes (someone already
        // reconnected after the rotation). Leave it alone —
        // reconnecting again would re-prompt UAC on Windows. A
        // mere core restart proves nothing: it may have restarted
        // on the old credentials.
        _trace('reset recheck: tunnel already on new nodes, skip');
        return;
      }
      if (!_acquireOp('reset-recheck')) {
        // A user operation took the lock during our refresh; never
        // reconnect concurrently or release someone else's lock.
        if (attempt < 3) _scheduleResetRecheck(before, attempt + 1);
        return;
      }
      try {
        await _reconnectInternal(reason: '重置订阅后用新节点重连', healInline: false);
        final disconnectQueued =
            _queuedDisconnect &&
            _queuedDisconnectOpId == _opId &&
            _queuedDisconnectSessionGen == _sessionGen;
        _emitNotice(
          disconnectQueued
              ? '订阅已重置，新节点已拉好，马上按你的操作断开。其他设备要重新导入。'
              : hasProblem
              ? '订阅已重置并重新连接，但节点暂时测不通，请稍等或换个节点。其他设备要重新导入。'
              : '订阅已重置，并用新节点重新连接。其他设备要重新导入。',
        );
      } catch (_) {
        _emitNotice('订阅已重置并拉到新节点，自动重连没成功，请点连接。其他设备要重新导入。');
      } finally {
        _releaseOp();
      }
    });
  }

  /// Disconnect + connect assuming the lock is held. Throws when
  /// the new connection did not actually come up, so callers doing
  /// rollback (routing rules, mode switch) can tell the truth.
  Future<void> _reconnectInternal({
    required String reason,
    bool healInline = true,
  }) async {
    _recordReconnect(reason);
    // Automatic reconnects on Windows TUN pop a UAC prompt out of
    // nowhere; warn first so it is not a surprise (Windows P1-3).
    if (Platform.isWindows &&
        connected &&
        transportLabel == 'TUN' &&
        reason != '手动重新连接') {
      _emitNotice('需要重新连接，马上会弹出 Windows 授权窗口，请点「是」');
    }
    if (connected && !hasProblem && !nodesVerified && token != null) {
      // Healthy tunnel but unverified nodes: confirm fresh nodes
      // BEFORE disconnecting, or a failed refresh sacrifices a
      // working connection for nothing. (Problem state skips this:
      // the tunnel is likely dead already, heal as before.)
      await refresh(silent: true, allowReconnect: false);
      if (!nodesVerified) {
        throw CoreException('节点还没确认好，先保持当前连接，请稍后再试');
      }
    }
    await _disconnectInternal();
    // 308: only proceed once really stopped — connecting over a
    // half-stopped core raced the VpnService and faked state.
    if (coreState != CoreState.stopped && coreState != CoreState.error) {
      await core.stateStream
          .firstWhere((s) => s == CoreState.stopped || s == CoreState.error)
          .timeout(const Duration(seconds: 10), onTimeout: () => coreState);
      _syncCoreState();
      if (connected || transitioning) {
        health = HealthState.problem;
        healthMessage = '上一个连接还没停干净，请先点断开再重新连接';
        notifyListeners();
        throw CoreException(healthMessage!);
      }
    }
    await _connectInternal(
      refreshFirst: !nodesVerified,
      healInline: healInline,
    );
    _syncCoreState();
    if (!connected) {
      throw CoreException('重新连接失败，请再点一次连接');
    }
  }

  /// P0-3: the core is running but this process did not start it
  /// (app process was killed, VPN kept alive). First try to take
  /// over with the persisted Clash secret; if that fails and we
  /// have verified nodes for a logged-in account, stop the stale
  /// core and reconnect cleanly. With an expired login we keep the
  /// tunnel and say so, rather than killing a possibly-working
  /// connection we cannot verify.
  Future<void> _takeoverRunningCore() async {
    if (_takeoverAttempted || _clash != null || !connected) return;
    _takeoverAttempted = true;
    final secret = await storage.clashSecret();
    if (secret != null && secret.isNotEmpty) {
      final api = _clashFactory(secret, core.clashPort);
      for (var i = 0; i < 3; i++) {
        if (await api.ping()) {
          _clashSecret = secret;
          _clash = api;
          clashReachable = true;
          health = HealthState.checking;
          healthMessage = '正在检查节点能不能用…';
          _armConnectWatchdog();
          notifyListeners();
          // 309: selector/rule consistency on takeover. The
          // running core's selectors (restored from its cache
          // file) and its DNS/QUIC rules were computed together
          // at its start; if the saved selections have since
          // changed, applying them live would desync selector
          // from rules. Reconnect cleanly instead so config,
          // selector and rules are recomputed as one.
          try {
            final p = await api.proxies();
            selectorNow = p.current;
            autoNow = p.autoNow;
            groupNow = {
              for (final g in routingRules.groups)
                if (p.groupNow[g.tag] != null) g.name: p.groupNow[g.tag]!,
            };
            final mismatched = routingRules.groups.any((g) {
              final actual = groupNow[g.name];
              return actual != null && actual != selectionForGroup(g);
            });
            if (mismatched &&
                token != null &&
                nodes.isNotEmpty &&
                nodesVerified &&
                !_opBusy) {
              _trace('takeover selector mismatch, reconnecting');
              _acquireOp('op');
              try {
                _autoHealAttempted = true;
                await _reconnectInternal(reason: '恢复策略组选择', healInline: false);
              } finally {
                _releaseOp();
              }
              return;
            }
          } catch (_) {
            // Proxy state unreadable: health probe below judges.
          }
          await _probeHealth();
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 400));
      }
    }
    // Cannot control the running core.
    health = HealthState.problem;
    clashReachable = false;
    trafficError = true;
    if (token != null && nodes.isNotEmpty && nodesVerified) {
      healthMessage = '检测到旧连接已失效，正在自动重新连接';
      notifyListeners();
      if (!_opBusy) {
        _acquireOp('op');
        try {
          _autoHealAttempted = true;
          await _reconnectInternal(reason: '接管失效的旧连接', healInline: false);
        } catch (_) {
          health = HealthState.problem;
          healthMessage = '自动重新连接失败，请点重新连接';
          notifyListeners();
        } finally {
          _releaseOp();
        }
      }
    } else {
      healthMessage = authExpired
          ? '登录已过期，连接先保留，请重新登录'
          : '检测到旧连接，但现在没法确认它能不能用，请重新登录或点断开重连';
      notifyListeners();
    }
  }

  // ---------------------------------------------------- health/probe

  void _startPolling() {
    _trafficTimer?.cancel();
    _trafficTimer = Timer.periodic(
      const Duration(seconds: 2),
      (_) => unawaited(refreshTraffic()),
    );
    _healthTimer?.cancel();
    _healthTick = 0;
    _healthTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      _healthTick++;
      unawaited(_periodicHealthCheck());
    });
    unawaited(refreshTraffic());
  }

  Future<void> _periodicHealthCheck() async {
    if (!connected || _disposed || transitioning) return;
    if (_clash == null) {
      if (!_connectInProgress) await _takeoverRunningCore();
      return;
    }
    // A problem state re-probes every tick so recovery is noticed
    // quickly; otherwise probe about once a minute so the numbers
    // on screen cannot go silently stale (P1-12). _probeHealth
    // confirms a failure before judging when we were healthy.
    if (hasProblem || health == HealthState.checking || _healthTick % 4 == 0) {
      await _probeHealth();
    } else {
      final ok = await _clash!.ping();
      clashReachable = ok;
      if (!ok) await _probeHealth();
    }
  }

  Future<void> refreshTraffic() async {
    if (!connected) return;
    if (_clash == null) {
      // During our own connect the handle appears moments later;
      // do not flash a traffic error for that.
      if (!_connectInProgress) {
        trafficError = true;
        notifyListeners();
      }
      return;
    }
    try {
      final totals = await _clash!.trafficTotals();
      final now = DateTime.now();
      final prev = _lastTrafficSample;
      final prevAt = _lastTrafficAt;
      if (prev != null && prevAt != null) {
        final secs = now.difference(prevAt).inMilliseconds / 1000;
        // 308: a long gap (backgrounded app, stalled timer) makes
        // the sample meaningless as a realtime rate — discard it
        // instead of showing a fake averaged speed.
        if (secs > 0 && secs <= 10) {
          speedBps = (
            up: ((totals.up - prev.up) / secs).clamp(0, double.infinity),
            down: ((totals.down - prev.down) / secs).clamp(0, double.infinity),
          );
        } else {
          speedBps = (up: 0, down: 0);
        }
      }
      _lastTrafficSample = totals;
      _lastTrafficAt = now;
      sessionTraffic = totals;
      if (trafficError) trafficError = false;
    } catch (_) {
      // Keep the last real totals and mark them unreadable; never
      // overwrite with a fake 0 B (P0-4). 308: realtime speed is
      // zeroed/marked stale via trafficError, and the sample is
      // dropped so recovery does not average over the outage.
      trafficError = true;
      speedBps = (up: 0, down: 0);
      _lastTrafficSample = null;
      _lastTrafficAt = null;
    }
    if (!_disposed) notifyListeners();
  }

  bool _selectionOk(bool anyLatencyOk) => switch (routeMode) {
    RouteMode.direct => true,
    // 默认分流 pointing at 直连： main traffic bypasses nodes by
    // the user's choice, like direct mode. Per-group choices are
    // not health-judged here; their latency still shows per node.
    _ when selectedNode == StrategyGroup.directSelection => true,
    _ when selectedNode == 'auto' => anyLatencyOk,
    _ => latencyInfo[selectedNode]?.status == LatencyStatus.ok,
  };

  /// Probe through the current selection and update [health] plus
  /// per-node [latencyInfo]. Success needs the core answering AND a
  /// probe success for the selection in use (any node in auto, the
  /// chosen node otherwise; direct mode only needs the core, since
  /// traffic bypasses nodes by design).
  ///
  /// Anti-false-kill (2026-12-31 Windows log): one failed probe
  /// does not judge 连接异常 or trigger an auto-reconnect — it
  /// re-probes once to confirm, including the first probe after a
  /// (re)connect (v2.0.8: that first failure used to judge at once
  /// and, combined with a stale probe from the previous core,
  /// produced 连接异常 while traffic was flowing). Two consecutive
  /// failures are required. Results from a previous core
  /// generation are discarded entirely.
  Future<bool> _probeHealth({
    bool allowHeal = true,
    bool healInline = false,
  }) async {
    if (!connected || transitioning) return false;
    if (_clash == null) {
      if (_connectInProgress) return false;
      health = HealthState.problem;
      healthMessage = '连接出了问题，点重新连接试试';
      trafficError = true;
      notifyListeners();
      if (allowHeal) await _takeoverRunningCore();
      return false;
    }
    final gen = _coreGen;
    bool stale() => gen != _coreGen;

    var pingOk = await _clash!.ping();
    if (stale()) return false;
    if (!pingOk && connected) {
      // Confirm before judging: one dropped answer is not a death.
      healthMessage = '刚才没测通，正在复测…';
      notifyListeners();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!connected || stale()) return false;
      pingOk = await _clash!.ping();
      if (stale()) return false;
    }
    clashReachable = pingOk;
    if (!pingOk) {
      // 308: first-probe grace window — a slow-starting core whose
      // Clash API is not answering yet is not judged dead (and
      // never whole-core reconnected) inside 90s.
      if (firstProbeGraceActive(
        startedAt: _lastCoreStartedAt,
        now: DateTime.now(),
        everHealthyThisCore: _healthyGen == gen,
      )) {
        health = HealthState.checking;
        healthMessage = '连接启动有点慢，正在继续检查…';
        _trace('health first-probe grace (clash not ready)');
        notifyListeners();
        return false;
      }
      trafficError = true;
      health = HealthState.problem;
      healthMessage = '连接出了问题，点重新连接试试';
      latencyInfo = {
        for (final n in nodes)
          n.name: LatencyInfo(
            LatencyStatus.interfaceDown,
            ms: latencyInfo[n.name]?.ms,
            testedAt: latencyInfo[n.name]?.testedAt,
          ),
      };
      notifyListeners();
      if (allowHeal) await _maybeAutoHeal(lockHeld: healInline);
      return false;
    }

    // 309: direct mode background checks never test nodes —
    // traffic bypasses them by design, and probing every minute
    // burned node traffic/battery and could judge 连接异常 for a
    // connection that is working direct. Core answering is
    // enough; a manual 重新测速 still tests nodes explicitly.
    if (routeMode == RouteMode.direct) {
      health = HealthState.healthy;
      healthMessage = null;
      lastProbeOkAt = DateTime.now();
      _autoHealAttempted = false;
      _healthyGen = gen;
      _trace('health healthy (direct mode, nodes not tested)');
      notifyListeners();
      return true;
    }
    var ok = await refreshLatency();
    if (!connected || stale()) return false;
    if (!_selectionOk(ok)) {
      healthMessage = '刚才没测通，正在复测…';
      notifyListeners();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!connected || stale()) return false;
      ok = await refreshLatency();
      if (!connected || stale()) return false;
    }
    if (_selectionOk(ok)) {
      health = HealthState.healthy;
      healthMessage = null;
      lastProbeOkAt = DateTime.now();
      _autoHealAttempted = false;
      _healthyGen = gen;
      _trace('health healthy');
      // 307: notification permission only after a good connect.
      if (core is CoreExtras) {
        unawaited((core as CoreExtras).requestNotifications());
      }
      notifyListeners();
      return true;
    }
    // Every node unreachable: before judging/healing, force the
    // platform to re-evaluate and re-report the default interface
    // (Android). A transient empty interface report during a
    // reconnect black-holes all dials while nodes are fine
    // (2026-12-31 Wi-Fi log: no available network interface, 0B);
    // re-probing after the refresh can recover without a full
    // reconnect. Throttled so a genuinely dead network does not
    // get a forced re-report every probe tick.
    final anyLatencyOk = latencyInfo.values.any(
      (i) => i.status == LatencyStatus.ok,
    );
    if (!anyLatencyOk && core is InterfaceRefresher) {
      final last = _lastInterfaceRefreshAt;
      if (last == null ||
          DateTime.now().difference(last) >= const Duration(seconds: 60)) {
        _lastInterfaceRefreshAt = DateTime.now();
        healthMessage = '节点都测不通，正在刷新网络出口后复测…';
        notifyListeners();
        await (core as InterfaceRefresher).refreshInterface();
        await Future<void>.delayed(const Duration(seconds: 1));
        if (!connected || stale()) return false;
        ok = await refreshLatency();
        if (!connected || stale()) return false;
        if (_selectionOk(ok)) {
          _healthyGen = gen;
          health = HealthState.healthy;
          healthMessage = null;
          lastProbeOkAt = DateTime.now();
          _autoHealAttempted = false;
          notifyListeners();
          return true;
        }
      }
    }
    // 308 staged first verdict as a time window: for 90s after
    // start a cold probe (DNS/handshake still warming) must not
    // judge problem + auto-reconnect. Clash answering means the
    // core is up; stay checking until the window ends. (307
    // consumed the grace on the first probe and judged on the
    // next one, still inside the window.)
    if (pingOk &&
        firstProbeGraceActive(
          startedAt: _lastCoreStartedAt,
          now: DateTime.now(),
          everHealthyThisCore: _healthyGen == gen,
        )) {
      health = HealthState.checking;
      healthMessage = '节点还在热身，正在继续检查…';
      _trace('health first-probe grace (staying checking)');
      notifyListeners();
      return false;
    }
    health = HealthState.problem;
    _trace('health problem');
    final anyOk = latencyInfo.values.any((i) => i.status == LatencyStatus.ok);
    healthMessage = anyOk ? '当前节点连不上，可以换个节点试试' : '节点都连不上，请检查网络，或点重新连接';
    notifyListeners();
    if (allowHeal && !anyOk) await _maybeAutoHeal(lockHeld: healInline);
    return false;
  }

  /// Self-healing: one automatic reconnect per failure episode,
  /// plus a cooldown — if an automatic reconnect already fired in
  /// the last minute, merge into one deferred retry instead of
  /// restarting the core again seconds later. Manual reconnect is
  /// never limited by this.
  Future<void> _maybeAutoHeal({bool lockHeld = false}) async {
    if (_autoHealAttempted || _healing || !connected) return;
    if (_opBusy && !lockHeld) return;
    if (token == null || nodes.isEmpty || !nodesVerified) return;
    // Claim healing up front: concurrent probes must not both
    // run the interface-refresh retest and then both reconnect.
    _healing = true;
    try {
      await _maybeAutoHealInner(lockHeld: lockHeld);
    } finally {
      _healing = false;
    }
  }

  Future<void> _maybeAutoHealInner({bool lockHeld = false}) async {
    final lastAuto = _lastAutoReconnectAt;
    if (lastAuto != null &&
        DateTime.now().difference(lastAuto) < const Duration(seconds: 60)) {
      // Cooldown: do not restart again right away. Re-check once
      // the cooldown ends; if still broken, heal then.
      _autoHealAttempted = true;
      healthMessage ??= '连接出了问题，稍后会自动再试一次，也可以点重新连接';
      notifyListeners();
      _deferredHealTimer?.cancel();
      final remaining =
          const Duration(seconds: 60) - DateTime.now().difference(lastAuto);
      _deferredHealTimer = Timer(
        remaining.isNegative ? Duration.zero : remaining,
        () {
          if (_disposed || !connected || !hasProblem) return;
          _autoHealAttempted = false;
          unawaited(_maybeAutoHeal());
        },
      );
      return;
    }
    // 307: before a full core restart, refresh the interface and
    // retest once — a transient empty interface report recovers
    // here without tearing the tunnel down.
    if (core is InterfaceRefresher) {
      _trace('auto-heal: interface refresh + retest first');
      await (core as InterfaceRefresher).refreshInterface();
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!connected) return;
      final ok = await refreshLatency();
      if (_selectionOk(ok)) {
        health = HealthState.healthy;
        healthMessage = null;
        lastProbeOkAt = DateTime.now();
        _trace('auto-heal: recovered without restart');
        notifyListeners();
        return;
      }
    }
    _autoHealAttempted = true;
    _lastAutoReconnectAt = DateTime.now();
    _trace('auto-heal: full reconnect');
    var acquired = false;
    if (!lockHeld) {
      acquired = _acquireOp('heal');
      if (!acquired) {
        // Another operation took the lock during the retest;
        // never reconnect (or release) under someone else's lock.
        _autoHealAttempted = false;
        return;
      }
    }
    _emitNotice('连接不通，正在自动重新连接一次');
    try {
      await _reconnectInternal(reason: '自动恢复');
      if (health != HealthState.healthy) {
        health = HealthState.problem;
        healthMessage ??= '自动重新连接后还是不通，请换个节点或检查网络';
        _emitNotice('自动重新连接后还是不通，请换个节点或检查网络');
      }
    } catch (_) {
      health = HealthState.problem;
      healthMessage = '自动重新连接失败，请点重新连接';
      _emitNotice('自动重新连接失败，请点重新连接');
    } finally {
      if (acquired) _releaseOp();
      notifyListeners();
    }
  }

  // ------------------------------------------------------- selection

  /// Select a node ('auto', 'direct', or a node name) for the
  /// 默认分流 group — the historical node picker. See [selectGroup].
  Future<void> selectNode(String name) =>
      selectGroup(StrategyGroup.defaultGroupName, name);

  /// Point strategy group [groupName] at [selection] ('auto',
  /// 'direct', or a node name). When connected, the switch goes
  /// through the Clash API selector directly — no core restart —
  /// and is applied to the core first; on failure the saved choice
  /// is left untouched and the error says so (P1-12). When
  /// disconnected the choice is only saved and takes effect on the
  /// next connect (and in rule mode; other modes ignore group
  /// classification but keep the choice).
  Future<void> selectGroup(String groupName, String selection) async {
    final group = routingRules.groups
        .where((g) => g.name == groupName)
        .firstOrNull;
    if (group == null) {
      throw CoreException('这个策略组不存在了，请刷新后再试');
    }
    if (selection != StrategyGroup.autoSelection &&
        selection != StrategyGroup.directSelection &&
        !nodes.any((n) => n.name == selection)) {
      throw CoreException('这个节点不存在了，请刷新后再试');
    }
    // 309: a dropped node cannot be selected — it is not in the
    // core config, so the selector switch would fail or desync.
    if (selection != StrategyGroup.autoSelection &&
        selection != StrategyGroup.directSelection &&
        !usableNodeNames.contains(selection)) {
      throw CoreException('这个节点设置有问题，暂时不能用，请换个节点');
    }
    if (selection == selectionForGroup(group) &&
        groupSelections.containsKey(groupName)) {
      return;
    }
    // 308: the WHOLE switch holds the operation lock — clash
    // select, persistence, boundary reconnect and probe — so a
    // disconnect/reconnect cannot interleave halfway through
    // (307 only locked the boundary-reconnect tail).
    if (!_acquireOp('select')) {
      throw CoreException('正在处理上一次操作，请稍等再切换');
    }
    try {
      // Crossing the 直连/走节点 boundary changes the generated
      // DNS/QUIC rules (direct-DNS trio + QUIC kept, vs
      // fakeip/remote + QUIC reject), which a selector switch
      // alone cannot recompute. 308: this includes the 默认分流
      // group itself, whose DNS/QUIC now follow its selection.
      // Node-to-node and auto switches stay instant.
      final crossesDirectBoundary =
          connected &&
          routeMode != RouteMode.direct &&
          (selectionForGroup(group) == StrategyGroup.directSelection) !=
              (selection == StrategyGroup.directSelection);
      if (connected) {
        if (_clash == null) {
          throw CoreException('现在没法切换，请先重新连接');
        }
        try {
          await _clash!.select(selection, tag: group.tag);
        } catch (_) {
          notifyListeners();
          throw CoreException(
            group.isDefaultGroup
                ? '切换节点失败，已恢复原来的节点'
                : '切换「$groupName」失败，已恢复原来的选择',
          );
        }
        groupNow = {...groupNow, groupName: selection};
        if (group.isDefaultGroup) selectorNow = selection;
      }
      groupSelections = {...groupSelections, groupName: selection};
      await storage.setGroupSelections(groupSelections);
      if (group.isDefaultGroup) {
        await storage.setSelectedNode(selection);
      }
      notifyListeners();
      if (crossesDirectBoundary) {
        try {
          await _reconnectInternal(reason: '策略组切换直连/走节点');
          if (!connected || !clashReachable) {
            throw CoreException('切换后连接没恢复');
          }
          _emitNotice('「$groupName」已切换并生效');
        } catch (_) {
          health = HealthState.problem;
          healthMessage = '「$groupName」已保存，但重新连接没成功，请点重新连接';
          _emitNotice(healthMessage!);
        }
      } else if (connected && group.isDefaultGroup) {
        await _probeHealth(healInline: true);
      }
    } finally {
      _releaseOp();
    }
  }

  /// Switch to the fastest node that probed OK (problem-state
  /// one-tap recovery). Returns false when none is known good.
  Future<bool> switchToBestNode() async {
    String? best;
    int? bestMs;
    latencyInfo.forEach((name, info) {
      if (info.status == LatencyStatus.ok &&
          info.ms != null &&
          name != selectedNode &&
          (bestMs == null || info.ms! < bestMs!)) {
        best = name;
        bestMs = info.ms;
      }
    });
    if (best == null) {
      _emitNotice('暂时没有测通的节点，请先重新连接');
      return false;
    }
    await selectNode(best!);
    return true;
  }

  // --------------------------------------------------- routing rules

  Future<void> _reconnectWithRules(RoutingRules nextRules) async {
    // P1-15: success means Clash API reachable AND a probe through
    // the selection succeeded — not merely "reconnect didn't throw".
    // Throwing here lets applyRoutingUpdate roll back.
    Future<void> run() async {
      routingRules = nextRules;
      await _reconnectInternal(reason: '分流规则更新');
      if (!connected || !clashReachable) {
        throw CoreException('新规则下连接没恢复');
      }
      if (routeMode != RouteMode.direct && health != HealthState.healthy) {
        throw CoreException('新规则下节点测不通');
      }
      _appliedRoutingRules = nextRules;
    }

    // 308: never reconnect nested under another operation's lock
    // (a refresh landing mid-reconnect used to start a second,
    // concurrent reconnect). Throwing lets applyRoutingUpdate
    // roll back to the cached rules for the next connect.
    if (!_acquireOp('rules')) {
      throw CoreException('正在处理上一次操作，分流规则将在下次连接时生效');
    }
    try {
      await run();
    } finally {
      _releaseOp();
    }
  }

  Future<void> _applyIncomingRoutingRules(
    RoutingRules? incoming, {
    bool allowReconnect = true,
  }) async {
    if (incoming == null) return;
    if (_switchingMode || !allowReconnect || _opBusy) {
      // Avoid racing a mode switch / the connect that is about to
      // use these rules anyway; still cache the latest set.
      if (routingRules.shouldApplyUpdate(incoming)) {
        routingRules = incoming;
        await storage.saveRoutingRules(incoming);
      }
      return;
    }
    final baseline = connected
        ? (_appliedRoutingRules ?? routingRules)
        : routingRules;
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
      if (outcome.rolledBack && connected && health != HealthState.healthy) {
        // Rollback itself did not restore a working connection:
        // say so honestly instead of claiming recovery (P1-15).
        _emitNotice('新分流规则没生效，旧规则也没恢复成功，请点重新连接或换个节点');
      } else if (outcome.notice != null) {
        _emitNotice(outcome.notice!);
      }
    } finally {
      _switchingMode = false;
    }
  }

  // ----------------------------------------------------- route mode

  /// Switch route mode under the operation lock for the whole
  /// disconnect/reconnect cycle; on failure roll back to the old
  /// mode and reconnect with it (P1-16). Returns false (with
  /// feedback) when another operation is in progress.
  Future<bool> setRouteMode(RouteMode mode) async {
    if (mode == routeMode) return true;
    if (_opBusy || _switchingMode || transitioning) {
      _emitNotice('正在处理上一次操作，请稍等再切换模式');
      return false;
    }
    _acquireOp('op');
    _switchingMode = true;
    final oldMode = routeMode;
    try {
      if (!connected) {
        await storage.setRouteMode(mode);
        notifyListeners();
        return true;
      }
      _routeModeOverride = mode;
      notifyListeners();
      try {
        await _reconnectInternal(reason: '切换模式');
        if (!connected || !clashReachable) {
          throw CoreException('切换模式后连接没恢复');
        }
      } catch (_) {
        // Roll back: old mode, reconnect, honest feedback either way.
        _routeModeOverride = oldMode;
        await storage.setRouteMode(oldMode);
        notifyListeners();
        try {
          await _reconnectInternal(reason: '恢复原模式');
          _emitNotice('切换模式失败，已恢复原来的模式');
        } catch (_) {
          health = HealthState.problem;
          healthMessage = '切换模式失败，原来的模式也没恢复成功，请点重新连接';
          _emitNotice('切换模式失败，原来的模式也没恢复成功，请点重新连接');
        }
        return false;
      }
      await storage.setRouteMode(mode);
      _routeModeOverride = null;
      notifyListeners();
      return true;
    } finally {
      _routeModeOverride = null;
      _switchingMode = false;
      _releaseOp();
    }
  }

  // --------------------------------------------------------- latency

  /// Run a latency test and fold the result into [latencyInfo] with
  /// timestamps. Returns true when at least one node probed OK.
  /// Interface failure marks every node interfaceDown — distinct
  /// from a node timeout (P0-4/P1-12).
  Future<void> _saveLatencyCache() {
    // 308: only entries with a real, recent timestamp persist;
    // undated/ancient entries are pruned instead of resurrecting
    // as fresh-looking results on the next launch.
    final cutoff = DateTime.now().subtract(const Duration(days: 7));
    return storage.saveLatencyCache({
      for (final e in latencyInfo.entries)
        if (e.value.testedAt != null && e.value.testedAt!.isAfter(cutoff))
          e.key: (
            ms: e.value.ms,
            at: e.value.testedAt!.millisecondsSinceEpoch,
            ok: e.value.status == LatencyStatus.ok,
          ),
    });
  }

  /// 307: latency probe while disconnected via a temporary no-TUN
  /// core (same outbounds, loopback mixed inbound, own Clash port).
  /// Results persist with timestamps; connect afterwards uses them.
  Future<bool> probeLatencyDisconnected() async {
    if (connected) return refreshLatency();
    if (nodes.isEmpty || testingLatency) return false;
    // 308: the probe core holds the operation lock, so connect /
    // disconnect / logout / group-switch cannot race it (logout
    // waits for the lock; a connect attempt gets busy feedback
    // instead of starting the real core alongside the probe).
    if (!_acquireOp('probe')) {
      _emitNotice('正在处理上一次操作，请稍等再测速');
      return false;
    }
    testingLatency = true;
    notifyListeners();
    final sessionGen = _sessionGen;
    final probeNodes = List<PortalNode>.of(nodes);
    bool sessionStale() =>
        sessionGen != _sessionGen || _logoutPending || token == null;
    final secret = ClashApi.newSecret();
    // 308: mixed inbound carries random credentials (item 18) so
    // other apps on the device cannot use the temporary proxy.
    final probeAuth = (
      username: 'probe${ClashApi.newSecret().substring(0, 8)}',
      password: ClashApi.newSecret(),
    );
    final sw = Stopwatch()..start();
    _trace('disconnected latency probe start');
    try {
      final ruleSetDir = await core.ruleSetDir();
      final extras = core is CoreExtras ? core as CoreExtras : null;
      if (extras == null) {
        _emitNotice('测速没启动起来，请连接后再测');
        return false;
      }
      // 308: port-occupied retry — walk a small port ladder
      // instead of failing on the one fixed pair.
      ClashApi? api;
      const portPairs = [(17890, 19091), (17891, 19092), (17892, 19093)];
      for (final (mixedPort, clashPort) in portPairs) {
        if (sessionStale()) return false;
        final config = SingBoxConfig.buildJson(
          nodes: probeNodes,
          mode: routeMode,
          clashSecret: secret,
          ruleSetDir: ruleSetDir,
          inbound: InboundKind.latencyProbe,
          mixedPort: mixedPort,
          clashPort: clashPort,
          routing: routingRules,
          groupSelections: groupSelections,
          probeAuth: probeAuth,
        );
        final started = await extras.startProbeCore(config);
        if (!started) {
          await extras.stopProbeCore();
          continue;
        }
        final candidate = ClashApi(secret, port: clashPort);
        var ready = false;
        for (var i = 0; i < 14; i++) {
          if (await candidate.ping()) {
            ready = true;
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 300));
        }
        if (ready) {
          api = candidate;
          break;
        }
        await extras.stopProbeCore();
      }
      if (api == null) {
        _emitNotice('测速没启动起来，请连接后再测');
        return false;
      }
      final result = await api.testLatency(
        nodeNames: [
          for (final n in SingBoxConfig.usableNodes(
            probeNodes,
            routing: routingRules,
          ))
            n.name,
        ],
      );
      // 308: never write results back into a different account's
      // session (logout / account switch during the probe).
      if (sessionStale()) {
        _trace('disconnected latency probe result dropped (session changed)');
        return false;
      }
      final now = DateTime.now();
      latencyInfo = {
        for (final n in probeNodes)
          n.name: result[n.name] != null
              ? LatencyInfo(LatencyStatus.ok, ms: result[n.name], testedAt: now)
              : LatencyInfo(LatencyStatus.timeout, testedAt: now),
      };
      await _saveLatencyCache();
      _trace(
        'disconnected latency probe done ${sw.elapsedMilliseconds}ms '
        'ok=${result.values.where((v) => v != null).length}/${result.length}',
      );
      return result.values.any((v) => v != null);
    } catch (e) {
      _trace('disconnected latency probe failed');
      if (!sessionStale()) _emitNotice('测速失败，请检查网络后再试');
      return false;
    } finally {
      // 308: stopProbeCore is awaited to completion natively
      // (synchronous wait), so the probe ports/core are really
      // gone before the lock frees for a connect.
      if (core is CoreExtras) await (core as CoreExtras).stopProbeCore();
      testingLatency = false;
      _releaseOp();
    }
  }

  Future<bool> refreshLatency() {
    if (!connected || _clash == null) return Future.value(false);
    final gen = _coreGen;
    final existing = _latencyInFlight;
    if (existing != null && _latencyInFlightGen == gen) {
      // Same core already probing: wait for that result instead of
      // returning the previous (possibly failed) verdict (v2.0.8).
      return existing;
    }
    late final Future<bool> fut;
    fut = _refreshLatencyInner(gen, _clash!).whenComplete(() {
      if (identical(_latencyInFlight, fut)) _latencyInFlight = null;
    });
    _latencyInFlight = fut;
    _latencyInFlightGen = gen;
    return fut;
  }

  Future<bool> _refreshLatencyInner(int gen, ClashApi clash) async {
    bool stale() => gen != _coreGen || !identical(clash, _clash);
    testingLatency = true;
    latencyInfo = {
      for (final n in nodes)
        n.name: LatencyInfo(
          latencyInfo[n.name]?.status == LatencyStatus.ok
              ? LatencyStatus.ok
              : LatencyStatus.testing,
          ms: latencyInfo[n.name]?.ms,
          testedAt: latencyInfo[n.name]?.testedAt,
        ),
    };
    notifyListeners();
    try {
      final result = await clash.testLatency(
        nodeNames: usableNodeNames.toList(),
        // Direct mode: auto points at direct (background checks
        // never test nodes); this explicit test goes per-node.
        groupIsNodes: routeMode != RouteMode.direct,
      );
      final now = DateTime.now();
      _lastLatencyProbeAt = now;
      _lastLatencyProbeDetail =
          '${clash.lastLatencyTarget ?? '未知目标'} '
          '${clash.lastLatencyRaw ?? ''}'
          '${stale() ? '（旧连接的结果，已作废）' : ''}';
      if (stale()) {
        // The core restarted while probing: this result belongs to
        // the previous core and must not judge the new connection.
        return latencyInfo.values.any((i) => i.status == LatencyStatus.ok);
      }
      latencyInfo = {
        for (final n in nodes)
          n.name: result[n.name] != null
              ? LatencyInfo(LatencyStatus.ok, ms: result[n.name], testedAt: now)
              : LatencyInfo(LatencyStatus.timeout, testedAt: now),
      };
      unawaited(_saveLatencyCache());
      _trace(
        'latency probe done ok=${result.values.where((v) => v != null).length}/${result.length}',
      );
      // Selector truth for the current-node label.
      try {
        final p = await clash.proxies();
        if (!stale()) {
          selectorNow = p.current;
          autoNow = p.autoNow;
          groupNow = {
            for (final g in routingRules.groups)
              if (p.groupNow[g.tag] != null) g.name: p.groupNow[g.tag]!,
          };
        }
      } catch (_) {}
      return result.values.any((v) => v != null);
    } catch (e) {
      debugPrint('refreshLatency failed: $e');
      final now = DateTime.now();
      _lastLatencyProbeAt = now;
      _lastLatencyProbeDetail =
          '${clash.lastLatencyTarget ?? '未知目标'} '
          '${clash.lastLatencyRaw ?? 'interface error'}'
          '${stale() ? '（旧连接的结果，已作废）' : ''}';
      if (stale()) {
        return latencyInfo.values.any((i) => i.status == LatencyStatus.ok);
      }
      latencyInfo = {
        for (final n in nodes)
          n.name: LatencyInfo(LatencyStatus.interfaceDown, testedAt: now),
      };
      return false;
    } finally {
      // Only the current generation may clear the flag; a stale
      // probe finishing late must not hide a newer probe.
      if (gen == _coreGen) testingLatency = false;
      if (!_disposed) notifyListeners();
    }
  }

  // ------------------------------------------------------ misc / UI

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

  String get healthLabel => switch (health) {
    HealthState.healthy => '已连接（节点已测通）',
    HealthState.checking => '已启动，正在检查节点',
    HealthState.connecting => '连接中',
    HealthState.problem => '连接异常',
    HealthState.disconnected => '未连接',
  };

  /// Sanitized logs with a context header, truncated to a shareable
  /// size. Throws (plain language) when reading fails (P1-14).
  Future<String> fetchLogs() async {
    final body = await core.fetchLogs();
    String two(int v) => v.toString().padLeft(2, '0');
    String stamp(DateTime t) =>
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
    return formatLogExport(
      appVersion: appVersion.isEmpty ? '未知' : appVersionLabel,
      time: DateTime.now(),
      nodeLabel: currentNodeLabel,
      modeLabel: routeMode.label,
      healthLabel: healthLabel,
      healthMessage: healthMessage,
      transportLabel: transportLabel,
      latencyLines: [
        for (final n in nodes)
          '${n.name}：${latencyLabel(latencyInfo[n.name], testing: testingLatency)}',
      ],
      groupLines: [
        for (final g in routingRules.groups)
          '${g.name}=${groupSelectionLabel(g)}',
      ],
      reconnectLines: [
        for (final r in reconnectHistory) '${stamp(r.at)} ${r.reason}',
      ],
      latencyProbeLine: _lastLatencyProbeAt == null
          ? null
          : '${stamp(_lastLatencyProbeAt!)} ${_lastLatencyProbeDetail ?? ''}',
      coreStartedLabel: _lastCoreStartedAt == null
          ? null
          : stamp(_lastCoreStartedAt!),
      body: body,
    );
  }

  /// Write the same export to a file and return its path. On
  /// Android this lands in the app cache directory; copying the log
  /// text remains the easiest way to send it to the admin.
  Future<String> exportLogsToFile() async {
    final text = await fetchLogs();
    final now = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final name =
        '02cloud-log-${now.year}${two(now.month)}${two(now.day)}-'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}.txt';
    final file = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}$name',
    );
    await file.writeAsString(text, flush: true);
    return file.path;
  }

  Future<void> clearLogs() => core.clearLogs();

  /// Account name shown in the upload preview; the server identifies
  /// the account from the token, this is only for the user to see
  /// whose log is being sent.
  String get accountLabel => me?.username ?? storage.username ?? '未登录';

  /// Upload the (sanitized) log text plus plain context. No
  /// password/token/subscription material ever leaves in the
  /// payload; the account is identified server-side by the token.
  Future<void> uploadLogs(String logText) async {
    final t = token;
    if (t == null) {
      throw PortalException('请先登录再上传日志');
    }
    // Tail-cap so a huge log cannot wedge the upload; the export
    // header (version/node/mode/health) sits at the top, so keep
    // head + tail when truncating.
    var text = logText;
    const maxChars = 200000;
    if (text.length > maxChars) {
      text =
          '${text.substring(0, 4000)}\n…（日志太长，中间已省略）…\n'
          '${text.substring(text.length - (maxChars - 4000))}';
    }
    await api.uploadLog(
      t,
      logText: text,
      appVersion: appVersion.isEmpty ? '未知' : appVersion,
      buildCode: appBuild,
      platform: Platform.isWindows ? 'windows' : 'android',
      osVersion: Platform.operatingSystemVersion,
      node: currentNodeLabel,
      mode: routeMode.label,
      health: healthLabel,
    );
  }

  void _updateTray() {
    final label = transportLabel;
    unawaited(
      WindowsPlatform.instance.setTrayState(
        connected: connected,
        tooltip: switch (health) {
          HealthState.healthy => '02 云 · 已连接${label == null ? '' : '（$label）'}',
          HealthState.problem => '02 云 · 连接异常',
          HealthState.checking || HealthState.connecting => '02 云 · 连接中',
          HealthState.disconnected => '02 云 · 未连接',
        },
      ),
    );
  }
}
