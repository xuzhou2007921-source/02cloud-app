// 3.0.0+304: Android interface-monitor deadlock fix (lock-free
// getInterfaces, report outside locks) + Dart start/checking
// watchdog so a wedged core falls to problem instead of checking
// forever + updater must not forward token on scheme downgrade.
import 'dart:convert';

import 'package:cloud/src/app_state.dart';
import 'package:cloud/src/models.dart';
import 'package:cloud/src/sha256.dart';
import 'package:cloud/src/updater.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('watchdog limits: starting 30s, checking 60s, else none', () {
    expect(
      connectWatchdogLimit(transitioning: true, health: HealthState.connecting),
      const Duration(seconds: 30),
    );
    expect(
      connectWatchdogLimit(transitioning: false, health: HealthState.checking),
      const Duration(seconds: 60),
    );
    expect(
      connectWatchdogLimit(transitioning: false, health: HealthState.healthy),
      isNull,
    );
    expect(
      connectWatchdogLimit(transitioning: false, health: HealthState.problem),
      isNull,
    );
  });

  test('watchdog fires only while starting/connecting/checking', () {
    expect(
      connectWatchdogShouldFire(
        transitioning: true,
        health: HealthState.checking,
      ),
      isTrue,
    );
    expect(
      connectWatchdogShouldFire(
        transitioning: false,
        health: HealthState.healthy,
      ),
      isFalse,
    );
    expect(
      connectWatchdogShouldFire(
        transitioning: false,
        health: HealthState.problem,
      ),
      isFalse,
    );
  });

  test('updater drops token on same-host scheme downgrade', () async {
    final payload = utf8.encode('fake-installer-bytes');
    final update = ClientUpdate(
      version: '3.0.0',
      buildCode: 304,
      downloadPath: '/downloads/02cloud-3.0.0-android-arm64.apk',
      sha256: (Sha256()..add(payload)).digestHex(),
      size: payload.length,
    );
    final seen = <String>[];
    final client = MockClient((req) async {
      seen.add('${req.url} auth=${req.headers['Authorization']}');
      if (req.url.path.startsWith('/download-mirror/')) {
        // Same host as origin (02yun.top) but http: token must drop.
        return http.Response(
          '',
          302,
          headers: {
            'location': 'http://02yun.top/dl02/02cloud-3.0.0-android-arm64.apk',
          },
        );
      }
      return http.Response.bytes(payload, 200);
    });
    final file = await Updater.download(
      'secret-token',
      update,
      onProgress: (_, _) {},
      clientOverride: client,
    );
    expect(await file.readAsBytes(), payload);
    expect(seen.last, contains('auth=null'));
    await file.delete();
  });
}
