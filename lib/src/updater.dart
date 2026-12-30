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
class Updater {
  static const _channel = MethodChannel('com.portal02.cloud/update');

  /// Download [update] to a temp file, reporting (received, total)
  /// bytes. Throws [PortalException] with a plain-language message on
  /// any failure; the partial/mismatched file is deleted.
  static Future<File> download(
    String token,
    ClientUpdate update, {
    required void Function(int received, int total) onProgress,
  }) async {
    if (!update.canInstallInApp) {
      throw PortalException('这次更新需要在 02yun.top 网站上下载安装');
    }
    final uri = Uri.parse('${PortalApi.baseUrl}${update.downloadPath}');
    final ext = Platform.isWindows ? 'exe' : 'apk';
    final file = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      '02cloud-update-${update.version}.$ext',
    );
    final client = http.Client();
    IOSink? sink;
    try {
      final req = http.Request('GET', uri)
        ..headers['Authorization'] = 'Bearer $token';
      final resp = await client.send(req).timeout(const Duration(seconds: 30));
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
      await for (final chunk in resp.stream.timeout(
        const Duration(seconds: 60),
      )) {
        sink.add(chunk);
        hash.add(chunk);
        received += chunk.length;
        onProgress(received, total);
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
      throw PortalException('下载失败，请检查网络后重新点更新');
    } finally {
      client.close();
    }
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
  static Future<void> windowsLaunchInstaller(File setup) async {
    await Process.start(setup.path, const [
      '/SILENT',
      '/SUPPRESSMSGBOXES',
      '/NORESTART',
    ], mode: ProcessStartMode.detached);
  }
}
