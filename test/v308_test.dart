import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud/src/app_state.dart';
import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/core.dart';
import 'package:cloud/src/models.dart';
import 'package:cloud/src/portal_api.dart';
import 'package:cloud/src/sha256.dart';
import 'package:cloud/src/storage.dart';
import 'package:cloud/src/updater.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const nodeA = PortalNode(
  name: '新加坡—01',
  protocol: 'hysteria2',
  host: 'a.example.com',
  port: 443,
  credential: 'cred-a',
  params: {},
);
const nodeB = PortalNode(
  name: '新加坡—02',
  protocol: 'vless',
  host: 'b.example.com',
  port: 2053,
  credential: '11111111-2222-3333-4444-555555555555',
  params: {},
);

MeInfo makeMe(String u) => MeInfo(
  username: u,
  isAdmin: false,
  siteName: '02 云',
  announcement: '',
  announcementUpdatedAt: 0,
  traffic: const TrafficInfo(
    up: 0,
    down: 0,
    used: 0,
    total: 100,
    expiryTimeMs: 0,
    enable: true,
    limitIp: 3,
  ),
  usageToday: 0,
  usageYesterday: 0,
  usageLast7: 0,
  latestAndroidVersion: null,
);

class FakeApi extends PortalApi {
  int loginCount = 0;
  Completer<void>? loginGate;
  @override
  Future<MeInfo> me(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async => makeMe('alice');
  @override
  Future<List<PortalNode>> config(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async => [nodeA, nodeB];
  @override
  Future<LoginResult> login(String username, String password) async {
    loginCount++;
    await loginGate?.future;
    return LoginResult(
      token: 'tok',
      tokenExpiresAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400,
      username: 'alice',
      isAdmin: false,
      siteName: '02 云',
    );
  }
}

class FakeCore implements ProxyCore, CoreExtras {
  CoreState _state = CoreState.stopped;
  final _c = StreamController<CoreState>.broadcast();
  int startCount = 0;
  int stopCount = 0;
  bool stopLeavesRunning = false;
  Completer<void>? startGate;
  bool failStart = false;
  // probe core
  int probeStartAttempts = 0;
  int probeFailFirst = 0;
  HttpServer? probeServer;
  bool probeStopped = false;
  String? lastProbeConfig;

  void _set(CoreState s) {
    _state = s;
    _c.add(s);
  }

  @override
  Stream<CoreState> get stateStream async* {
    yield _state;
    yield* _c.stream;
  }

  @override
  CoreState get state => _state;
  @override
  int get clashPort => 19090;
  @override
  String? get transportLabel => _state == CoreState.running ? 'TUN' : null;
  @override
  Future<bool> prepare() async => true;
  @override
  Future<void> start(
    ConfigBuilder buildConfig, {
    required String clashSecret,
  }) async {
    startCount++;
    _set(CoreState.starting);
    await startGate?.future;
    if (failStart) {
      _set(CoreState.error);
      throw CoreException('启动失败（测试）');
    }
    buildConfig(const StartPlan(inbound: InboundKind.androidTun));
    _set(CoreState.running);
  }

  @override
  Future<void> stop() async {
    stopCount++;
    if (stopLeavesRunning) {
      _set(CoreState.running);
      return;
    }
    _set(CoreState.stopped);
  }

  @override
  Future<void> recoverStaleState() async {}
  @override
  Future<void> clearPersistedConfig() async {}
  @override
  Future<String?> ruleSetDir() async => null;
  @override
  Future<String?> logFilePath() async => null;
  @override
  Future<String> fetchLogs() async => '';
  @override
  Future<void> clearLogs() async {}
  @override
  Future<String?> lastError() async => null;
  @override
  Future<void> refreshState() async {}
  @override
  Future<void> requestNotifications() async {}
  @override
  Future<void> trace(String message) async {}
  @override
  Future<bool> startProbeCore(String config) async {
    probeStartAttempts++;
    lastProbeConfig = config;
    if (probeFailFirst > 0) {
      probeFailFirst--;
      return false;
    }
    final cfg = jsonDecode(config) as Map<String, dynamic>;
    final controller =
        ((cfg['experimental'] as Map)['clash_api']
                as Map)['external_controller']
            as String;
    final port = int.parse(controller.split(':').last);
    probeServer = await HttpServer.bind('127.0.0.1', port);
    probeServer!.listen((req) async {
      if (req.uri.path == '/version') {
        req.response.write('{}');
      } else if (req.uri.path == '/group/auto/delay') {
        req.response.write(jsonEncode({'新加坡—01': 42, '新加坡—02': 0}));
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    return true;
  }

  @override
  Future<void> stopProbeCore() async {
    await probeServer?.close(force: true);
    probeServer = null;
    probeStopped = true;
  }
}

class FakeClash {
  int trafficStatus = 200;
  int totals = 0;
  Completer<void>? selectGate;
  ClashApi make(String secret, int port) => ClashApi(
    secret,
    port: port,
    client: MockClient((req) async {
      final path = req.url.path;
      http.Response json(Object b) => http.Response.bytes(
        utf8.encode(jsonEncode(b)),
        200,
        headers: {'content-type': 'application/json'},
      );
      if (path == '/version') return http.Response('{}', 200);
      if (path == '/proxies' && req.method == 'GET') {
        return json({
          'proxies': {
            'proxy': {'now': 'auto'},
            'auto': {'now': '新加坡—01'},
          },
        });
      }
      if (path.startsWith('/proxies/') && req.method == 'PUT') {
        await selectGate?.future;
        return http.Response('', 204);
      }
      if (path == '/group/auto/delay') {
        return json({'新加坡—01': 50, '新加坡—02': 80});
      }
      if (path == '/connections') {
        if (trafficStatus != 200) return http.Response('', trafficStatus);
        totals += 1000;
        return json({'uploadTotal': totals, 'downloadTotal': totals * 2});
      }
      return http.Response('', 404);
    }),
  );
}

Future<
  ({
    AppState state,
    Storage storage,
    FakeCore core,
    FakeApi api,
    FakeClash clash,
  })
>
makeState() async {
  SharedPreferences.setMockInitialValues({});
  final storage = Storage();
  await storage.init();
  await storage.saveToken(
    'tok-alice',
    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400,
    'alice',
  );
  await storage.cacheNodes([nodeA, nodeB], owner: 'alice');
  final core = FakeCore();
  final api = FakeApi();
  final clash = FakeClash();
  final state = AppState(
    api: api,
    storage: storage,
    core: core,
    clashFactory: clash.make,
  );
  addTearDown(state.dispose);
  await state.init();
  return (state: state, storage: storage, core: core, api: api, clash: clash);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Storage requires the platform secure channel on Windows/Android
  // and refuses plaintext fallback there; mock it like
  // state_health_test.dart or saveToken throws on Windows CI.
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
        const MethodChannel('com.portal02.cloud/secure'),
        (call) async {
          final value = (call.arguments as Map)['value'] as String;
          return switch (call.method) {
            'encrypt' => 'enc:$value',
            'decrypt' => value.startsWith('enc:') ? value.substring(4) : null,
            _ => null,
          };
        },
      );

  test('308 grace is a 90s time window, not one-shot', () {
    final start = DateTime(2027, 1, 1, 0, 0, 0);
    bool at(int sec, {bool healthy = false}) => firstProbeGraceActive(
      startedAt: start,
      now: start.add(Duration(seconds: sec)),
      everHealthyThisCore: healthy,
    );
    expect(at(0), isTrue);
    expect(at(30), isTrue);
    expect(at(89), isTrue);
    expect(at(90), isFalse);
    expect(at(10, healthy: true), isFalse);
    expect(
      firstProbeGraceActive(
        startedAt: null,
        now: start,
        everHealthyThisCore: false,
      ),
      isFalse,
    );
  });

  test(
    '308 queued disconnect honored after connect; stale queue dropped',
    () async {
      final env = await makeState();
      env.core.startGate = Completer<void>();
      final connecting = env.state.connect();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await env.state.disconnect(); // queued
      env.core.startGate!.complete();
      env.core.startGate = null;
      await connecting;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(env.state.connected, isFalse, reason: 'queued disconnect fired');

      // Queue during a connect that fails: queue must expire, not
      // disconnect the NEXT successful connect.
      env.core.failStart = true;
      env.core.startGate = Completer<void>();
      final failing = env.state.connect().catchError((_) {});
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await env.state.disconnect();
      env.core.startGate!.complete();
      env.core.startGate = null;
      await failing;
      env.core.failStart = false;
      await env.state.connect();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(env.state.connected, isTrue, reason: 'stale queue must not fire');
    },
  );

  test(
    '308 disconnect timeout: health problem, secret kept, no fake state',
    () async {
      final env = await makeState();
      await env.state.connect();
      expect(env.state.connected, isTrue);
      env.core.stopLeavesRunning = true;
      await env.state.disconnect();
      expect(env.state.connected, isTrue);
      expect(env.state.health, HealthState.problem);
      expect(await env.storage.clashSecret(), isNotNull);
      // Reconnect must not start over a half-stopped core.
      final starts = env.core.startCount;
      await env.state.reconnect().catchError((_) {});
      expect(env.core.startCount, starts);
    },
  );

  test('308 double login runs once', () async {
    final env = await makeState();
    env.api.loginGate = Completer<void>();
    final a = env.state.login('alice', 'pw');
    final b = env.state.login('alice', 'pw');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    env.api.loginGate!.complete();
    await Future.wait([a, b]);
    expect(env.api.loginCount, 1);
  });

  test('308 selectGroup holds lock against disconnect', () async {
    final env = await makeState();
    await env.state.connect();
    env.clash.selectGate = Completer<void>();
    final selecting = env.state.selectNode('新加坡—02');
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await env.state.disconnect(); // queued behind select
    expect(env.state.connected, isTrue);
    env.clash.selectGate!.complete();
    env.clash.selectGate = null;
    await selecting;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(env.state.connected, isFalse, reason: 'queued disconnect drained');
  });

  test(
    '308 disconnected probe: lock, port retry, auth, cache cleared on logout',
    () async {
      final env = await makeState();
      env.core.probeFailFirst = 1; // first port pair "occupied"
      // Real loopback HTTP for the probe Clash API (flutter_test
      // otherwise mocks HttpClient to 400).
      HttpOverrides.global = null;
      final ok = await env.state.probeLatencyDisconnected();
      expect(ok, isTrue);
      expect(env.core.probeStartAttempts, 2, reason: 'retried on next port');
      expect(env.core.probeStopped, isTrue);
      final cfg = jsonDecode(env.core.lastProbeConfig!) as Map<String, dynamic>;
      final inbound = (cfg['inbounds'] as List).first as Map;
      final users = inbound['users'] as List;
      expect(users, hasLength(1));
      expect((users.first as Map)['password'], isNotEmpty);
      expect(env.state.latencyInfo['新加坡—01']?.ms, 42);
      expect(env.storage.latencyCache, isNotEmpty);
      await env.state.logout();
      expect(env.storage.latencyCache, isEmpty);
      expect(env.state.latencyInfo, isEmpty);
    },
  );

  test(
    '308 default group direct: DNS direct, QUIC kept, remote detour proxied',
    () {
      final cfg = SingBoxConfig.build(
        nodes: const [nodeA, nodeB],
        mode: RouteMode.rule,
        clashSecret: 's',
        groupSelections: const {'默认分流': 'direct'},
      );
      final dns = cfg['dns'] as Map;
      final rules = (dns['rules'] as List).cast<Map<String, dynamic>>();
      // No fakeip catch-all for A/AAAA.
      expect(
        rules.any(
          (r) =>
              r['server'] == 'fakeip' &&
              (r['query_type'] as List?)?.contains('A') == true &&
              r['domain_suffix'] == null,
        ),
        isFalse,
      );
      expect(rules.any((r) => r['tag'] == 'default-direct-primary'), isTrue);
      final route = (cfg['route'] as Map)['rules'] as List;
      // No generic QUIC reject (only fakeip/group-scoped ones).
      expect(
        route.cast<Map<String, dynamic>>().any(
          (r) =>
              r['network'] == 'udp' &&
              r['port'] == 443 &&
              r['ip_cidr'] == null &&
              r['domain_suffix'] == null,
        ),
        isFalse,
      );
      final remote = (dns['servers'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((s) => s['tag'] == 'remote');
      expect(remote['detour'], isNot('proxy'));
    },
  );

  test('308 traffic failure zeroes speed and marks stale', () async {
    final env = await makeState();
    await env.state.connect();
    await env.state.refreshTraffic();
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    await env.state.refreshTraffic();
    expect(env.state.speedBps.down, greaterThan(0));
    env.clash.trafficStatus = 500;
    await env.state.refreshTraffic();
    expect(env.state.trafficError, isTrue);
    expect(env.state.speedBps.down, 0);
    expect(env.state.speedBps.up, 0);
  });

  test('308 models tolerate wrong types; compareVersions no overflow', () {
    final me = MeInfo.fromJson({
      'user': {'username': 123, 'is_admin': 'yes'},
      'site_name': 42,
      'announcement': 'oops',
      'traffic': {'up': '100', 'total': null},
      'warnings': [
        {'type': 1, 'level': null, 'message': 'hi'},
        'junk',
      ],
      'latest_client': {
        'android': {'version': 300, 'size': '999', 'sha256': null},
      },
      'client_config': {'tips': 'nope'},
    });
    expect(me.username, '');
    expect(me.siteName, '02 云');
    expect(me.traffic.up, 100);
    expect(me.warnings.single.message, 'hi');
    expect(me.latestAndroid?.size, 999);
    expect(
      compareVersions('3.0.99999999999999999999999', '3.0.1'),
      greaterThan(0),
    );
    expect(compareVersions('03.00.01', '3.0.1'), 0);
    expect(fmtBytes(-5), '0 B');
    expect(fmtBytes(double.nan), '0 B');
  });

  test('308 sanitize hides IPv6 zone and domains, keeps allowlist', () {
    final out = sanitizeLog(
      'peer fe80::1%wlan0 node secret.example.com:443 via 02yun.top '
      'at 01:34:51 file core.log',
    );
    expect(out, isNot(contains('fe80')));
    expect(out, isNot(contains('wlan0')));
    expect(out, isNot(contains('secret.example.com')));
    expect(out, contains('02yun.top'));
    expect(out, contains('01:34:51'));
    expect(out, contains('core.log'));
  });

  group('308 updater resume chunk verification + short-circuit', () {
    final data = List<int>.generate(Updater.chunkSize + 100, (i) => i % 251);
    ClientUpdate update() => ClientUpdate(
      version: '3.0.0',
      downloadPath: '/downloads/x.apk',
      sha256: (Sha256()..add(data)).digestHex(),
      size: data.length,
      buildCode: 308,
    );
    // Updater names the partial file after the platform package
    // extension (exe on Windows, apk elsewhere).
    File partFile() => File(
      '${Directory.systemTemp.path}${Platform.pathSeparator}'
      '02cloud-update-3.0.0+308.${Platform.isWindows ? 'exe' : 'apk'}.part',
    );

    test('corrupt resumed chunk is re-downloaded, good chunk kept', () async {
      final part = partFile();
      final meta = File('${part.path}.json');
      final corrupted = List<int>.of(data);
      corrupted[Updater.chunkSize + 5] ^= 0xFF;
      await part.writeAsBytes(corrupted, flush: true);
      await meta.writeAsString(
        jsonEncode({
          'sha256': update().sha256,
          'size': data.length,
          'version': '3.0.0',
          'build': 308,
          'chunks': [true, true],
          'chunk_sha256': [
            (Sha256()..add(data.sublist(0, Updater.chunkSize))).digestHex(),
            (Sha256()..add(data.sublist(Updater.chunkSize))).digestHex(),
          ],
        }),
      );
      final ranges = <String>[];
      final client = MockClient((req) async {
        final range = req.headers['Range'] ?? req.headers['range'] ?? '';
        ranges.add(range);
        final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(range)!;
        final start = int.parse(m.group(1)!);
        final end = int.parse(m.group(2)!);
        return http.Response.bytes(
          data.sublist(start, end + 1),
          206,
          headers: {'content-range': 'bytes $start-$end/${data.length}'},
        );
      });
      final file = await Updater.download(
        'tok',
        update(),
        onProgress: (_, _) {},
        clientOverride: client,
      );
      expect(await file.readAsBytes(), data);
      // Only preflight (0-0) + the corrupt second chunk fetched.
      expect(ranges.where((r) => r.startsWith('bytes=0-')), hasLength(1));
      expect(
        ranges.any((r) => r == 'bytes=${Updater.chunkSize}-${data.length - 1}'),
        isTrue,
      );
      await file.delete();
    });
  });
}
