import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'models.dart';
import 'portal_api.dart';
import 'sha256.dart';

/// In-app update: download the new build from 02yun.top (the only host
/// ever contacted, with the login token), verify its SHA-256 against
/// what /api/client/me reported, then hand it to the system installer
/// (Android) or run the Inno Setup installer (Windows).
///
/// Nothing is installed when the hash does not match.

/// Cancellation handle for [Updater.download] (P1-17). Calling
/// [cancel] aborts the transfer promptly, deletes the partial file
/// and makes the download future throw 已取消下载.
class UpdateDownloadCancel {
  bool _cancelled = false;
  void Function()? _onCancel;
  bool get cancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _onCancel?.call();
  }
}

/// Guards a dialog against being popped twice: the first
/// [tryClose] wins, later calls are no-ops. A second pop would
/// remove the page underneath the dialog (update-failure black
/// screen, P1-1).
class DialogGuard {
  bool _open = true;
  bool get isOpen => _open;
  bool tryClose() {
    if (!_open) return false;
    _open = false;
    return true;
  }
}

class Updater {
  static const _channel = MethodChannel('com.portal02.cloud/update');

  /// Mirror path for the update: the domestic mirror endpoint on
  /// 02yun.top, which 302-redirects (signed, short-lived) to the
  /// Huawei mirror. Null when the download path is not a plain
  /// /downloads/<file> name.
  static String? mirrorPathFor(ClientUpdate update) {
    final name = update.downloadPath.split('/').last;
    if (!update.downloadPath.startsWith('/downloads/') ||
        name.isEmpty ||
        name.contains('..')) {
      return null;
    }
    return '/download-mirror/$name';
  }

  /// Download [update] to a temp file, reporting (received, total)
  /// bytes. Tries the domestic mirror first (in-app update over the
  /// Singapore path was painfully slow), then falls back to the
  /// original /downloads/ path on any mirror failure. The mirror is
  /// plain HTTP, so SHA-256 verification is mandatory either way and
  /// a mismatch never installs — it triggers the fallback instead.
  /// Throws [PortalException] with a plain-language message on
  /// failure; the partial/mismatched file is deleted.
  static Future<File> download(
    String token,
    ClientUpdate update, {
    required void Function(int received, int total) onProgress,
    UpdateDownloadCancel? cancel,
    http.Client? clientOverride,
  }) async {
    if (!update.canInstallInApp) {
      throw PortalException('这次更新需要在 02yun.top 网站上下载安装');
    }
    final ext = Platform.isWindows ? 'exe' : 'apk';
    final file = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      '02cloud-update-${update.version}.$ext',
    );
    final client = clientOverride ?? http.Client();
    // Abort promptly on cancel even if the stream stalls: closing
    // the client breaks the in-flight request.
    cancel?._onCancel = () => client.close();
    try {
      final mirrorPath = mirrorPathFor(update);
      if (mirrorPath != null) {
        try {
          return await _downloadFrom(
            client,
            Uri.parse('${PortalApi.baseUrl}$mirrorPath'),
            token: token,
            update: update,
            file: file,
            onProgress: onProgress,
            cancel: cancel,
          );
        } on PortalException catch (e) {
          // Auth expiry and user cancel are not mirror failures.
          if (e.status == 401 || (cancel?.cancelled ?? false)) {
            rethrow;
          }
          // Mirror failed (network, hash mismatch, incomplete):
          // fall through to the Singapore origin below.
          onProgress(0, update.size);
        }
      }
      return await _downloadFrom(
        client,
        Uri.parse('${PortalApi.baseUrl}${update.downloadPath}'),
        token: token,
        update: update,
        file: file,
        onProgress: onProgress,
        cancel: cancel,
      );
    } finally {
      cancel?._onCancel = null;
      if (clientOverride == null) client.close();
    }
  }

  /// One download attempt from [uri] (02yun.top, Bearer token).
  /// Redirects are followed manually so the login token is never
  /// forwarded to the mirror host: the 302 target is fetched without
  /// the Authorization header. Verifies size + SHA-256 before
  /// returning; deletes the file and throws on any failure.
  static Future<File> _downloadFrom(
    http.Client client,
    Uri uri, {
    required String token,
    required ClientUpdate update,
    required File file,
    required void Function(int received, int total) onProgress,
    UpdateDownloadCancel? cancel,
  }) async {
    IOSink? sink;
    StreamSubscription<List<int>>? sub;
    try {
      if (cancel?.cancelled ?? false) {
        throw PortalException('已取消下载');
      }
      var resp = await _get(client, uri, token: token);
      // Follow up to 3 redirects manually, dropping the token as
      // soon as we leave 02yun.top (mirror is plain HTTP).
      var hops = 0;
      while (resp.statusCode >= 300 &&
          resp.statusCode < 400 &&
          resp.headers['location'] != null &&
          hops < 3) {
        final location = resp.headers['location']!;
        await resp.stream.drain<void>().catchError((_) {});
        final next = uri.resolve(location);
        resp = await _get(
          client,
          next,
          token: next.host == uri.host && next.scheme == uri.scheme
              ? token
              : null,
        );
        uri = next;
        hops++;
      }
      if (cancel?.cancelled ?? false) {
        throw PortalException('已取消下载');
      }
      if (resp.statusCode == 401) {
        throw PortalException('登录已过期，请重新登录后再更新', 401);
      }
      if (resp.statusCode != 200) {
        throw PortalException('下载失败（${resp.statusCode}），请稍后再试');
      }
      final total = resp.contentLength != null && resp.contentLength! > 0
          ? resp.contentLength!
          : update.size;
      sink = file.openWrite();
      final hash = Sha256();
      var received = 0;
      final done = Completer<void>();
      sub = resp.stream
          .timeout(const Duration(seconds: 60))
          .listen(
            (chunk) {
              if (cancel?.cancelled ?? false) return;
              sink!.add(chunk);
              hash.add(chunk);
              received += chunk.length;
              onProgress(received, total);
            },
            onError: (Object e) {
              if (!done.isCompleted) done.completeError(e);
            },
            onDone: () {
              if (!done.isCompleted) done.complete();
            },
            cancelOnError: true,
          );
      // Wake up immediately when the user cancels, even mid-stall.
      final prevOnCancel = cancel?._onCancel;
      if (cancel != null) {
        cancel._onCancel = () {
          prevOnCancel?.call();
          unawaited(sub?.cancel() ?? Future<void>.value());
          if (!done.isCompleted) {
            done.completeError(PortalException('已取消下载'));
          }
        };
      }
      try {
        await done.future;
      } finally {
        if (cancel != null) cancel._onCancel = prevOnCancel;
      }
      if (cancel?.cancelled ?? false) {
        throw PortalException('已取消下载');
      }
      await sink.flush();
      await sink.close();
      sink = null;
      if (update.size > 0 && received != update.size) {
        throw PortalException('下载不完整，已取消安装，请重新点更新试一次');
      }
      if (hash.digestHex() != update.sha256) {
        throw PortalException('下载的文件对不上，已取消安装，请重新点更新试一次');
      }
      return file;
    } on PortalException {
      await _deleteQuietly(file, sink);
      rethrow;
    } on TimeoutException {
      await _deleteQuietly(file, sink);
      throw PortalException('下载超时，请检查网络后重新点更新');
    } catch (_) {
      await _deleteQuietly(file, sink);
      if (cancel?.cancelled ?? false) {
        throw PortalException('已取消下载');
      }
      throw PortalException('下载失败，请检查网络后重新点更新');
    } finally {
      await sub?.cancel();
    }
  }

  static Future<http.StreamedResponse> _get(
    http.Client client,
    Uri uri, {
    String? token,
  }) {
    final req = http.Request('GET', uri)..followRedirects = false;
    if (token != null) req.headers['Authorization'] = 'Bearer $token';
    return client.send(req).timeout(const Duration(seconds: 30));
  }

  static Future<void> _deleteQuietly(File file, IOSink? sink) async {
    try {
      await sink?.close();
    } catch (_) {}
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  // ------------------------------------------------------------ Android

  /// Whether Android currently allows this app to install packages
  /// (the per-app "允许安装未知应用" switch). Always true pre-Oreo.
  static Future<bool> androidCanInstall() async {
    if (!Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('canInstall') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Open the system settings page for the install-unknown-apps switch.
  static Future<void> androidOpenInstallSettings() async {
    try {
      await _channel.invokeMethod<void>('openInstallSettings');
    } catch (_) {}
  }

  /// Verify the downloaded APK really is a newer build of this app:
  /// same package name, higher versionCode, and signed with the same
  /// certificate as the running app. Throws [PortalException] (and
  /// the caller deletes the file) when anything does not match, so a
  /// swapped server file cannot slip through on hash alone.
  static Future<void> androidVerifyApk(File apk) async {
    try {
      await _channel.invokeMethod<void>('verifyApk', {'path': apk.path});
    } on PlatformException catch (e) {
      throw PortalException(e.message ?? '下载的安装包对不上，已取消安装');
    }
  }

  /// Hand the verified APK to the Android system installer UI.
  static Future<void> androidInstall(File apk) async {
    try {
      await _channel.invokeMethod<void>('installApk', {'path': apk.path});
    } on PlatformException catch (e) {
      throw PortalException(e.message ?? '打不开系统安装界面，请到 02yun.top 网站下载安装');
    }
  }

  // ------------------------------------------------------------ Windows

  /// True when running from the Inno Setup install (uninstaller sits
  /// next to the exe). The portable zip has no uninstaller, so in-app
  /// update cannot replace it in place.
  static bool windowsIsInstalled() {
    if (!Platform.isWindows) return false;
    final dir = File(Platform.resolvedExecutable).parent.path;
    return File('$dir${Platform.pathSeparator}unins000.exe').existsSync();
  }

  /// Start the downloaded Inno Setup installer silently; it stops any
  /// running copy, replaces files in place and relaunches the app
  /// (see installer/02cloud.iss [Run] section). The caller must
  /// disconnect and exit right after this returns.
  /// Installer log path, so a silent-install failure leaves a
  /// trace the user/admin can look at.
  static String get windowsInstallerLogPath =>
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      '02cloud-install.log';

  static Future<void> windowsLaunchInstaller(File setup) async {
    await Process.start(setup.path, [
      '/SILENT',
      '/SUPPRESSMSGBOXES',
      '/NORESTART',
      '/LOG=$windowsInstallerLogPath',
    ], mode: ProcessStartMode.detached);
  }
}
