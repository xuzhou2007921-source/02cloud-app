import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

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
  final _listeners = <void Function()>[];
  bool get cancelled => _cancelled;
  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void removeListener(void Function() listener) => _listeners.remove(listener);
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in List.of(_listeners)) {
      listener();
    }
    _listeners.clear();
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
  /// /downloads/ file name.
  static String? mirrorPathFor(ClientUpdate update) {
    final name = update.downloadPath.split('/').last;
    if (!update.downloadPath.startsWith('/downloads/') ||
        name.isEmpty ||
        name.contains('..')) {
      return null;
    }
    return '/download-mirror/$name';
  }

  /// Chunk size for the multi-source download. 1 MiB keeps the
  /// per-chunk redirect overhead (mirror/GitHub 302s) negligible
  /// while still letting fast sources steal work from slow ones.
  static const chunkSize = 1024 * 1024;

  /// Parallel connections across all sources. Measured 2026-12-31:
  /// the domestic mirror caps around 10 Mbps however many
  /// connections, the Singapore origin roughly doubles with many
  /// connections, GitHub gains ~1/3 — so the win is spreading
  /// chunks over sources, not piling onto one.
  static const workerCount = 6;

  /// GitHub Releases URL for this build, or null when the version /
  /// file name do not look like a release asset. The repo is
  /// public; Windows packages are uploaded by CI, the Android APK
  /// is added at release time. A missing asset just 404s and that
  /// source is dropped for the rest of the download. The login
  /// token is never sent to GitHub.
  static Uri? githubUrlFor(ClientUpdate update) {
    final name = update.downloadPath.split('/').last;
    if (!RegExp(r'^\d+\.\d+\.\d+$').hasMatch(update.version) ||
        name.isEmpty ||
        name.contains('..') ||
        name.contains('/')) {
      return null;
    }
    return Uri.parse(
      'https://github.com/xuzhou2007921-source/02cloud-app'
      '/releases/download/v${update.version}/$name',
    );
  }

  /// Sources for the multi-source download, fastest-expected
  /// first: domestic mirror, Singapore origin, GitHub Releases.
  /// Only the two 02yun.top sources carry the login token, and
  /// even there it is dropped on the redirect off-site.
  static List<({String name, Uri uri, bool useToken})> downloadSources(
    ClientUpdate update,
  ) {
    final sources = <({String name, Uri uri, bool useToken})>[];
    final mirrorPath = mirrorPathFor(update);
    if (mirrorPath != null) {
      sources.add((
        name: 'mirror',
        uri: Uri.parse('${PortalApi.baseUrl}$mirrorPath'),
        useToken: true,
      ));
    }
    sources.add((
      name: 'origin',
      uri: Uri.parse('${PortalApi.baseUrl}${update.downloadPath}'),
      useToken: true,
    ));
    final github = githubUrlFor(update);
    if (github != null) {
      sources.add((name: 'github', uri: github, useToken: false));
    }
    return sources;
  }

  /// Download `update` to a temp file, reporting (received, total)
  /// bytes. Multi-source: mirror + origin + GitHub in parallel,
  /// workers dynamically claim 1 MiB chunks (Range requests), a
  /// failing source's chunks are retried on the others, and a
  /// partial download resumes from the chunks already on disk.
  /// The mirror is plain HTTP and GitHub is public, so SHA-256
  /// verification is mandatory and a mismatch never installs.
  /// Throws [PortalException] with a plain-language message on
  /// failure; the partial file is kept for resume except on hash
  /// mismatch, where it is deleted as corrupt.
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
      '02cloud-update-${update.version}+${update.buildCode ?? 0}.$ext',
    );
    final client = clientOverride ?? http.Client();
    // Abort promptly on cancel even if a stream stalls: closing
    // the client breaks the in-flight requests.
    void closeClient() => client.close();
    cancel?.addListener(closeClient);
    try {
      if (update.size <= 0) {
        // Unknown size: no chunking possible, old sequential path
        // (mirror first, origin fallback).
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
            if (e.status == 401 || (cancel?.cancelled ?? false)) rethrow;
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
      }
      return await _downloadMultiSource(
        client,
        closeClientOnAbort: clientOverride == null,
        token: token,
        update: update,
        file: file,
        onProgress: onProgress,
        cancel: cancel,
      );
    } finally {
      cancel?.removeListener(closeClient);
      if (clientOverride == null) client.close();
    }
  }

  /// Auth preflight: one Range request to a portal source so an
  /// expired login fails fast with 401 instead of quietly
  /// downloading the public GitHub copy. Any other outcome
  /// (mirror down, 410, network error) just proceeds — the chunk
  /// workers sort it out per source.
  static Future<void> _preflightAuth(
    http.Client client,
    String token,
    ClientUpdate update,
    UpdateDownloadCancel? cancel,
  ) async {
    final sources = downloadSources(update).where((s) => s.useToken);
    if (sources.isEmpty) return;
    try {
      final (resp, _) = await _sendFollowing(
        client,
        sources.first.uri,
        token: token,
        range: 'bytes=0-0',
      );
      unawaited(resp.stream.listen(null).cancel().catchError((_) {}));
      if (resp.statusCode == 401) {
        throw PortalException('登录已过期，请重新登录后再更新', 401);
      }
    } on PortalException {
      rethrow;
    } catch (_) {
      if (cancel?.cancelled ?? false) {
        throw PortalException('已取消下载');
      }
      // Preflight is best-effort only.
    }
  }

  static Future<File> _downloadMultiSource(
    http.Client client, {
    bool closeClientOnAbort = false,
    required String token,
    required ClientUpdate update,
    required File file,
    required void Function(int received, int total) onProgress,
    UpdateDownloadCancel? cancel,
  }) async {
    await _preflightAuth(client, token, update, cancel);
    final total = update.size;
    final chunkCount = (total + chunkSize - 1) ~/ chunkSize;
    int chunkLength(int i) => math.min(chunkSize, total - i * chunkSize);
    final partFile = File('${file.path}.part');
    final metaFile = File('${file.path}.part.json');

    // Resume state: which chunks are already on disk. Only trusted
    // when version/build/hash/size all match this update AND each
    // completed chunk's own SHA-256 (308) verifies against the
    // bytes on disk — a corrupted/tampered partial chunk is
    // re-downloaded instead of poisoning the assembled file.
    var completed = List<bool>.filled(chunkCount, false);
    var chunkHashes = List<String?>.filled(chunkCount, null);
    try {
      if (await partFile.exists() &&
          await partFile.length() == total &&
          await metaFile.exists()) {
        final decodedMeta = jsonDecode(await metaFile.readAsString());
        final meta = decodedMeta is Map
            ? decodedMeta.cast<String, dynamic>()
            : const <String, dynamic>{};
        final chunksRaw = meta['chunks'];
        final hashesRaw = meta['chunk_sha256'];
        final chunks = chunksRaw is List
            ? chunksRaw.map((e) => e == true).toList()
            : null;
        final hashes = hashesRaw is List
            ? hashesRaw.map((e) => e is String ? e : null).toList()
            : null;
        if (meta['sha256'] == update.sha256 &&
            meta['size'] == total &&
            meta['version'] == update.version &&
            meta['build'] == (update.buildCode ?? 0) &&
            chunks != null &&
            chunks.length == chunkCount &&
            hashes != null &&
            hashes.length == chunkCount) {
          completed = chunks;
          chunkHashes = hashes;
          // Verify each claimed chunk block by block.
          final verifyRaf = await partFile.open();
          try {
            for (var i = 0; i < chunkCount; i++) {
              if (!completed[i]) continue;
              final expected = chunkHashes[i];
              if (expected == null || expected.length != 64) {
                completed[i] = false;
                continue;
              }
              await verifyRaf.setPosition(i * chunkSize);
              final bytes = await verifyRaf.read(chunkLength(i));
              if (bytes.length != chunkLength(i) ||
                  (Sha256()..add(bytes)).digestHex() != expected) {
                completed[i] = false;
                chunkHashes[i] = null;
              }
            }
          } finally {
            await verifyRaf.close();
          }
        }
      }
    } catch (_) {
      completed = List<bool>.filled(chunkCount, false);
      chunkHashes = List<String?>.filled(chunkCount, null);
    }

    // Append mode: writeOnly would truncate the partial file and
    // destroy resume state; Dart's append still allows
    // setPosition + writeFrom at arbitrary offsets.
    final raf = await partFile.open(mode: FileMode.append);
    try {
      if (await raf.length() != total) {
        await raf.truncate(total);
        completed = List<bool>.filled(chunkCount, false);
        chunkHashes = List<String?>.filled(chunkCount, null);
      }
      var completedBytes = 0;
      for (var i = 0; i < chunkCount; i++) {
        if (completed[i]) completedBytes += chunkLength(i);
      }
      final inflight = <int, int>{};
      var reported = completedBytes;
      void report() {
        var sum = completedBytes;
        for (final v in inflight.values) {
          sum += v;
        }
        if (sum > reported) reported = sum;
        onProgress(math.min(reported, total), total);
      }

      Future<void> saveMeta() => metaFile.writeAsString(
        jsonEncode({
          'sha256': update.sha256,
          'size': total,
          'version': update.version,
          'build': update.buildCode ?? 0,
          'chunks': completed,
          'chunk_sha256': chunkHashes,
        }),
      );
      await saveMeta();
      report();

      // Serialize file writes + meta updates across workers.
      var writeChain = Future<void>.value();
      Future<void> writeChunk(int index, List<int> bytes) {
        final task = writeChain.then((_) async {
          await raf.setPosition(index * chunkSize);
          await raf.writeFrom(bytes);
          await raf.flush();
          // Idempotent: a retry after saveMeta failed must not
          // double-count progress bytes.
          if (!completed[index]) completedBytes += bytes.length;
          completed[index] = true;
          chunkHashes[index] = (Sha256()..add(bytes)).digestHex();
          inflight.remove(index);
          await saveMeta();
          report();
        });
        writeChain = task.catchError((_) {});
        return task;
      }

      final sources = [
        for (final s in downloadSources(update))
          _Source(s.name, s.uri, s.useToken),
      ];
      var nextChunk = 0;
      var aborted = false;
      PortalException? failure;
      // 308: first worker failure short-circuits the rest —
      // in-flight chunk streams are cancelled immediately instead
      // of running to their own timeouts/retries.
      final abortSignal = UpdateDownloadCancel();
      void abortAll(PortalException e) {
        if (!aborted) {
          aborted = true;
          failure ??= e;
          abortSignal.cancel();
          // Break requests still waiting for headers too.
          if (closeClientOnAbort) client.close();
        }
      }

      Future<List<int>> fetchChunk(_Source source, int index) async {
        final start = index * chunkSize;
        final length = chunkLength(index);
        final end = start + length - 1;
        final (resp, _) = await _sendFollowing(
          client,
          source.uri,
          token: source.useToken ? token : null,
          range: 'bytes=$start-$end',
        );
        if (resp.statusCode == 401 && source.useToken) {
          unawaited(resp.stream.listen(null).cancel().catchError((_) {}));
          throw PortalException('登录已过期，请重新登录后再更新', 401);
        }
        if (resp.statusCode == 404) {
          source.dead = true;
          unawaited(resp.stream.listen(null).cancel().catchError((_) {}));
          throw _ChunkFailure('404');
        }
        if (resp.statusCode != 206 && resp.statusCode != 200) {
          unawaited(resp.stream.listen(null).cancel().catchError((_) {}));
          throw _ChunkFailure('${resp.statusCode}');
        }
        if (resp.statusCode == 206) {
          final range = resp.headers['content-range'];
          final m = range == null
              ? null
              : RegExp(r'bytes (\d+)-').firstMatch(range);
          if (m != null && int.parse(m.group(1)!) != start) {
            unawaited(resp.stream.listen(null).cancel().catchError((_) {}));
            throw _ChunkFailure('content-range mismatch');
          }
        }
        // 200 = server ignored Range: slice our window out of the
        // full body. Correct, just wasteful; our three sources
        // all honour Range.
        var toSkip = resp.statusCode == 200 ? start : 0;
        final buffer = <int>[];
        final done = Completer<void>();
        late StreamSubscription<List<int>> sub;
        void onCancel() {
          unawaited(sub.cancel());
          if (!done.isCompleted) {
            done.completeError(PortalException('已取消下载'));
          }
        }

        sub = resp.stream
            .timeout(const Duration(seconds: 60))
            .listen(
              (data) {
                if (cancel?.cancelled ?? false) return;
                var chunk = data;
                if (toSkip > 0) {
                  if (chunk.length <= toSkip) {
                    toSkip -= chunk.length;
                    return;
                  }
                  chunk = chunk.sublist(toSkip);
                  toSkip = 0;
                }
                final room = length - buffer.length;
                if (room <= 0) return;
                buffer.addAll(
                  chunk.length > room ? chunk.sublist(0, room) : chunk,
                );
                inflight[index] = buffer.length;
                report();
                if (buffer.length >= length && !done.isCompleted) {
                  done.complete();
                }
              },
              onError: (Object e) {
                if (!done.isCompleted) done.completeError(e);
              },
              onDone: () {
                if (!done.isCompleted) done.complete();
              },
              cancelOnError: true,
            );
        cancel?.addListener(onCancel);
        abortSignal.addListener(onCancel);
        try {
          await done.future;
        } finally {
          cancel?.removeListener(onCancel);
          abortSignal.removeListener(onCancel);
          await sub.cancel();
        }
        if (buffer.length != length) {
          throw _ChunkFailure('short chunk ${buffer.length}/$length');
        }
        return buffer;
      }

      Future<void> worker(int workerIndex) async {
        while (!aborted && !(cancel?.cancelled ?? false)) {
          while (nextChunk < chunkCount && completed[nextChunk]) {
            nextChunk++;
          }
          if (nextChunk >= chunkCount) return;
          final index = nextChunk++;
          var done = false;
          for (var attempt = 0; attempt < 6 && !done && !aborted; attempt++) {
            // Rotate sources per attempt, skipping dead ones, so a
            // failing source's chunk lands on another source.
            _Source? source;
            for (var k = 0; k < sources.length; k++) {
              final candidate =
                  sources[(workerIndex + attempt + k) % sources.length];
              if (!candidate.dead) {
                source = candidate;
                break;
              }
            }
            if (source == null) break;
            try {
              final bytes = await fetchChunk(source, index);
              await writeChunk(index, bytes);
              done = true;
            } on PortalException catch (e) {
              abortAll(e);
              rethrow;
            } catch (e) {
              inflight.remove(index);
              if (aborted) throw failure!;
              if (cancel?.cancelled ?? false) {
                throw PortalException('已取消下载');
              }
              if (attempt < 5) {
                await Future<void>.delayed(
                  Duration(milliseconds: 250 * (attempt + 1)),
                );
              }
            }
          }
          if (!done && !aborted) {
            abortAll(PortalException('下载失败，请检查网络后重新点更新（已下载的部分会保留，下次接着下）'));
            throw failure!;
          }
          if (!done && aborted) throw failure!;
        }
      }

      final workers = math.min(workerCount, chunkCount);
      try {
        await Future.wait([for (var i = 0; i < workers; i++) worker(i)]);
      } on PortalException {
        rethrow;
      } catch (_) {
        if (cancel?.cancelled ?? false) {
          throw PortalException('已取消下载');
        }
        throw failure ?? PortalException('下载失败，请检查网络后重新点更新');
      }
      if (cancel?.cancelled ?? false) {
        throw PortalException('已取消下载');
      }
      await raf.flush();
    } finally {
      await raf.close();
    }

    // Verify the assembled file before it can be installed.
    final hash = Sha256();
    await for (final data in partFile.openRead()) {
      hash.add(data);
    }
    if (hash.digestHex() != update.sha256) {
      await _deleteQuietly(partFile, null);
      await _deleteQuietly(metaFile, null);
      throw PortalException('下载的文件对不上，已取消安装，请重新点更新试一次');
    }
    await _deleteQuietly(file, null);
    await partFile.rename(file.path);
    await _deleteQuietly(metaFile, null);
    onProgress(total, total);
    return file;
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
      void onCancel() {
        unawaited(sub?.cancel() ?? Future<void>.value());
        if (!done.isCompleted) {
          done.completeError(PortalException('已取消下载'));
        }
      }

      cancel?.addListener(onCancel);
      try {
        await done.future;
      } finally {
        cancel?.removeListener(onCancel);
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
    String? range,
  }) {
    final req = http.Request('GET', uri)..followRedirects = false;
    if (token != null) req.headers['Authorization'] = 'Bearer $token';
    if (range != null) req.headers['Range'] = range;
    return client.send(req).timeout(const Duration(seconds: 30));
  }

  /// GET [uri] following up to 3 redirects manually, dropping the
  /// login token as soon as we leave the original host/scheme
  /// (mirror is plain HTTP, GitHub redirects to its asset CDN).
  static Future<(http.StreamedResponse, Uri)> _sendFollowing(
    http.Client client,
    Uri uri, {
    String? token,
    String? range,
  }) async {
    var resp = await _get(client, uri, token: token, range: range);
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
        range: range,
      );
      uri = next;
      hops++;
    }
    return (resp, uri);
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

/// One download source for the multi-source updater. [dead] is set
/// on 404 (e.g. the Android APK not yet on GitHub Releases) so
/// workers stop wasting attempts on it.
class _Source {
  _Source(this.name, this.uri, this.useToken);
  final String name;
  final Uri uri;
  final bool useToken;
  bool dead = false;
}

class _ChunkFailure implements Exception {
  _ChunkFailure(this.message);
  final String message;
  @override
  String toString() => 'chunk failed: $message';
}
