import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// Dart side of the Windows runner platform channel
/// (windows/runner/platform_channel.cpp). Everything Windows-specific
/// that needs Win32 — elevation, system proxy, tray, autostart — goes
/// through here; no extra pub dependencies. DPAPI token encryption
/// reuses the shared `com.portal02.cloud/secure` channel implemented
/// in the runner, so storage.dart needs no platform branches.
///
/// All methods are safe no-ops / defaults off Windows.
class WindowsPlatform {
  WindowsPlatform._();
  static final WindowsPlatform instance = WindowsPlatform._();

  static const _channel = MethodChannel('com.portal02.cloud/windows');

  static bool get isWindows => Platform.isWindows;

  final _trayActions = StreamController<String>.broadcast();

  /// Tray menu actions from the runner: 'connect' | 'disconnect' |
  /// 'quit'. ('show' is handled natively by the runner.)
  Stream<String> get trayActions => _trayActions.stream;

  bool _handlerInstalled = false;

  /// Install the incoming-call handler (tray actions). Call once at
  /// app start on Windows.
  void installHandler() {
    if (!isWindows || _handlerInstalled) return;
    _handlerInstalled = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'trayAction') {
        final args = call.arguments;
        final action = args is Map ? args['action'] : null;
        if (action is String) _trayActions.add(action);
      }
      return null;
    });
  }

  Future<T?> _invoke<T>(String method, [Map<String, Object?>? args]) async {
    if (!isWindows) return null;
    try {
      return await _channel.invokeMethod<T>(method, args);
    } catch (_) {
      return null;
    }
  }

  /// True when this process runs with an elevated (administrator)
  /// token — TUN creation then needs no UAC prompt.
  Future<bool> isElevated() async => await _invoke<bool>('isElevated') ?? false;

  /// Launch [exe] elevated via ShellExecuteEx "runas" (UAC prompt).
  /// Returns the new process id, or throws [ElevationDeclined] when the
  /// user declines the prompt (ERROR_CANCELLED) and [CoreLaunchError]
  /// for other failures. Used to start our own exe in --core-helper
  /// mode, which supervises sing-box (see docs/windows-plan.md).
  Future<int> launchElevated(
    String exe,
    List<String> args, {
    String? workingDirectory,
  }) async {
    if (!isWindows) throw const CoreLaunchError('not windows');
    try {
      final pid = await _channel.invokeMethod<int>('launchElevated', {
        'exe': exe,
        'args': args,
        'cwd': workingDirectory,
      });
      if (pid == null || pid <= 0) {
        throw const CoreLaunchError('提权启动失败');
      }
      return pid;
    } on PlatformException catch (e) {
      if (e.code == 'cancelled') throw const ElevationDeclined();
      throw CoreLaunchError(e.message ?? '提权启动失败');
    }
  }

  Future<bool> isProcessAlive(int pid) async =>
      await _invoke<bool>('isProcessAlive', {'pid': pid}) ?? false;

  /// Terminate a process we own. Fails (returns false) for an elevated
  /// process when we are not elevated — the helper stop-file is the
  /// normal path for those.
  Future<bool> killProcess(int pid) async =>
      await _invoke<bool>('killProcess', {'pid': pid}) ?? false;

  /// Assign a child core process (system-proxy mode sing-box.exe) to a
  /// runner-owned Job Object with JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE so
  /// it is automatically terminated even if the app crashes or logs off.
  Future<bool> attachCoreJob(int pid) async =>
      await _invoke<bool>('attachCoreJob', {'pid': pid}) ?? false;

  /// Register the active config.json path with the runner so native
  /// shutdown/WM_ENDSESSION can wipe node credentials if Dart cannot.
  Future<void> setConfigFile(String? path) =>
      _invoke<void>('setConfigFile', {'path': path});

  // ---------------------------------------------------------- system proxy
  /// Current WinINET per-user proxy settings.
  Future<({bool enabled, String server, String override})>
  getSystemProxy() async {
    final r = await _invoke<Map<dynamic, dynamic>>('getSystemProxy');
    return (
      enabled: r?['enabled'] == true,
      server: r?['server'] is String ? r!['server'] as String : '',
      override: r?['override'] is String ? r!['override'] as String : '',
    );
  }

  Future<bool> setSystemProxy({
    required bool enabled,
    required String server,
    required String override,
  }) async =>
      await _invoke<bool>('setSystemProxy', {
        'enabled': enabled,
        'server': server,
        'override': override,
      }) ??
      false;

  /// Tell the runner where the proxy guard-state file lives so it can
  /// restore the previous proxy values itself if the window is
  /// destroyed / the session ends while we still own the system proxy
  /// (Dart-side restore is the normal path; next-startup check covers
  /// hard crashes).
  Future<void> setProxyGuardFile(String? path) =>
      _invoke<void>('setProxyGuardFile', {'path': path});

  // --------------------------------------------------------------- tray
  Future<void> setTrayState({
    required bool connected,
    required String tooltip,
  }) => _invoke<void>('setTrayState', {
    'connected': connected,
    'tooltip': tooltip,
  });

  /// When true, the window close button hides to tray instead of
  /// quitting (tray menu 退出 still quits for real).
  Future<void> setCloseToTray(bool enabled) =>
      _invoke<void>('setCloseToTray', {'enabled': enabled});

  Future<void> showWindow() => _invoke<void>('showWindow');

  /// Quit the app for real (runner posts WM_QUIT after restoring any
  /// guarded proxy state).
  Future<void> exitApp() => _invoke<void>('exitApp');

  // ----------------------------------------------------------- autostart
  /// HKCU Run-key autostart ("02Cloud" value, launches with
  /// --minimized so it starts in the tray).
  Future<bool> autostartEnabled() async =>
      await _invoke<bool>('getAutostart') ?? false;

  Future<bool> setAutostart(bool enabled) async =>
      await _invoke<bool>('setAutostart', {'enabled': enabled}) ?? false;
}

class ElevationDeclined implements Exception {
  const ElevationDeclined();
  @override
  String toString() => '用户取消了管理员授权';
}

class CoreLaunchError implements Exception {
  final String message;
  const CoreLaunchError(this.message);
  @override
  String toString() => message;
}
