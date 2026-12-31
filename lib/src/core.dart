import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'config_gen.dart';

enum CoreState { stopped, starting, running, stopping, error }

/// Concrete parameters the core settled on for one start attempt. The
/// config builder receives this so the generated sing-box config matches
/// reality (inbound kind after the Windows elevation decision, probed
/// free ports).
class StartPlan {
  final InboundKind inbound;
  final int mixedPort;
  final int clashPort;
  const StartPlan({
    required this.inbound,
    this.mixedPort = SingBoxConfig.mixedPort,
    this.clashPort = SingBoxConfig.clashApiPort,
  });
}

typedef ConfigBuilder = String Function(StartPlan plan);

/// Platforms that can force the OS default-interface selection to be
/// re-evaluated and re-reported to the core (Android). Used when a
/// health check finds every node unreachable: a transient empty
/// interface report during reconnect used to black-hole all traffic
/// until manual reconnect (2026-12-31 Wi-Fi log).
abstract interface class InterfaceRefresher {
  Future<void> refreshInterface();
}

/// Abstraction over the proxy core so Android (libbox in-process) and
/// Windows (sing-box subprocess) share the UI/logic. Control plane
/// (selector, latency, traffic) goes through the core's Clash API on
/// both platforms.
abstract class ProxyCore {
  Stream<CoreState> get stateStream;
  CoreState get state;

  /// Clash API port of the current/last start (Windows may probe a
  /// fallback when the default is taken).
  int get clashPort;

  /// Human label of the active transport for the UI, e.g. 'TUN' or
  /// '系统代理'; null when stopped/not applicable.
  String? get transportLabel;

  /// Platform permission gate before connecting (Android VPN consent;
  /// Windows always true — elevation is handled inside [start] with a
  /// system-proxy fallback).
  Future<bool> prepare();

  /// Start the core. [buildConfig] is called with the settled
  /// [StartPlan] (possibly more than once on Windows: TUN attempt, then
  /// system-proxy fallback if UAC is declined). [clashSecret] is the
  /// secret baked into the config; Windows uses it to probe readiness.
  Future<void> start(ConfigBuilder buildConfig, {required String clashSecret});

  /// Clean up leftovers from a previous crashed session (Windows:
  /// restore a system proxy we still own, stop a leftover core).
  /// Android: no-op (VpnService state is owned by the OS).
  Future<void> recoverStaleState();
  Future<void> stop();

  /// Delete any persisted runtime/boot config containing node credentials
  /// (e.g. Android last_config.json on logout or 401 expiry).
  Future<void> clearPersistedConfig() async {}

  /// Directory holding the bundled geoip-cn/geosite-cn rule-sets
  /// (extracted from assets on first use); null when unavailable.
  Future<String?> ruleSetDir();

  /// File the core writes its log to (passed as config log.output).
  Future<String?> logFilePath();

  /// Recent sanitized core logs, safe to copy/share.
  Future<String> fetchLogs();
  Future<void> clearLogs();

  /// Last start/runtime error, sanitized; null when none.
  Future<String?> lastError();
}

/// Android-only extras (307), kept off [ProxyCore] so Windows and
/// test fakes implementing ProxyCore do not break.
abstract interface class CoreExtras {
  Future<void> refreshState();
  Future<void> requestNotifications();
  Future<void> trace(String message);
  Future<bool> startProbeCore(String config);
  Future<void> stopProbeCore();
}

/// Android implementation: talks to Kotlin VpnService + libbox over a
/// MethodChannel/EventChannel pair (see android/.../MainActivity.kt,
/// CloudVpnService.kt).
class AndroidCore implements ProxyCore, InterfaceRefresher, CoreExtras {
  static const _method = MethodChannel('com.portal02.cloud/core');
  static const _events = EventChannel('com.portal02.cloud/core_state');

  CoreState _state = CoreState.stopped;
  final _controller = StreamController<CoreState>.broadcast();
  // 308: refreshState race guard — a slow native read must never
  // overwrite a newer state that arrived via the event stream
  // while the read was in flight, nor an even newer refresh.
  int _eventSeq = 0;
  int _refreshSeq = 0;
  Future<bool>? _prepareInFlight;

  AndroidCore() {
    _events.receiveBroadcastStream().listen((e) {
      final s = switch (e) {
        'starting' => CoreState.starting,
        'running' => CoreState.running,
        'stopping' => CoreState.stopping,
        'error' => CoreState.error,
        _ => CoreState.stopped,
      };
      _set(s);
    }, onError: (_) {});
    refreshState();
  }

  void _set(CoreState s) {
    _eventSeq++;
    // 308: same-state repeats are not re-emitted, so listeners do
    // not reset watchdog/polling timers on duplicate reports.
    if (s == _state) return;
    _state = s;
    _controller.add(s);
  }

  /// Replays the current state to every new listener first, so a
  /// `running` state learned before AppState subscribed (process
  /// restart takeover, P0-3) can never be lost.
  @override
  Stream<CoreState> get stateStream async* {
    yield _state;
    yield* _controller.stream;
  }

  @override
  CoreState get state => _state;
  @override
  int get clashPort => SingBoxConfig.clashApiPort;
  @override
  String? get transportLabel => _state == CoreState.running ? 'TUN' : null;

  @override
  Future<void> refreshState() async {
    final seq = ++_refreshSeq;
    final eventSeqAtStart = _eventSeq;
    try {
      final s = await _method.invokeMethod<String>('state');
      // Discard when a newer refresh started, or any state event
      // arrived while reading: both are fresher than this read.
      if (seq != _refreshSeq || eventSeqAtStart != _eventSeq) return;
      _set(switch (s) {
        'starting' => CoreState.starting,
        'running' => CoreState.running,
        'stopping' => CoreState.stopping,
        'error' => CoreState.error,
        _ => CoreState.stopped,
      });
    } catch (_) {}
  }

  @override
  Future<void> refreshInterface() async {
    try {
      await _method.invokeMethod('refreshInterface');
    } catch (_) {
      // Best effort: the native watchdog retries on its own.
    }
  }

  /// Returns true when VPN permission is granted (may show system dialog).
  /// 307: bounded wait — a swallowed consent result must not hang
  /// the connect forever holding the operation lock.
  @override
  Future<bool> prepare() {
    // 308: concurrent prepare calls share one consent dialog.
    final existing = _prepareInFlight;
    if (existing != null) return existing;
    late final Future<bool> fut;
    fut = _prepareInner().whenComplete(() {
      if (identical(_prepareInFlight, fut)) _prepareInFlight = null;
    });
    _prepareInFlight = fut;
    return fut;
  }

  Future<bool> _prepareInner() async {
    try {
      return await _method
              .invokeMethod<bool>('prepareVpn')
              .timeout(const Duration(seconds: 60)) ??
          false;
    } on TimeoutException {
      await trace('prepare timeout after 60s');
      // 308: clear the native pending result so a late consent
      // answer cannot complete a future nobody waits on, and the
      // next prepare can show the dialog again (no stacking).
      try {
        await _method.invokeMethod('cancelPrepare');
      } catch (_) {}
      return false;
    }
  }

  @override
  Future<void> requestNotifications() async {
    try {
      await _method.invokeMethod('requestNotifications');
    } catch (_) {}
  }

  @override
  Future<void> trace(String message) async {
    try {
      await _method.invokeMethod('trace', {'message': message});
    } catch (_) {}
  }

  @override
  Future<bool> startProbeCore(String config) async {
    try {
      return await _method.invokeMethod<bool>('startProbeCore', {
            'config': config,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> stopProbeCore() async {
    try {
      await _method.invokeMethod('stopProbeCore');
    } catch (_) {}
  }

  @override
  Future<void> start(
    ConfigBuilder buildConfig, {
    required String clashSecret,
  }) async {
    _set(CoreState.starting);
    try {
      final configJson = buildConfig(
        const StartPlan(inbound: InboundKind.androidTun),
      );
      await _method.invokeMethod('start', {'config': configJson});
    } on PlatformException catch (e) {
      _set(CoreState.error);
      final msg = e.message ?? '启动失败';
      throw CoreException(
        msg,
        kind: looksLikeRuleSetError(msg)
            ? CoreErrorKind.ruleSetInvalid
            : CoreErrorKind.other,
      );
    }
  }

  @override
  Future<void> recoverStaleState() async {}

  @override
  Future<void> stop() async {
    // 307: always send the stop intent (a stale local 'stopped'
    // used to swallow it while the VPN kept running), and never
    // fake 'stopped' on timeout — reconcile with native instead.
    await trace('stop intent sent (local state=$_state)');
    if (_state != CoreState.stopped) _set(CoreState.stopping);
    // 308: only wait for a stop event when not already stopped —
    // waiting unconditionally burned the full 15s timeout on an
    // already-stopped core (no event ever comes).
    final stoppedFuture =
        (_state == CoreState.stopped || _state == CoreState.error)
        ? Future<CoreState>.value(_state)
        : _controller.stream
              .firstWhere((s) => s == CoreState.stopped || s == CoreState.error)
              .timeout(const Duration(seconds: 15), onTimeout: () => _state);
    try {
      await _method.invokeMethod('stop');
      await stoppedFuture;
    } catch (_) {}
    await refreshState();
    await trace('stop finished (native state=$_state)');
  }

  @override
  Future<void> clearPersistedConfig() async {
    try {
      await _method.invokeMethod('clearConfig');
    } catch (_) {}
  }

  /// Directory (app-private) where bundled rule-sets were extracted by
  /// the platform layer; null when unavailable.
  @override
  Future<String?> ruleSetDir() async {
    try {
      return await _method.invokeMethod<String>('ruleSetDir');
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> logFilePath() async {
    try {
      return await _method.invokeMethod<String>('logFilePath');
    } catch (_) {
      return null;
    }
  }

  /// Recent sanitized core logs (native + sing-box), safe to copy/share.
  /// Throws on read failure so the UI can say so instead of
  /// pretending there are no logs (P1-14).
  @override
  Future<String> fetchLogs() async {
    try {
      final raw = await _method.invokeMethod<String>('logs') ?? '';
      return sanitizeLog(raw);
    } catch (_) {
      throw CoreException('读取日志失败，请稍后再试');
    }
  }

  @override
  Future<void> clearLogs() async {
    try {
      await _method.invokeMethod('clearLogs');
    } catch (_) {
      throw CoreException('清空日志失败，请稍后再试');
    }
  }

  @override
  Future<String?> lastError() async {
    try {
      final e = await _method.invokeMethod<String>('lastError');
      return e == null ? null : sanitizeLog(e);
    } catch (_) {
      return null;
    }
  }
}

/// Hostnames that are safe (and useful) to keep in shared logs: our
/// own site and the public latency-probe targets. Everything else
/// that looks like a domain is treated as a possible node address
/// and hidden.
const _logDomainAllowlist = {
  '02yun.top',
  'www.gstatic.com',
  'cp.cloudflare.com',
};

/// File extensions that make a dotted token a filename, not a domain.
const _logFileExtensions = {
  'log',
  'json',
  'txt',
  'exe',
  'apk',
  'dll',
  'so',
  'srs',
  'db',
  'tmp',
  'zip',
  'png',
  'jpg',
  'yaml',
  'yml',
  'toml',
  'conf',
  'ini',
  'dat',
};

/// Strip credentials/tokens/UUIDs/node addresses (domains, IPv4,
/// IPv6, JSON-quoted values, URL userinfo) from log text before
/// showing or copying it. Native side sanitizes too; this is belt
/// and braces for anything that reaches Dart (P1-14).
String sanitizeLog(String raw) {
  var s = raw;
  // URL userinfo: scheme://user:pass@host
  s = s.replaceAllMapped(
    RegExp(r'([a-zA-Z][a-zA-Z0-9+.-]*://)[^/@\s]+@'),
    (m) => '${m[1]}***@',
  );
  s = s.replaceAllMapped(
    RegExp(r'(Bearer|Basic)\s+\S+', caseSensitive: false),
    (m) => '${m[1]} ***',
  );
  // JSON / quoted forms first: "password":"x", 'token': 'x',
  // password="x". Covers short secrets too, because the key names
  // the value as sensitive regardless of length.
  s = s.replaceAllMapped(
    RegExp(
      '["\']?(password|passwd|token|secret|credential|uuid|public_key|'
      'short_id|pbk|sid|authorization|server_name|server|host|sni|obfs)'
      '["\']?\\s*[:=]\\s*(?:"[^"]*"|\'[^\']*\'|[^\\s,}\\]]+)',
      caseSensitive: false,
    ),
    (m) => '${m[1]}: ***',
  );
  // Bare "key value" / "key: value" forms for credential keys.
  s = s.replaceAllMapped(
    RegExp(
      r'(password|passwd|token|secret|credential|uuid|public_key|short_id|pbk|sid|authorization)(\s*[:=]\s*|\s+)(\S+)',
      caseSensitive: false,
    ),
    (m) => '${m[1]}${m[2]}***',
  );
  s = s.replaceAll(
    RegExp(
      r'[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}',
    ),
    '***uuid***',
  );
  // IPv6: bracketed first, then bare (at least two colons). Keep
  // loopback for diagnostics.
  s = s.replaceAllMapped(
    RegExp(r'\[([0-9a-fA-F:]*:[0-9a-fA-F:.]+)(?:%[^\]]*)?\]'),
    (m) => m[1] == '::1' ? m[0]! : '[***ip***]',
  );
  // IPv6 with zone id (fe80::1%wlan0) and IPv4-mapped forms.
  s = s.replaceAll(
    RegExp(r'[0-9a-fA-F]{0,4}(?::[0-9a-fA-F]{0,4}){2,}%[A-Za-z0-9_.-]+'),
    '***ip***',
  );
  s = s.replaceAllMapped(
    RegExp(
      r'\b(?:[0-9a-fA-F]{1,4}:){2,7}[0-9a-fA-F]{1,4}\b|::(?:[0-9a-fA-F]{1,4}:)*[0-9a-fA-F]{1,4}\b',
    ),
    (m) {
      final v = m[0]!;
      if (v == '::1') return v;
      // Don't eat clock times (01:34:51): a bare address either has
      // '::', a hex letter, or at least four groups.
      final groups = v.split(':').where((g) => g.isNotEmpty).length;
      if (!v.contains('::') && !v.contains(RegExp(r'[a-fA-F]')) && groups < 4) {
        return v;
      }
      return '***ip***';
    },
  );
  s = s.replaceAllMapped(RegExp(r'\b(\d{1,3}\.){3}\d{1,3}\b'), (m) {
    final ip = m[0]!;
    final keep =
        ip.startsWith('127.') ||
        ip.startsWith('172.19.') ||
        ip.startsWith('198.18.') ||
        ip.startsWith('198.19.') ||
        ip == '0.0.0.0' ||
        ip == '8.8.8.8' ||
        ip == '223.5.5.5';
    return keep ? ip : '***ip***';
  });
  // Domains (possible node addresses). Keep the allowlist (and its
  // subdomains) and filenames.
  s = s.replaceAllMapped(
    RegExp(
      r'\b(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,24}\b',
    ),
    (m) {
      final d = m[0]!.toLowerCase();
      final tld = d.split('.').last;
      if (_logFileExtensions.contains(tld)) return m[0]!;
      for (final ok in _logDomainAllowlist) {
        if (d == ok || d.endsWith('.$ok')) return m[0]!;
      }
      return '***host***';
    },
  );
  // Long opaque tokens, plus bare hex of clash-secret length (24+).
  s = s.replaceAllMapped(RegExp(r'\b[0-9a-fA-F]{24,}\b'), (m) => '***');
  s = s.replaceAllMapped(RegExp(r'[A-Za-z0-9_\-+/=]{32,}'), (m) {
    final v = m[0]!;
    final mixed =
        v.contains(RegExp(r'[0-9]')) && v.contains(RegExp(r'[A-Za-z]'));
    return mixed ? '***' : v;
  });
  return s;
}

/// Keep only the tail of [text] within [maxChars]/[maxLines],
/// prefixed with an honest truncation note (P1-14).
String truncateLog(String text, {int maxChars = 60000, int maxLines = 800}) {
  var lines = text.split('\n');
  var truncated = false;
  if (lines.length > maxLines) {
    lines = lines.sublist(lines.length - maxLines);
    truncated = true;
  }
  var out = lines.join('\n');
  if (out.length > maxChars) {
    out = out.substring(out.length - maxChars);
    final nl = out.indexOf('\n');
    if (nl >= 0) out = out.substring(nl + 1);
    truncated = true;
  }
  if (!truncated) return out;
  return '（日志太长，只保留最后 $maxLines 行以内，前面已省略）\n$out';
}

/// Last diagnostic lines that tail truncation would otherwise drop.
/// Placed after the export header so a long DNS flood cannot hide them.
String diagnosticLogSummary(String body) {
  const markers = <String, String>{
    'monitor': 'interface monitor',
    'default': 'default interface',
    'getInterfaces': 'getInterfaces',
    'rejected': 'interface candidate rejected',
    'no usable': 'no usable',
    'trace': '[trace]',
  };
  final last = <String, String>{};
  final traces = <String>[];
  for (final line in body.split('\n')) {
    if (line.contains('[trace]')) traces.add(line);
    for (final entry in markers.entries) {
      if (line.contains(entry.value)) last[entry.key] = line;
    }
  }
  if (last.isEmpty && traces.isEmpty) return '';
  final lines = <String>['（诊断摘要，截断前保留）'];
  for (final key in markers.keys) {
    if (key == 'trace') continue;
    final line = last[key];
    if (line != null) lines.add(line);
  }
  // 307: keep the last 40 full-chain trace lines, not just one.
  lines.addAll(
    traces.length > 40 ? traces.sublist(traces.length - 40) : traces,
  );
  return lines.join('\n');
}

/// Collapse consecutive repeats of DNS / no-available-interface errors.
String foldRepeatedLogLines(String text) {
  final lines = text.split('\n');
  final out = <String>[];
  var i = 0;
  while (i < lines.length) {
    var j = i + 1;
    while (j < lines.length && lines[j] == lines[i]) {
      j++;
    }
    final count = j - i;
    final line = lines[i];
    final foldable =
        line.contains('no available network interface') ||
        line.toLowerCase().contains('dns');
    if (count > 1 && foldable) {
      out.add('$line （重复 $count 次）');
    } else {
      out.addAll(lines.sublist(i, j));
    }
    i = j;
  }
  return out.join('\n');
}

/// Assemble the shareable log text: a small context header (app
/// version, time, node name, route mode, health — never any secret
/// or node address) plus the sanitized, truncated body.
String formatLogExport({
  required String appVersion,
  required DateTime time,
  required String nodeLabel,
  required String modeLabel,
  required String healthLabel,
  String? healthMessage,
  String? transportLabel,
  List<String> latencyLines = const [],
  List<String> groupLines = const [],
  List<String> reconnectLines = const [],
  String? latencyProbeLine,
  String? coreStartedLabel,
  required String body,
}) {
  String two(int v) => v.toString().padLeft(2, '0');
  final stamp =
      '${time.year}-${two(time.month)}-${two(time.day)} '
      '${two(time.hour)}:${two(time.minute)}:${two(time.second)}';
  // Header carries the exact on-screen message, per-node probe
  // results and recent reconnect reasons — without them a
  // 连接异常 log cannot be diagnosed (2026-12-31 Windows log).
  // Everything still goes through sanitizeLog below.
  final header = sanitizeLog(
    [
      '02 云连接日志',
      '版本：$appVersion',
      '时间：$stamp',
      '节点：$nodeLabel',
      '模式：$modeLabel',
      if (transportLabel != null) '连接方式：$transportLabel',
      '状态：$healthLabel',
      if (healthMessage != null && healthMessage.isNotEmpty)
        '提示：$healthMessage',
      if (latencyLines.isNotEmpty) '测速：${latencyLines.join('；')}',
      if (groupLines.isNotEmpty) '策略组：${groupLines.join('；')}',
      if (latencyProbeLine != null && latencyProbeLine.isNotEmpty)
        '最近测速：$latencyProbeLine',
      if (coreStartedLabel != null) '本次连接启动：$coreStartedLabel',
      if (reconnectLines.isNotEmpty) '最近重连：${reconnectLines.join('；')}',
      '（密码和节点地址已自动隐藏）',
      '----------------------------------------',
    ].join('\n'),
  );
  final sanitized = sanitizeLog(body);
  final summary = diagnosticLogSummary(sanitized);
  final clean = truncateLog(foldRepeatedLogLines(sanitized)).trim();
  final bodyText = clean.isEmpty ? '（暂无日志）' : clean;
  if (summary.isEmpty) return '$header\n$bodyText';
  return '$header\n$summary\n$bodyText';
}

enum CoreErrorKind {
  other,

  /// The user said no (e.g. declined the Windows UAC prompt in
  /// TUN-only mode). Never a reason to retry differently.
  userCancelled,

  /// The core rejected the generated config for a reason that is
  /// not the bundled rule-set files.
  configInvalid,

  /// The bundled geoip/geosite rule-set files themselves look
  /// corrupt/unreadable — the only case where retrying without
  /// rule-sets (self-heal) makes sense (v2.0.8).
  ruleSetInvalid,
}

class CoreException implements Exception {
  final String message;
  final CoreErrorKind kind;
  CoreException(this.message, {this.kind = CoreErrorKind.other});
  @override
  String toString() => message;
}

/// True when a core error message points at the bundled rule-set
/// files (geoip-cn/geosite-cn .srs) rather than anything else.
/// Deliberately narrow: a UAC decline, a port clash or a bad node
/// must never be misread as "rule file corrupt" (v2.0.8).
bool looksLikeRuleSetError(String message) {
  final m = message.toLowerCase();
  return m.contains('rule-set') ||
      m.contains('ruleset') ||
      m.contains('.srs') ||
      m.contains('geoip') ||
      m.contains('geosite');
}

/// Clash-API control client (selector switching, urltest latency,
/// traffic totals). Works against sing-box on Android and Windows.
class ClashApi {
  final String secret;
  final int port;
  final http.Client _client;
  ClashApi(
    this.secret, {
    this.port = SingBoxConfig.clashApiPort,
    http.Client? client,
  }) : _client = client ?? http.Client();

  static String newSecret() {
    final r = Random.secure();
    return List.generate(24, (_) => r.nextInt(16).toRadixString(16)).join();
  }

  /// Latency probe targets. The first is the urltest group's
  /// configured target; the second is the real per-node fallback
  /// for nodes that time out on the first (309, see [testLatency]),
  /// so one blocked probe host cannot make a node look dead.
  static const latencyTargets = [
    'https://www.gstatic.com/generate_204',
    'https://cp.cloudflare.com/generate_204',
  ];

  Uri _uri(String path) => Uri.parse('http://127.0.0.1:$port$path');

  Map<String, String> get _headers => {
    'Authorization': 'Bearer $secret',
    'Content-Type': 'application/json',
  };

  Future<bool> ping() async {
    try {
      final r = await _client
          .get(_uri('/version'), headers: _headers)
          .timeout(const Duration(seconds: 2));
      return r.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Selector state + per-node latency history.
  ///
  /// [current] is the 默认分流 selector's actual `now` (a node name,
  /// the auto group tag, or 'direct'); [autoNow] is the auto
  /// group's actual current outbound; [groupNow] maps every
  /// selector tag (默认分流 under its 'proxy' tag, other strategy
  /// groups under their name) to its actual `now`. The UI must
  /// label the current node from these, not from whichever latency
  /// happens to be smallest (P1-12).
  /// [latencyAt] carries each history entry's timestamp when the
  /// core reports one, so stale values can be marked as such.
  Future<
    ({
      String? current,
      String? autoNow,
      Map<String, String> groupNow,
      Map<String, int?> latency,
      Map<String, DateTime?> latencyAt,
    })
  >
  proxies() async {
    final r = await _client
        .get(_uri('/proxies'), headers: _headers)
        .timeout(const Duration(seconds: 5));
    if (r.statusCode != 200) throw CoreException('连接状态读不到');
    final decoded = jsonDecode(utf8.decode(r.bodyBytes));
    if (decoded is! Map) throw CoreException('连接状态读不到');
    final data = decoded.cast<String, dynamic>();
    final proxies = data['proxies'] is Map
        ? (data['proxies'] as Map).cast<String, dynamic>()
        : const <String, dynamic>{};
    String? current;
    String? autoNow;
    final groupNow = <String, String>{};
    final latency = <String, int?>{};
    final latencyAt = <String, DateTime?>{};
    proxies.forEach((name, raw) {
      if (raw is! Map) return;
      final p = raw.cast<String, dynamic>();
      final now = p['now'] is String ? p['now'] as String : null;
      if (now != null && now.isNotEmpty) groupNow[name] = now;
      if (name == SingBoxConfig.selectorTag) {
        current = now;
      }
      if (name == SingBoxConfig.autoTag) {
        autoNow = now;
      }
      final history = p['history'] is List ? p['history'] as List : const [];
      if (history.isNotEmpty && history.last is Map) {
        final last = (history.last as Map).cast<String, dynamic>();
        final delay = switch (last['delay']) {
          num n => n.toInt(),
          String v => int.tryParse(v.trim()),
          _ => null,
        };
        latency[name] = (delay == null || delay <= 0) ? null : delay;
        final t = last['time'];
        latencyAt[name] = t is String ? DateTime.tryParse(t) : null;
      }
    });
    return (
      current: current,
      autoNow: autoNow,
      groupNow: groupNow,
      latency: latency,
      latencyAt: latencyAt,
    );
  }

  /// Point one selector at [name] ('auto', 'direct', or a node
  /// name) without restarting the core. [tag] is the selector's
  /// outbound tag: 'proxy' for 默认分流 (the default, keeping the
  /// historical node-picker call shape), the group name otherwise.
  Future<void> select(
    String name, {
    String tag = SingBoxConfig.selectorTag,
  }) async {
    final r = await _client
        .put(
          _uri('/proxies/${Uri.encodeComponent(tag)}'),
          headers: _headers,
          body: jsonEncode({'name': name}),
        )
        .timeout(const Duration(seconds: 5));
    if (r.statusCode != 204 && r.statusCode != 200) {
      throw CoreException('切换失败');
    }
  }

  /// Group delay via the urltest group. 309: sing-box's
  /// /group/auto/delay handler ignores the `url` query parameter
  /// for a urltest group (it always tests the configured urltest
  /// URL), so the old "second target" retry through this endpoint
  /// was fake — it re-tested the same target. No url is sent here
  /// anymore; the fallback target is really tested per node via
  /// [_testNodeLatency], whose endpoint does honor `url`.
  /// Note the core also returns an empty map immediately when a
  /// urltest check is already in flight (checking flag) — callers
  /// must not read that as "every node timed out"; [testLatency]
  /// fills missing nodes with real per-node tests.
  Future<Map<String, int?>> _testGroupLatency(int timeoutMs) async {
    final r = await _client
        .get(
          _uri(
            '/group/${Uri.encodeComponent(SingBoxConfig.autoTag)}/delay'
            '?timeout=$timeoutMs',
          ),
          headers: _headers,
        )
        .timeout(Duration(milliseconds: timeoutMs + 2500));
    if (r.statusCode != 200) throw CoreException('延迟测试失败');
    final decoded = jsonDecode(utf8.decode(r.bodyBytes));
    if (decoded is! Map) throw CoreException('延迟测试失败');
    return decoded.cast<String, dynamic>().map((k, v) {
      final d = switch (v) {
        num n => n.toInt(),
        String s => int.tryParse(s.trim()),
        _ => null,
      };
      return MapEntry(k, (d == null || d <= 0) ? null : d);
    });
  }

  /// One node's delay against [target] via /proxies/{name}/delay,
  /// which the core really tests against the given URL (https
  /// only) and which does not collide with the urltest group's
  /// in-flight check. Returns the delay (null = timed out /
  /// error response) and whether the Clash API itself was
  /// unreachable, so an interface failure is not dressed up as
  /// every node timing out.
  Future<({int? ms, bool interfaceError})> _testNodeLatency(
    String name,
    String target,
    int timeoutMs,
  ) async {
    try {
      final r = await _client
          .get(
            _uri(
              '/proxies/${Uri.encodeComponent(name)}/delay'
              '?url=${Uri.encodeComponent(target)}'
              '&timeout=$timeoutMs',
            ),
            headers: _headers,
          )
          .timeout(Duration(milliseconds: timeoutMs + 2500));
      if (r.statusCode != 200) return (ms: null, interfaceError: false);
      final decoded = jsonDecode(utf8.decode(r.bodyBytes));
      if (decoded is! Map) return (ms: null, interfaceError: false);
      final d = switch (decoded['delay']) {
        num n => n.toInt(),
        String v => int.tryParse(v.trim()),
        _ => null,
      };
      return (ms: (d == null || d <= 0) ? null : d, interfaceError: false);
    } catch (_) {
      return (ms: null, interfaceError: true);
    }
  }

  /// Which probe target produced the last [testLatency] result and
  /// the raw per-node outcome, for the log export header. Host only,
  /// no secrets (v2.0.8: a 连接异常 log must show what was probed).
  String? lastLatencyTarget;
  String? lastLatencyRaw;

  String _rawLatency(Map<String, int?> r) => r.entries
      .map((e) => '${e.key}=${e.value == null ? 'timeout' : '${e.value}ms'}')
      .join(', ');

  /// Test every node in [nodeNames]; returns name -> delay ms
  /// (null = that node timed out on both targets).
  ///
  /// 309: the fallback target is real now. The group test runs
  /// the urltest group's configured target (gstatic); every node
  /// that timed out there — or is missing from the group result
  /// because a urltest check was already in flight — is re-tested
  /// individually against the fallback target (cloudflare) via
  /// the per-proxy delay endpoint, in parallel, and merged. One
  /// blocked probe host can no longer make a working node look
  /// dead, and a group-check collision no longer reads as all
  /// nodes timing out.
  ///
  /// [groupIsNodes] is false in direct mode, where the auto group
  /// deliberately points at direct so background checks never
  /// test nodes; an explicit manual test then goes per-node
  /// against the primary target, with the fallback for timeouts.
  Future<Map<String, int?>> testLatency({
    List<String> nodeNames = const [],
    bool groupIsNodes = true,
    int timeoutMs = 5000,
  }) async {
    final timeout = timeoutMs.clamp(1000, 30000);
    final result = <String, int?>{};
    Object? groupError;
    var usedFallback = false;
    var usedPrimaryPerNode = false;

    Future<void> fillPerNode(List<String> names, String target) async {
      if (names.isEmpty) return;
      final outcomes = await Future.wait([
        for (final name in names) _testNodeLatency(name, target, timeout),
      ]);
      var interfaceErrors = 0;
      for (var i = 0; i < names.length; i++) {
        if (outcomes[i].interfaceError) interfaceErrors++;
        final ms = outcomes[i].ms;
        if (ms != null) result[names[i]] = ms;
        result.putIfAbsent(names[i], () => null);
      }
      // Every per-node request failed at the interface level and
      // nothing else produced a result: that is an interface
      // failure, not node timeouts.
      if (interfaceErrors == names.length &&
          result.values.every((v) => v == null)) {
        throw groupError ?? CoreException('延迟测试失败');
      }
    }

    if (groupIsNodes) {
      try {
        final group = await _testGroupLatency(timeout);
        if (nodeNames.isEmpty) {
          result.addAll(group);
        } else {
          for (final name in nodeNames) {
            result[name] = group[name];
          }
        }
      } catch (e) {
        groupError = e;
        for (final name in nodeNames) {
          result[name] = null;
        }
      }
      final missing = [
        for (final name in nodeNames)
          if (result[name] == null) name,
      ];
      if (missing.isNotEmpty) {
        usedFallback = true;
        await fillPerNode(missing, latencyTargets[1]);
      }
      if (result.isEmpty && groupError != null) throw groupError;
    } else {
      usedPrimaryPerNode = true;
      await fillPerNode(nodeNames, latencyTargets.first);
      final missing = [
        for (final name in nodeNames)
          if (result[name] == null) name,
      ];
      if (missing.isNotEmpty) {
        usedFallback = true;
        await fillPerNode(missing, latencyTargets[1]);
      }
    }

    lastLatencyTarget = [
      if (groupIsNodes || usedPrimaryPerNode) latencyTargets.first,
      if (usedFallback) '${latencyTargets[1]}（备用）',
    ].join(' + ');
    lastLatencyRaw = _rawLatency(result);
    return result;
  }

  /// Session traffic totals. Throws when the interface is
  /// unreachable instead of returning a fake (0, 0) (P0-4).
  Future<({int up, int down})> trafficTotals() async {
    final r = await _client
        .get(_uri('/connections'), headers: _headers)
        .timeout(const Duration(seconds: 5));
    if (r.statusCode != 200) throw CoreException('流量读不到');
    final decoded = jsonDecode(utf8.decode(r.bodyBytes));
    if (decoded is! Map) throw CoreException('流量读不到');
    final data = decoded.cast<String, dynamic>();
    int totalOf(Object? v) => switch (v) {
      num n => n.toInt(),
      String s => int.tryParse(s.trim()) ?? 0,
      _ => 0,
    };
    return (
      up: totalOf(data['uploadTotal']),
      down: totalOf(data['downloadTotal']),
    );
  }
}
