// 3.0.0+303: in-app update downloads via the domestic mirror first
// (Singapore path was too slow), falls back to /downloads/ on any
// mirror failure, never forwards the login token to the mirror
// host, and SHA-256 verification gates installation either way.
import 'dart:convert';

import 'package:cloud/src/models.dart';
import 'package:cloud/src/sha256.dart';
import 'package:cloud/src/updater.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final payload = utf8.encode('fake-installer-bytes');
  final goodHash = (Sha256()..add(payload)).digestHex();
  ClientUpdate update() => ClientUpdate(
    version: '3.0.0',
    buildCode: 303,
    downloadPath: '/downloads/02cloud-3.0.0-android-arm64.apk',
    sha256: goodHash,
    size: payload.length,
  );

  test('mirror path derived from download path', () {
    expect(
      Updater.mirrorPathFor(update()),
      '/download-mirror/02cloud-3.0.0-android-arm64.apk',
    );
  });

  test('mirror 302 preferred; token not forwarded to mirror host', () async {
    final seen = <String>[];
    final client = MockClient((req) async {
      seen.add('${req.url} auth=${req.headers['Authorization']}');
      if (req.url.path.startsWith('/download-mirror/')) {
        return http.Response(
          '',
          302,
          headers: {
            'location':
                'http://124.70.23.101/dl02/02cloud-3.0.0-android-arm64.apk?md5=x&expires=1',
          },
        );
      }
      if (req.url.host == '124.70.23.101') {
        return http.Response.bytes(payload, 200);
      }
      return http.Response('should not reach origin', 500);
    });
    final file = await Updater.download(
      'secret-token',
      update(),
      onProgress: (_, _) {},
      clientOverride: client,
    );
    expect(await file.readAsBytes(), payload);
    expect(seen.first, contains('auth=Bearer secret-token'));
    expect(seen.last, contains('auth=null'));
    await file.delete();
  });

  test('mirror failure falls back to origin', () async {
    final client = MockClient((req) async {
      if (req.url.path.startsWith('/download-mirror/')) {
        return http.Response('gone', 410);
      }
      return http.Response.bytes(payload, 200);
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

  test('mirror hash mismatch falls back; bad origin never installs', () async {
    var originBad = false;
    final client = MockClient((req) async {
      if (req.url.path.startsWith('/download-mirror/')) {
        return http.Response(
          '',
          302,
          headers: {'location': 'http://124.70.23.101/dl02/x.apk'},
        );
      }
      if (req.url.host == '124.70.23.101') {
        return http.Response.bytes(utf8.encode('tampered-bytes-123'), 200);
      }
      return originBad
          ? http.Response.bytes(utf8.encode('also-bad-bytes-4567'), 200)
          : http.Response.bytes(payload, 200);
    });
    final file = await Updater.download(
      't',
      update(),
      onProgress: (_, _) {},
      clientOverride: client,
    );
    expect(await file.readAsBytes(), payload);
    await file.delete();

    originBad = true;
    await expectLater(
      Updater.download(
        't',
        update(),
        onProgress: (_, _) {},
        clientOverride: client,
      ),
      throwsA(isA<Exception>()),
    );
  });

  test('401 from mirror does not fall back', () async {
    var originHit = false;
    final client = MockClient((req) async {
      if (req.url.path.startsWith('/download-mirror/')) {
        return http.Response('expired', 401);
      }
      originHit = true;
      return http.Response.bytes(payload, 200);
    });
    await expectLater(
      Updater.download(
        't',
        update(),
        onProgress: (_, _) {},
        clientOverride: client,
      ),
      throwsA(isA<Exception>()),
    );
    expect(originHit, isFalse);
  });
}
