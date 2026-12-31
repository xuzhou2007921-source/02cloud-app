import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show rootBundle;

import 'config_gen.dart';
import 'sha256.dart';
import 'core.dart';
import 'windows_platform.dart';

/// Windows implementation of [ProxyCore]: runs the official sing-box.exe
/// as a subprocess next to the app exe.
///
/// Modes (preference from 我的 → 连接模式， default 自动）:
/// - TUN (preferred): sing-box creates the wintun adapter + routes.
///   Needs administrator elevation, so the core is supervised by our
///   own exe relaunched elevated in `--core-helper` mode (UAC prompt
///   once per connect; no prompt when the app already runs elevated).
///   The helper owns the sing-box process so it can stop it gracefully
///   (Ctrl+Break) on request via a stop-file — an unelevated app cannot
///   terminate an elevated process directly. It also kills the core if
///   the app dies, so a crash never leaves a tunnel behind.
/// - System proxy (fallback when UAC is declined, or forced in
///   settings): sing-box runs unelevated with a `mixed` inbound on
///   127.0.0.1 and the app points the WinINET system proxy at it,
///   restoring the user's previous values exactly on disconnect/exit.
///   A guard file + startup recovery covers crashes.
///
/// Control plane is the same Clash API as Android. See
/// docs/windows-plan.md for the full design.
class WindowsCore implements ProxyCore {
  /// Returns 'auto' | 'tun' | 'proxy' (storage-backed, read per start).
  final String Function() modePreference;

  WindowsCore({required this.modePreference});

  CoreState _state = CoreState.stopped;
  final _controller = StreamController<CoreState>.broadcast();

  int _clashPort = SingBoxConfig.clashApiPort;
  InboundKind? _activeKind;
  String? _lastError;

  /// Direct child processes (system-proxy core, unelevated helper).
  Process? _coreProcess;
  Process? _helperProcess;
  int? _helperPid;
  int? _corePid;
  bool _coreExited = false;

  /// True when the last start wanted TUN but UAC was declined and
  /// we fell back to system proxy. AppState surfaces this loudly;
  /// the fallback must never be silent (Windows P1-3).
  bool fellBackToSystemProxy = false;
  Timer? _monitor;

  /// System-proxy ownership (proxy mode only).
  String? _ourProxyServer;

  void _set(CoreState s) {
    // 308: same-state repeats are not re-emitted (watchdog/timer
    // resets in listeners), matching AndroidCore.
    if (s == _state) return;
    _state = s;
    _controller.add(s);
  }

  int _logBytesSinceRotateCheck = 0;

  @override
  Stream<CoreState> get stateStream => _controller.stream;
  @override
  CoreState get state => _state;
  @override
  int get clashPort => _clashPort;
  @override
  String? get transportLabel => switch ((_state, _activeKind)) {
    (CoreState.running, InboundKind.windowsTun) => 'TUN',
    (CoreState.running, InboundKind.windowsProxy) => '系统代理',
    _ => null,
  };

  // ------------------------------------------------------------- paths
  Directory get _exeDir => File(Platform.resolvedExecutable).parent;

  Directory get _supportDir {
    final appData = Platform.environment['APPDATA'];
    final base = (appData != null && appData.isNotEmpty)
        ? Directory('$appData\\02Cloud')
        : Directory('${_exeDir.path}\\02Cloud-data');
    return base;
  }

  File get _configFile => File('${_supportDir.path}\\config.json');
  File get _pidFile => File('${_supportDir.path}\\core.pid');
  File get _stopFile => File('${_supportDir.path}\\core.stop');
  File get _exitFile => File('${_supportDir.path}\\core.exit');
  File get _guardFile => File('${_supportDir.path}\\proxy_guard.json');
  File get _logFile => File('${_supportDir.path}\\logs\\core.log');

  Future<void> _ensureDirs() async {
    await Directory('${_supportDir.path}\\logs').create(recursive: true);
    await Directory('${_supportDir.path}\\rules').create(recursive: true);
  }

  /// Locate sing-box.exe: next to the app exe in release/installer
  /// layout, `core\` subdir, or the repo `windows\core\` in dev.
  File? _findCoreExe() {
    final candidates = [
      '${_exeDir.path}\\sing-box.exe',
      '${_exeDir.path}\\core\\sing-box.exe',
      '${Directory.current.path}\\windows\\core\\sing-box.exe',
      '${_exeDir.path}\\..\\..\\..\\..\\windows\\core\\sing-box.exe',
    ];
    for (final c in candidates) {
      final f = File(c);
      if (f.existsSync()) return f;
    }
    return null;
  }

  @override
  Future<bool> prepare() async => true;

  // ------------------------------------------------------------ start
  @override
  Future<void> start(
    ConfigBuilder buildConfig, {
    required String clashSecret,
  }) async {
    if (_state == CoreState.running || _state == CoreState.starting) return;
    if (_state == CoreState.stopping) {
      throw CoreException('上一个连接还没停干净，请稍等再连接');
    }
    fellBackToSystemProxy = false;
    _set(CoreState.starting);
    _lastError = null;
    try {
      await _ensureDirs();
      final coreExe = _findCoreExe();
      if (coreExe == null) {
        throw CoreException('连接程序不见了，请重新安装 02 云');
      }
      await _rotateLog();
      _clashPort = await _probePort(SingBoxConfig.clashApiPort, fallbacks: 8);
      final pref = modePreference();
      if (pref == 'proxy') {
        await _startProxy(buildConfig, clashSecret, coreExe);
      } else {
        try {
          await _startTun(buildConfig, clashSecret, coreExe);
        } on ElevationDeclined {
          if (pref == 'tun') {
            throw CoreException(
              '这种连接方式需要你授权，刚才点了「否」，已取消连接',
              kind: CoreErrorKind.userCancelled,
            );
          }
          _appendLog('UAC declined; falling back to system-proxy mode');
          fellBackToSystemProxy = true;
          await _startProxy(buildConfig, clashSecret, coreExe);
        }
      }
      _set(CoreState.running);
      _startMonitor();
    } on CoreException catch (e) {
      _lastError = e.message;
      await _cleanupAfterFailure();
      _set(CoreState.error);
      rethrow;
    } catch (e) {
      _lastError = sanitizeLog('$e');
      await _cleanupAfterFailure();
      _set(CoreState.error);
      throw CoreException(_lastError!);
    }
  }

  Future<void> _startTun(
    ConfigBuilder buildConfig,
    String clashSecret,
    File coreExe,
  ) async {
    final plan = StartPlan(
      inbound: InboundKind.windowsTun,
      clashPort: _clashPort,
    );
    await _writeConfig(buildConfig(plan));
    await WindowsPlatform.instance.setConfigFile(_configFile.path);
    await _checkConfig(coreExe);
    for (final f in [_pidFile, _stopFile, _exitFile]) {
      if (await f.exists()) await f.delete();
    }
    final helperArgs = [
      '--core-helper',
      '--exe',
      coreExe.path,
      '--config',
      _configFile.path,
      '--workdir',
      _supportDir.path,
      '--pidfile',
      _pidFile.path,
      '--stopfile',
      _stopFile.path,
      '--exitfile',
      _exitFile.path,
      '--parent',
      '$pid',
    ];
    _coreExited = false;
    if (await WindowsPlatform.instance.isElevated()) {
      _helperProcess = await Process.start(
        Platform.resolvedExecutable,
        helperArgs,
        workingDirectory: _supportDir.path,
      );
      _helperPid = _helperProcess!.pid;
      _drain(_helperProcess!);
      unawaited(
        _helperProcess!.exitCode.then((_) {
          _coreExited = true;
        }),
      );
    } else {
      // Throws ElevationDeclined when the user says no to UAC.
      _helperPid = await WindowsPlatform.instance.launchElevated(
        Platform.resolvedExecutable,
        helperArgs,
        workingDirectory: _supportDir.path,
      );
    }
    _activeKind = InboundKind.windowsTun;
    await _waitReady(clashSecret, const Duration(seconds: 25));
  }

  Future<void> _startProxy(
    ConfigBuilder buildConfig,
    String clashSecret,
    File coreExe,
  ) async {
    final mixedPort = await _probePort(
      SingBoxConfig.mixedPort,
      fallbacks: 0,
      extra: const [17890],
    );
    final plan = StartPlan(
      inbound: InboundKind.windowsProxy,
      mixedPort: mixedPort,
      clashPort: _clashPort,
    );
    await _writeConfig(buildConfig(plan));
    await WindowsPlatform.instance.setConfigFile(_configFile.path);
    await _checkConfig(coreExe);
    _coreExited = false;
    _coreProcess = await Process.start(coreExe.path, [
      'run',
      '-c',
      _configFile.path,
      '-D',
      _supportDir.path,
    ], workingDirectory: _supportDir.path);
    _corePid = _coreProcess!.pid;
    // Record core.pid and bind to a Job Object so crashes/closes never
    // leave an orphan sing-box.exe holding the local port.
    try {
      await _pidFile.writeAsString('${_corePid!}');
    } catch (_) {}
    await WindowsPlatform.instance.attachCoreJob(_corePid!);
    _captureOutput(_coreProcess!);
    unawaited(
      _coreProcess!.exitCode.then((_) {
        _coreExited = true;
      }),
    );
    _activeKind = InboundKind.windowsProxy;
    await _waitReady(clashSecret, const Duration(seconds: 15));
    await _applySystemProxy(mixedPort);
  }

  /// Poll the Clash API until the core answers; fail fast if the core
  /// process dies first, surfacing the tail of its log.
  Future<void> _waitReady(String clashSecret, Duration timeout) async {
    final api = ClashApi(clashSecret, port: _clashPort);
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      if (await api.ping()) {
        // Learn the core pid in helper mode (for liveness checks).
        _corePid ??= await _readPidFile();
        return;
      }
      if (_coreExited || await _helperGone()) {
        final msg = await _failureMessage('连接没启动起来');
        throw CoreException(
          msg,
          kind: looksLikeRuleSetError(msg)
              ? CoreErrorKind.ruleSetInvalid
              : CoreErrorKind.other,
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    throw CoreException(await _failureMessage('连接启动太久，已取消'));
  }

  Future<bool> _helperGone() async {
    final hp = _helperPid;
    if (hp == null || _helperProcess != null) return false;
    // Elevated helper: give it a moment to write the pid file; if the
    // process is gone and no core pid appeared, it failed to launch.
    if (await WindowsPlatform.instance.isProcessAlive(hp)) return false;
    return await _readPidFile() == null;
  }

  Future<int?> _readPidFile() async {
    try {
      if (!await _pidFile.exists()) return null;
      return int.tryParse((await _pidFile.readAsString()).trim());
    } catch (_) {
      return null;
    }
  }

  Future<String> _failureMessage(String prefix) async {
    final tail = await _logTail(lines: 6);
    final cleaned = sanitizeLog(tail).trim();
    return cleaned.isEmpty ? prefix : '$prefix：$cleaned';
  }

  // ------------------------------------------------------------- stop
  @override
  Future<void> stop() async {
    if (_state == CoreState.stopped) return;
    _set(CoreState.stopping);
    _monitor?.cancel();
    // Restore the system proxy first so apps never point at a dead
    // local core, even briefly.
    await _restoreSystemProxy();
    final stopped = await _stopCoreProcesses();
    if (!stopped) {
      // 308: never fake stopped while an elevated core is still
      // alive; AppState reads the native state and says so.
      _lastError = '连接还没停干净，请再点一次断开';
      throw CoreException(_lastError!);
    }
    await _deleteRuntimeFiles();
    _activeKind = null;
    _set(CoreState.stopped);
  }

  /// Returns false when a core/helper process is still alive
  /// after every stop attempt (elevated core we cannot kill).
  Future<bool> _stopCoreProcesses() async {
    if (_helperPid != null) {
      // Ask the helper to stop sing-box gracefully (Ctrl+Break). This
      // is the only reliable path for an elevated core.
      try {
        await _stopFile.writeAsString('stop');
      } catch (_) {}
      final deadline = DateTime.now().add(const Duration(seconds: 6));
      while (DateTime.now().isBefore(deadline)) {
        final helperAlive = _helperProcess != null
            ? !_coreExited
            : await WindowsPlatform.instance.isProcessAlive(_helperPid!);
        if (!helperAlive) break;
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      // Last resorts (only work when not elevated / same integrity).
      if (_corePid != null) {
        await WindowsPlatform.instance.killProcess(_corePid!);
      }
      _helperProcess?.kill();
    }
    _coreProcess?.kill();
    // Verify death instead of assuming it (308).
    var alive = false;
    final corePid = _corePid;
    final helperPid = _helperPid;
    if (_coreProcess != null) {
      alive = !_coreExited;
      if (alive) {
        try {
          await _coreProcess!.exitCode.timeout(const Duration(seconds: 2));
          alive = false;
        } catch (_) {}
      }
    } else if (corePid != null) {
      alive = await WindowsPlatform.instance.isProcessAlive(corePid);
    }
    if (!alive && helperPid != null && _helperProcess == null) {
      // Helper may linger briefly after the core dies; only the
      // core holding TUN/ports matters for a truthful stop.
      alive = false;
    }
    if (alive) return false;
    _coreProcess = null;
    _helperProcess = null;
    _helperPid = null;
    _corePid = null;
    return true;
  }

  Future<void> _cleanupAfterFailure() async {
    _monitor?.cancel();
    try {
      await _stopCoreProcesses();
    } catch (_) {}
    try {
      await _restoreSystemProxy();
    } catch (_) {}
    await _deleteRuntimeFiles();
    _activeKind = null;
  }

  Future<void> _deleteRuntimeFiles() async {
    // config.json carries node credentials — never leave it behind.
    for (final f in [_configFile, _pidFile, _stopFile, _exitFile]) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    await WindowsPlatform.instance.setConfigFile(null);
  }

  @override
  Future<void> clearPersistedConfig() => _deleteRuntimeFiles();

  /// Watch for unexpected core death while running.
  bool _monitorBusy = false;

  void _startMonitor() {
    _monitor?.cancel();
    _monitor = Timer.periodic(const Duration(seconds: 2), (_) async {
      if (_state != CoreState.running || _monitorBusy) return;
      _monitorBusy = true;
      try {
        await _monitorTick();
      } finally {
        _monitorBusy = false;
      }
    });
  }

  Future<void> _monitorTick() async {
    var alive = !_coreExited;
    if (alive && _helperProcess == null && _coreProcess == null) {
      // Elevated helper mode: liveness via pid checks.
      final cp = _corePid ??= await _readPidFile();
      if (cp != null) {
        alive = await WindowsPlatform.instance.isProcessAlive(cp);
      } else if (_helperPid != null) {
        alive = await WindowsPlatform.instance.isProcessAlive(_helperPid!);
      }
    }
    if (!alive && _state == CoreState.running) {
      _monitor?.cancel();
      _lastError = await _failureMessage('连接意外断开了');
      _appendLog('core exited unexpectedly');
      await _restoreSystemProxy();
      await _deleteRuntimeFiles();
      _coreProcess = null;
      _helperProcess = null;
      _helperPid = null;
      _corePid = null;
      _activeKind = null;
      _set(CoreState.error);
    }
  }

  // ------------------------------------------------------- system proxy
  Future<void> _applySystemProxy(int mixedPort) async {
    final platform = WindowsPlatform.instance;
    final previous = await platform.getSystemProxy();
    final ours = '127.0.0.1:$mixedPort';
    // Only treat the existing system proxy as stale-ours if our own
    // guard file recorded that we owned it (never blindly overwrite
    // another app's 127.0.0.1:7890 proxy).
    ({bool enabled, String server, String override}) restore = previous;
    if (previous.enabled && await _guardFile.exists()) {
      try {
        final existingGuard = (jsonDecode(
          await _guardFile.readAsString(),
        ) as Map).cast<String, dynamic>();
        final prevOurs = existingGuard['ours'] as String?;
        if (prevOurs != null && previous.server == prevOurs) {
          restore = (
            enabled: existingGuard['enabled'] == true,
            server: (existingGuard['server'] as String?) ?? '',
            override:
                (existingGuard['override'] as String?) ?? previous.override,
          );
        }
      } catch (_) {}
    }
    _ourProxyServer = ours;
    // Guard file first: runner + next startup can restore from it even
    // if we die right after flipping the registry.
    await _guardFile.writeAsString(
      jsonEncode({
        'enabled': restore.enabled,
        'server': restore.server,
        'override': restore.override,
        'ours': ours,
      }),
    );
    await platform.setProxyGuardFile(_guardFile.path);
    final ok = await platform.setSystemProxy(
      enabled: true,
      server: ours,
      override: restore.override.isNotEmpty
          ? restore.override
          : '<local>;localhost;127.*',
    );
    if (!ok) {
      throw CoreException('设置系统代理没成功，请重试');
    }
    _appendLog('system proxy set to $ours');
  }

  Future<void> _restoreSystemProxy() async {
    final ours = _ourProxyServer;
    if (ours == null && !await _guardFile.exists()) return;
    _ourProxyServer = null;
    await WindowsPlatform.instance.setProxyGuardFile(null);
    await _restoreFromGuard(onlyIfOurs: ours);
  }

  /// Restore previous proxy values recorded in the guard file. When
  /// [onlyIfOurs] is set, only restore if the registry still points at
  /// us (don't clobber a change the user made meanwhile).
  Future<void> _restoreFromGuard({String? onlyIfOurs}) async {
    try {
      if (!await _guardFile.exists()) return;
      final guard = (jsonDecode(await _guardFile.readAsString()) as Map)
          .cast<String, dynamic>();
      final guardOurs = guard['ours'] as String?;
      final current = await WindowsPlatform.instance.getSystemProxy();
      final pointsAtUs =
          current.enabled &&
          (current.server == guardOurs || current.server == onlyIfOurs);
      if (pointsAtUs) {
        await WindowsPlatform.instance.setSystemProxy(
          enabled: guard['enabled'] == true,
          server: (guard['server'] as String?) ?? '',
          override: (guard['override'] as String?) ?? '',
        );
        _appendLog('system proxy restored');
      }
      await _guardFile.delete();
    } catch (_) {}
  }

  // ------------------------------------------------------------ recover
  @override
  Future<void> recoverStaleState() async {
    try {
      await _ensureDirs();
      // Leftover helper/core from a crashed session: the stop-file
      // makes a still-polling helper kill its core and exit.
      final leftoverPid = await _readPidFile();
      if (leftoverPid != null &&
          await WindowsPlatform.instance.isProcessAlive(leftoverPid)) {
        _appendLog('recovering leftover core pid=$leftoverPid');
        try {
          await _stopFile.writeAsString('stop');
        } catch (_) {}
        await Future<void>.delayed(const Duration(seconds: 2));
        await WindowsPlatform.instance.killProcess(leftoverPid);
      }
      await _restoreFromGuard();
      await _deleteRuntimeFiles();
    } catch (_) {}
  }

  // -------------------------------------------------------------- misc
  Future<int> _probePort(
    int preferred, {
    required int fallbacks,
    List<int> extra = const [],
  }) async {
    final candidates = [
      preferred,
      for (var i = 1; i <= fallbacks; i++) preferred + i,
      ...extra,
    ];
    for (final port in candidates) {
      try {
        final socket = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          port,
        );
        await socket.close();
        return port;
      } catch (_) {
        continue;
      }
    }
    return preferred; // let the core report the bind failure
  }

  Future<void> _writeConfig(String json) async {
    await _configFile.writeAsString(json, flush: true);
  }

  /// Validate the generated config with the core itself before
  /// launching (fast, unelevated, catches config errors cleanly).
  Future<void> _checkConfig(File coreExe) async {
    try {
      final r = await Process.run(coreExe.path, [
        'check',
        '-c',
        _configFile.path,
        '-D',
        _supportDir.path,
      ]).timeout(const Duration(seconds: 10));
      if (r.exitCode != 0) {
        final msg = sanitizeLog('${r.stderr}${r.stdout}').trim();
        throw CoreException(
          msg.isEmpty ? '连接设置有问题' : '连接设置有问题：$msg',
          kind: looksLikeRuleSetError(msg)
              ? CoreErrorKind.ruleSetInvalid
              : CoreErrorKind.configInvalid,
        );
      }
    } on CoreException {
      rethrow;
    } catch (_) {
      // Check is best-effort; a real start will surface real errors.
    }
  }

  void _drain(Process p) {
    p.stdout.listen((_) {}, onError: (_) {});
    p.stderr.listen((_) {}, onError: (_) {});
  }

  void _captureOutput(Process p) {
    void onData(List<int> data) {
      try {
        _logFile.writeAsStringSync(
          utf8.decode(data, allowMalformed: true),
          mode: FileMode.append,
        );
        // 308: enforce the log cap during the run too, not only
        // at start — a chatty core could grow the file unbounded.
        _logBytesSinceRotateCheck += data.length;
        if (_logBytesSinceRotateCheck > 256 * 1024) {
          _logBytesSinceRotateCheck = 0;
          unawaited(_rotateLog());
        }
      } catch (_) {}
    }

    p.stdout.listen(onData, onError: (_) {});
    p.stderr.listen(onData, onError: (_) {});
  }

  void _appendLog(String line) {
    try {
      _logFile.writeAsStringSync(
        '${DateTime.now().toIso8601String()} [app] $line\n',
        mode: FileMode.append,
      );
    } catch (_) {}
  }

  /// Read only the last [maxBytes] of the log file (308: never
  /// load the whole file into memory).
  Future<List<int>> _readLogTailBytes(int maxBytes) async {
    final raf = await _logFile.open();
    try {
      final len = await raf.length();
      final start = len > maxBytes ? len - maxBytes : 0;
      await raf.setPosition(start);
      return await raf.read(len - start);
    } finally {
      await raf.close();
    }
  }

  Future<void> _rotateLog() async {
    try {
      if (await _logFile.exists() && await _logFile.length() > 512 * 1024) {
        final tail = await _readLogTailBytes(128 * 1024);
        await _logFile.writeAsBytes(tail, flush: true);
      }
    } catch (_) {}
  }

  Future<String> _logTail({int lines = 200}) async {
    try {
      if (!await _logFile.exists()) return '';
      final bytes = await _readLogTailBytes(64 * 1024);
      final text = utf8.decode(bytes, allowMalformed: true);
      final all = text.split('\n');
      return all.length <= lines
          ? text
          : all.sublist(all.length - lines).join('\n');
    } catch (_) {
      return '';
    }
  }

  @override
  Future<String?> ruleSetDir() async {
    await _ensureDirs();
    // Installer/portable layout ships rules\ next to the exe.
    final shipped = Directory('${_exeDir.path}\\rules');
    if (File('${shipped.path}\\geoip-cn.srs').existsSync() &&
        File('${shipped.path}\\geosite-cn.srs').existsSync()) {
      return shipped.path;
    }
    // Otherwise extract the bundled assets, comparing hashes so a
    // newer app's rule-sets replace old ones and a corrupt or
    // half-written file heals itself (Windows P2-2). Writes are
    // atomic (tmp + rename) so a crash mid-extract cannot leave a
    // truncated .srs that breaks every connect.
    final dir = Directory('${_supportDir.path}\\rules');
    try {
      for (final name in ['geoip-cn.srs', 'geosite-cn.srs']) {
        final target = File('${dir.path}\\$name');
        final data = await rootBundle.load('assets/rules/$name');
        final bytes = data.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        var upToDate = false;
        if (await target.exists()) {
          final existing = await target.readAsBytes();
          upToDate =
              existing.length == bytes.length &&
              (Sha256()..add(existing)).digestHex() ==
                  (Sha256()..add(bytes)).digestHex();
        }
        if (!upToDate) {
          final tmp = File('${target.path}.tmp');
          await tmp.writeAsBytes(bytes, flush: true);
          await tmp.rename(target.path);
        }
      }
      return dir.path;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<String?> logFilePath() async {
    await _ensureDirs();
    return _logFile.path;
  }

  @override
  Future<String> fetchLogs() async => sanitizeLog(await _logTail());

  @override
  Future<void> clearLogs() async {
    try {
      if (await _logFile.exists()) await _logFile.writeAsString('');
    } catch (_) {}
  }

  @override
  Future<String?> lastError() async =>
      _lastError == null ? null : sanitizeLog(_lastError!);
}
