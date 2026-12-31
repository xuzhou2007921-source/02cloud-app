// 3.0.0+306: in-app update downloads multi-source in parallel
// (domestic mirror + Singapore origin + GitHub Releases), workers
// dynamically claim 1 MiB Range chunks, a failing source's chunks
// retry on the others, partial downloads resume, the login token
// never leaves 02yun.top, and SHA-256 still gates installation.
import 'dart:io';

import 'package:cloud/src/models.dart';
import 'package:cloud/src/sha256.dart';
import 'package:cloud/src/updater.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  // 3.5 MiB => 4 chunks.
  final payload = List<int>.generate(
    Updater.chunkSize * 3 + 512 * 1024,
    (i) => (i * 31 + 7) % 251,
  );
  final goodHash = (Sha256()..add(payload)).digestHex();
  ClientUpdate update() => ClientUpdate(
    version: '3.0.0',
    buildCode: 306,
    downloadPath: '/downloads/02cloud-3.0.0-android-arm64.apk',
    sha256: goodHash,
    size: payload.length,
  );

  http.Response rangeResponse(http.Request req) {
    final range = req.headers['Range'] ?? '';
    final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
    if (m == null) return http.Response.bytes(payload, 200);
    final start = int.parse(m.group(1)!);
    final end = int.parse(m.group(2)!);
    return http.Response.bytes(
      payload.sublist(start, end + 1),
      206,
      headers: {
        'content-range': 'bytes $start-$end/${payload.length}',
      },
    );
  }

  test('sources: mirror + origin carry token, github does not', () {
    final sources = Updater.downloadSources(update());
    expect(sources.map((s) => s.name), ['mirror', 'origin', 'github']);
    expect(sources[0].useToken, isTrue);
    expect(sources[1].useToken, isTrue);
    expect(sources[2].useToken, isFalse);
    expect(
      sources[2].uri.toString(),
      'https://github.com/xuzhou2007921-source/02cloud-app'
      '/releases/download/v3.0.0/02cloud-3.0.0-android-arm64.apk',
    );
  });

  test('chunks pulled from all sources, token stays on 02yun.top', () async {
    final seen = <String>[];
    final client = MockClient((req) async {
      seen.add(
        '${req.url.host}${req.url.path} '
        'auth=${req.headers['Authorization']} '
        'range=${req.headers['Range']}',
      );
      if (req.url.path.startsWith('/download-mirror/')) {
        return http.Response(
          '',
          302,
          headers: {
            'location': 'http://124.70.23.101/dl02/x.apk?md5=x&expires=9',
          },
        );
      }
      if (req.url.host == 'github.com') {
        return http.Response(
          '',
          302,
          headers: {'location': 'https://objects.githubusercontent.com/x'},
        );
      }
      return rangeResponse(req);
    });
    final progress = <int>[];
    final file = await Updater.download(
      'secret-token',
      update(),
      onProgress: (received, _) => progress.add(received),
      clientOverride: client,
    );
    expect(await file.readAsBytes(), payload);
    // All three sources served at least one chunk.
    expect(seen.any((l) => l.startsWith('124.70.23.101')), isTrue);
    expect(
      seen.any((l) => l.contains('/downloads/') && l.contains('auth=Bearer')),
      isTrue,
    );
    expect(
      seen.any((l) => l.startsWith('objects.githubusercontent.com')),
      isTrue,
    );
    // Token only ever sent to 02yun.top.
    for (final line in seen) {
      if (line.contains('auth=Bearer')) {
        expect(line, contains('02yun.top'), reason: line);
      }
    }
    expect(progress.last, payload.length);
    await file.delete();
  });

  test('mirror down: chunks retry on origin/github', () async {
    final client = MockClient((req) async {
      if (req.url.path.startsWith('/download-mirror/')) {
        return http.Response('gone', 410);
      }
      if (req.url.host == 'github.com') {
        return http.Response('not found', 404);
      }
      return rangeResponse(req);
    });
    final file = await Updater.download(
      't',
      update(),
      onProgress: (_, _) {},
      clientOverride: client,
    );
    expect(await file.readAsBytes(), payload);
    await file.delete();
  });

  test('hash mismatch deletes partial and never installs', () async {
    final client = MockClient((req) async {
      if (req.url.path.startsWith('/download-mirror/')) {
        return http.Response(
          '',
          302,
          headers: {'location': 'http://124.70.23.101/dl02/x.apk'},
        );
      }
      if (req.url.host == 'github.com') {
        return http.Response('not found', 404);
      }
      // Same length, wrong bytes, from every source.
      final range = req.headers['Range'] ?? '';
      final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
      final start = int.parse(m.group(1)!);
      final end = int.parse(m.group(2)!);
      return http.Response.bytes(
        List<int>.filled(end - start + 1, 0x5a),
        206,
        headers: {'content-range': 'bytes $start-$end/${payload.length}'},
      );
    });
    await expectLater(
      Updater.download('t', update(), onProgress: (_, _) {}, clientOverride: client),
      throwsA(isA<Exception>()),
    );
    final part = File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      '02cloud-update-3.0.0+306.apk.part',
    );
    expect(await part.exists(), isFalse);
  });

  test('resume: second attempt only fetches missing chunks', () async {
    var failTail = true;
    final secondRunRanges = <String>[];
    var run = 0;
    final client = MockClient((req) async {
      final range = req.headers['Range'] ?? '';
      final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range);
      final start = m == null ? 0 : int.parse(m.group(1)!);
      if (req.url.path.startsWith('/download-mirror/')) {
        return http.Response(
          '',
          302,
          headers: {'location': 'http://124.70.23.101/dl02/x.apk'},
        );
      }
      if (req.url.host == 'github.com') {
        return http.Response('not found', 404);
      }
      if (failTail && start >= Updater.chunkSize * 2) {
        return http.Response('boom', 500);
      }
      if (run == 1 && start > 0) secondRunRanges.add(range);
      return rangeResponse(req);
    });
    await expectLater(
      Updater.download('t', update(), onProgress: (_, _) {}, clientOverride: client),
      throwsA(isA<Exception>()),
    );
    failTail = false;
    run = 1;
    final file = await Updater.download(
      't',
      update(),
      onProgress: (_, _) {},
      clientOverride: client,
    );
    expect(await file.readAsBytes(), payload);
    // Chunks 0 and 1 were already on disk: no re-fetch of chunk 1.
    expect(
      secondRunRanges.any(
        (r) => r.startsWith('bytes=${Updater.chunkSize}-'),
      ),
      isFalse,
      reason: '$secondRunRanges',
    );
    await file.delete();
  });
}
