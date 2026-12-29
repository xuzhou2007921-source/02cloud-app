import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'config_gen.dart';

enum CoreState { stopped, starting, running, stopping, error }

/// Abstraction over the proxy core so Android (libbox in-process) and
/// Windows (sing-box subprocess, phase 2) share the UI/logic. Control
/// plane (selector, latency, traffic) goes through the core's Clash API
/// on both platforms.
abstract class ProxyCore {
  Stream<CoreState> get stateStream;
  CoreState get state;
  Future<void> start(String configJson);
  Future<void> stop();
}

/// Android implementation: talks to Kotlin VpnService + libbox over a
/// MethodChannel/EventChannel pair (see android/.../MainActivity.kt,
/// CloudVpnService.kt).
class AndroidCore implements ProxyCore {
  static const _method = MethodChannel('com.portal02.cloud/core');
  static const _events = EventChannel('com.portal02.cloud/core_state');

  CoreState _state = CoreState.stopped;
  final _controller = StreamController<CoreState>.broadcast();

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
    _state = s;
    _controller.add(s);
  }

  @override
  Stream<CoreState> get stateStream => _controller.stream;
  @override
  CoreState get state => _state;

  Future<void> refreshState() async {
    try {
      final s = await _method.invokeMethod<String>('state');
      _set(switch (s) {
        'starting' => CoreState.starting,
        'running' => CoreState.running,
        'stopping' => CoreState.stopping,
        'error' => CoreState.error,
        _ => CoreState.stopped,
      });
    } catch (_) {}
  }

  /// Returns true when VPN permission is granted (may show system dialog).
  Future<bool> prepareVpn() async =>
      await _method.invokeMethod<bool>('prepareVpn') ?? false;

  @override
  Future<void> start(String configJson) async {
    _set(CoreState.starting);
    try {
      await _method.invokeMethod('start', {'config': configJson});
    } on PlatformException catch (e) {
      _set(CoreState.error);
      throw CoreException(e.message ?? '启动失败');
    }
  }

  @override
  Future<void> stop() async {
    _set(CoreState.stopping);
    try {
      await _method.invokeMethod('stop');
    } catch (_) {}
    _set(CoreState.stopped);
  }

  /// Directory (app-private) where bundled rule-sets were extracted by
  /// the platform layer; null when unavailable.
  Future<String?> ruleSetDir() async {
    try {
      return await _method.invokeMethod<String>('ruleSetDir');
    } catch (_) {
      return null;
    }
  }

  Future<String?> logFilePath() async {
    try {
      return await _method.invokeMethod<String>('logFilePath');
    } catch (_) {
      return null;
    }
  }

  /// Recent sanitized core logs (native + sing-box), safe to copy/share.
  Future<String> fetchLogs() async {
    try {
      final raw = await _method.invokeMethod<String>('logs') ?? '';
      return sanitizeLog(raw);
    } catch (_) {
      return '';
    }
  }

  Future<void> clearLogs() async {
    try {
      await _method.invokeMethod('clearLogs');
    } catch (_) {}
  }

  Future<String?> lastError() async {
    try {
      final e = await _method.invokeMethod<String>('lastError');
      return e == null ? null : sanitizeLog(e);
    } catch (_) {
      return null;
    }
  }
}

/// Strip credentials/tokens/UUIDs/node addresses from log text before
/// showing or copying it. Native side sanitizes too; this is belt and
/// braces for anything that reaches Dart.
String sanitizeLog(String raw) {
  var s = raw;
  s = s.replaceAll(RegExp(r'Bearer\s+\S+', caseSensitive: false), 'Bearer ***');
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
  s = s.replaceAllMapped(RegExp(r'[A-Za-z0-9_\-+/=]{32,}'), (m) {
    final v = m[0]!;
    final mixed =
        v.contains(RegExp(r'[0-9]')) && v.contains(RegExp(r'[A-Za-z]'));
    return mixed ? '***' : v;
  });
  return s;
}

class CoreException implements Exception {
  final String message;
  CoreException(this.message);
  @override
  String toString() => message;
}

/// Clash-API control client (selector switching, urltest latency,
/// traffic totals). Works against sing-box on Android and Windows.
class ClashApi {
  final String secret;
  final http.Client _client = http.Client();
  ClashApi(this.secret);

  static String newSecret() {
    final r = Random.secure();
    return List.generate(24, (_) => r.nextInt(16).toRadixString(16)).join();
  }

  Uri _uri(String path) =>
      Uri.parse('http://127.0.0.1:${SingBoxConfig.clashApiPort}$path');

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

  /// Current selector choice + per-node latency history (ms, null =
  /// untested/timeout).
  Future<({String? current, Map<String, int?> latency})> proxies() async {
    final r = await _client
        .get(_uri('/proxies'), headers: _headers)
        .timeout(const Duration(seconds: 5));
    if (r.statusCode != 200) throw CoreException('核心控制接口异常');
    final data = (jsonDecode(utf8.decode(r.bodyBytes)) as Map)
        .cast<String, dynamic>();
    final proxies = ((data['proxies'] as Map?) ?? const {});
    String? current;
    final latency = <String, int?>{};
    proxies.forEach((name, raw) {
      final p = (raw as Map).cast<String, dynamic>();
      if (name == SingBoxConfig.selectorTag) {
        current = p['now'] as String?;
      }
      final history = (p['history'] as List?) ?? const [];
      if (history.isNotEmpty) {
        final delay = ((history.last as Map)['delay'] as num?)?.toInt();
        latency[name as String] = (delay == null || delay <= 0) ? null : delay;
      }
    });
    return (current: current, latency: latency);
  }

  Future<void> select(String name) async {
    final r = await _client
        .put(
          _uri('/proxies/${Uri.encodeComponent(SingBoxConfig.selectorTag)}'),
          headers: _headers,
          body: jsonEncode({'name': name}),
        )
        .timeout(const Duration(seconds: 5));
    if (r.statusCode != 204 && r.statusCode != 200) {
      throw CoreException('切换节点失败');
    }
  }

  /// Trigger urltest for the auto group; returns name -> delay ms.
  Future<Map<String, int?>> testLatency() async {
    final r = await _client
        .get(
          _uri(
            '/group/${Uri.encodeComponent(SingBoxConfig.autoTag)}/delay'
            '?url=${Uri.encodeComponent('https://www.gstatic.com/generate_204')}'
            '&timeout=5000',
          ),
          headers: _headers,
        )
        .timeout(const Duration(seconds: 8));
    if (r.statusCode != 200) throw CoreException('延迟测试失败');
    final data = (jsonDecode(utf8.decode(r.bodyBytes)) as Map)
        .cast<String, dynamic>();
    return data.map((k, v) {
      final d = (v as num?)?.toInt();
      return MapEntry(k, (d == null || d <= 0) ? null : d);
    });
  }

  Future<({int up, int down})> trafficTotals() async {
    final r = await _client
        .get(_uri('/connections'), headers: _headers)
        .timeout(const Duration(seconds: 5));
    if (r.statusCode != 200) return (up: 0, down: 0);
    final data = (jsonDecode(utf8.decode(r.bodyBytes)) as Map)
        .cast<String, dynamic>();
    return (
      up: (data['uploadTotal'] as num?)?.toInt() ?? 0,
      down: (data['downloadTotal'] as num?)?.toInt() ?? 0,
    );
  }
}
