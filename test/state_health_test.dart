import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cloud/src/app_state.dart';
import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/core.dart';
import 'package:cloud/src/models.dart';
import 'package:cloud/src/portal_api.dart';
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
const nodeAChanged = PortalNode(
  name: '新加坡—01',
  protocol: 'hysteria2',
  host: 'a2.example.com',
  port: 443,
  credential: 'cred-a',
  params: {},
);

MeInfo makeMe(String username) => MeInfo(
  username: username,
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
  MeInfo Function() meFn = () => makeMe('alice');
  Future<List<PortalNode>> Function() configFn = () async => [nodeA, nodeB];
  String loginUser = 'alice';

  @override
  Future<MeInfo> me(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async => meFn();

  @override
  Future<List<PortalNode>> config(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) => configFn();

  @override
  Future<LoginResult> login(String username, String password) async =>
      LoginResult(
        token: 'tok-$loginUser',
        tokenExpiresAt: DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400,
        username: loginUser,
        isAdmin: false,
        siteName: '02 云',
      );
}

class FakeCore implements ProxyCore {
  CoreState _state;
  final _controller = StreamController<CoreState>.broadcast();
  int startCount = 0;
  int stopCount = 0;
  bool failNextStart = false;

  FakeCore([this._state = CoreState.stopped]);

  void _set(CoreState s) {
    _state = s;
    _controller.add(s);
  }

  @override
  Stream<CoreState> get stateStream async* {
    yield _state;
    yield* _controller.stream;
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
    if (failNextStart) {
      failNextStart = false;
      _set(CoreState.error);
      throw CoreException('启动失败（测试）');
    }
    buildConfig(const StartPlan(inbound: InboundKind.androidTun));
    _set(CoreState.running);
  }

  @override
  Future<void> recoverStaleState() async {}
  @override
  Future<void> stop() async {
    stopCount++;
    _set(CoreState.stopped);
  }

  @override
  Future<void> clearPersistedConfig() async {}
  @override
  Future<String?> ruleSetDir() async => null;
  @override
  Future<String?> logFilePath() async => null;
  @override
  Future<String> fetchLogs() async => 'fake log line';
  @override
  Future<void> clearLogs() async {}
  @override
  Future<String?> lastError() async => null;
}

class FakeClash {
  bool pingOk = true;
  String? failSecret;
  Map<String, int?> latency = {'新加坡—01': 50, '新加坡—02': 80};
  Map<String, int?>? latencySecondTarget;
  int selectStatus = 204;
  int trafficStatus = 200;
  String current = 'auto';
  String autoNow = '新加坡—01';

  ClashApi make(String secret, int port) {
    return ClashApi(
      secret,
      port: port,
      client: MockClient((req) async {
        final path = req.url.path;
        http.Response json(Object body, [int status = 200]) =>
            http.Response.bytes(
              utf8.encode(jsonEncode(body)),
              status,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
        if (path == '/version') {
          final ok = pingOk && secret != failSecret;
          return http.Response('{}', ok ? 200 : 500);
        }
        if (path == '/proxies' && req.method == 'GET') {
          return json({
            'proxies': {
              'proxy': {'now': current},
              'auto': {'now': autoNow},
              for (final e in latency.entries)
                e.key: {
                  'history': [
                    {
                      'delay': e.value ?? 0,
                      'time': DateTime.now().toUtc().toIso8601String(),
                    },
                  ],
                },
            },
          });
        }
        if (path.startsWith('/proxies/') && req.method == 'PUT') {
          if (selectStatus != 204) return http.Response('', selectStatus);
          current = (jsonDecode(req.body) as Map)['name'] as String;
          return http.Response('', 204);
        }
        if (path == '/group/auto/delay') {
          // 309: core ignores url here; always the primary target.
          return json({for (final e in latency.entries) e.key: e.value ?? 0});
        }
        if (path.startsWith('/proxies/') &&
            path.endsWith('/delay') &&
            req.method == 'GET') {
          // 309: per-node delay really honors the fallback target.
          final name = req.url.pathSegments[1];
          final target = req.url.queryParameters['url'] ?? '';
          final map =
              target.contains('cloudflare') && latencySecondTarget != null
              ? latencySecondTarget!
              : latency;
          final ms = map[name];
          if (ms == null) return http.Response('', 504);
          return json({'delay': ms});
        }
        if (path == '/connections') {
          if (trafficStatus != 200) return http.Response('', trafficStatus);
          return json({'uploadTotal': 10, 'downloadTotal': 20});
        }
        return http.Response('', 404);
      }),
    );
  }
}

Future<({AppState state, Storage storage, List<String> notices})> makeState({
  FakeApi? api,
  FakeCore? core,
  FakeClash? clash,
  bool seedLogin = true,
}) async {
  SharedPreferences.setMockInitialValues({});
  final storage = Storage();
  await storage.init();
  if (seedLogin) {
    await storage.saveToken(
      'tok-alice',
      DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400,
      'alice',
    );
    await storage.cacheNodes([nodeA, nodeB], owner: 'alice');
  }
  final notices = <String>[];
  final state = AppState(
    api: api ?? FakeApi(),
    storage: storage,
    core: core ?? FakeCore(),
    clashFactory: (clash ?? FakeClash()).make,
  );
  state.onNotice = notices.add;
  addTearDown(state.dispose);
  return (state: state, storage: storage, notices: notices);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Storage requires the platform secure channel on Windows/Android
  // (DPAPI/Keystore) and refuses plaintext fallback there. The test
  // shell has no runner implementing it, so mock a reversible
  // transform; without this, saveToken throws on Windows CI while
  // Linux silently takes the plaintext path.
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

  group('latency label / node signature (pure)', () {
    test('never claims 测速中 when no test is running', () {
      expect(latencyLabel(null, testing: false), '未测速');
      expect(latencyLabel(const LatencyInfo.untested(), testing: false), '未测速');
      expect(
        latencyLabel(const LatencyInfo(LatencyStatus.testing), testing: false),
        '未测速',
      );
      expect(latencyLabel(null, testing: true), '测速中…');
      expect(
        latencyLabel(const LatencyInfo(LatencyStatus.timeout), testing: false),
        '连不上',
      );
      expect(
        latencyLabel(
          const LatencyInfo(LatencyStatus.interfaceDown),
          testing: false,
        ),
        '连接异常',
      );
      expect(
        latencyLabel(
          const LatencyInfo(LatencyStatus.ok, ms: 42),
          testing: false,
        ),
        '42 ms',
      );
    });

    test('nodesChanged detects address change, ignores order', () {
      expect(nodesChanged([nodeA, nodeB], [nodeB, nodeA]), isFalse);
      expect(nodesChanged([nodeA, nodeB], [nodeAChanged, nodeB]), isTrue);
    });
  });

  group('sanitizeLog / truncate / export header', () {
    test('hides domains, IPv6, JSON-quoted and short secrets', () {
      final raw =
          'dial node1.secret-example.com:443 '
          'addr [2001:db8::1]:443 peer 2001:db8:85a3::8a2e:370:7334 '
          '{"server":"node2.secret-example.com","password":"hunter2",'
          '"server_name":"sni.secret-example.com","uuid":"abc"} '
          "token='shortsecret' https://user:pass@host.secret-example.com/x "
          'at 01:34:51 via 02yun.top and www.gstatic.com file core.log';
      final out = sanitizeLog(raw);
      expect(out, isNot(contains('secret-example.com')));
      expect(out, isNot(contains('2001:db8')));
      expect(out, isNot(contains('hunter2')));
      expect(out, isNot(contains('shortsecret')));
      expect(out, isNot(contains('user:pass')));
      expect(out, contains('01:34:51')); // clock time survives
      expect(out, contains('02yun.top'));
      expect(out, contains('www.gstatic.com'));
      expect(out, contains('core.log'));
    });

    test('truncate keeps tail with honest note', () {
      final text = List.generate(100, (i) => 'line $i').join('\n');
      final out = truncateLog(text, maxLines: 10, maxChars: 100000);
      expect(out, contains('只保留最后'));
      expect(out, contains('line 99'));
      expect(out, isNot(contains('line 50\n')));
      expect(truncateLog('short'), 'short');
    });

    test('export header has context, no secret material', () {
      final out = formatLogExport(
        appVersion: '2.0.6',
        time: DateTime(2026, 12, 31, 1, 40, 5),
        nodeLabel: '新加坡—01',
        modeLabel: '规则',
        healthLabel: '连接异常',
        body: 'dial node1.secret-example.com password=hunter2',
      );
      expect(out, contains('版本：2.0.6'));
      expect(out, contains('节点：新加坡—01'));
      expect(out, contains('模式：规则'));
      expect(out, isNot(contains('secret-example.com')));
      expect(out, isNot(contains('hunter2')));
    });
  });

  group('ClashApi', () {
    test('trafficTotals throws instead of fake 0B', () async {
      final clash = FakeClash()..trafficStatus = 500;
      expect(
        () => clash.make('s', 19090).trafficTotals(),
        throwsA(isA<CoreException>()),
      );
    });

    test('dual latency target: second rescues all-timeout first', () async {
      final clash = FakeClash()
        ..latency = {'新加坡—01': null, '新加坡—02': null}
        ..latencySecondTarget = {'新加坡—01': 66, '新加坡—02': null};
      final r = await clash
          .make('s', 19090)
          .testLatency(nodeNames: ['新加坡—01', '新加坡—02']);
      expect(r['新加坡—01'], 66);
    });

    test('proxies reports selector and auto now', () async {
      final clash = FakeClash()
        ..current = 'auto'
        ..autoNow = '新加坡—02';
      final p = await clash.make('s', 19090).proxies();
      expect(p.current, 'auto');
      expect(p.autoNow, '新加坡—02');
      expect(p.latency['新加坡—01'], 50);
      expect(p.latencyAt['新加坡—01'], isNotNull);
    });
  });

  group('PortalApi tolerant parsing', () {
    test('config skips bad entries, empty list is a real answer', () async {
      final api = PortalApi(
        MockClient((req) async {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'success': true,
                'nodes': [
                  nodeA.toJson(),
                  {'name': 123},
                  'junk',
                  {'name': 'x', 'host': '', 'credential': 'c'},
                ],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      final nodes = await api.config('tok');
      expect(nodes.map((n) => n.name), ['新加坡—01']);

      final emptyApi = PortalApi(
        MockClient(
          (req) async =>
              http.Response(jsonEncode({'success': true, 'nodes': []}), 200),
        ),
      );
      expect(await emptyApi.config('tok'), isEmpty);
    });

    test('me wrong-typed fields degrade tolerantly (308)', () async {
      final api = PortalApi(
        MockClient(
          (req) async => http.Response(
            jsonEncode({
              'success': true,
              'traffic': {'up': 'not-a-number'},
            }),
            200,
          ),
        ),
      );
      final me = await api.me('tok');
      expect(me.traffic.up, 0);
    });
  });

  group('Storage metadata', () {
    test('node cache timestamp/owner, clash secret, clearAuthToken', () async {
      SharedPreferences.setMockInitialValues({});
      final storage = Storage();
      await storage.init();
      await storage.saveToken('tok', 9999999999, 'alice');
      final at = DateTime(2026, 12, 31, 1, 0);
      await storage.cacheNodes([nodeA], owner: 'alice', at: at);
      expect(storage.nodesCacheOwner, 'alice');
      expect(storage.nodesCacheUpdatedAt, at);
      expect(await storage.saveClashSecret('deadbeefcafe'), isTrue);
      expect(await storage.clashSecret(), 'deadbeefcafe');
      await storage.clearAuthToken();
      expect(await storage.token(), isNull);
      // Nodes + owner survive a 401 token clear.
      expect(storage.nodesCacheOwner, 'alice');
      expect((await storage.cachedNodes()).length, 1);
      await storage.clearLogin();
      expect(storage.nodesCacheOwner, isNull);
      expect(await storage.clashSecret(), isNull);
    });
  });

  group('AppState health / refresh / recovery', () {
    test('connect refreshes first and only then reports healthy', () async {
      final core = FakeCore();
      final m = await makeState(core: core);
      await m.state.init();
      expect(m.state.health, HealthState.disconnected);
      await m.state.connect();
      expect(m.state.health, HealthState.healthy);
      expect(m.state.currentNodeLabel, '自动 · 新加坡—01');
      expect(m.state.latencyInfo['新加坡—01']?.status, LatencyStatus.ok);
      expect(core.startCount, 1);
    });

    test('connect falls back to verified old nodes with a notice', () async {
      final api = FakeApi();
      final m = await makeState(api: api);
      await m.state.init();
      api.configFn = () async => throw PortalException('连不上 02 云网站');
      api.meFn = () => throw PortalException('连不上 02 云网站');
      await m.state.connect();
      expect(m.state.health, HealthState.healthy);
      // 307: fresh refresh from init is reused, no redundant
      // pre-connect refresh round-trip.
      expect(m.notices.join(), isNot(contains('先用上次的节点')));
    });

    test('all nodes timeout: problem state + exactly one auto-heal', () async {
      final core = FakeCore();
      final clash = FakeClash()..latency = {'新加坡—01': null, '新加坡—02': null};
      final m = await makeState(core: core, clash: clash);
      await m.state.init();
      await m.state.connect();
      // 308: 90s grace window (checking, no heal yet) — repeated
      // probes inside the window still do not judge/heal.
      expect(m.state.health, HealthState.checking);
      expect(core.startCount, 1);
      await m.state.onAppResumed();
      expect(m.state.health, HealthState.checking);
      expect(core.startCount, 1);
      // Past the window: problem + exactly one auto-heal.
      m.state.debugSetCoreStartedAt(
        DateTime.now().subtract(const Duration(seconds: 120)),
      );
      await m.state.onAppResumed();
      expect(m.state.health, HealthState.problem);
      expect(core.startCount, 2); // initial + one auto-heal
      expect(m.state.latencyInfo['新加坡—01']?.status, LatencyStatus.timeout);
      expect(m.state.healthMessage, anyOf(contains('连不上'), contains('热身')));
    });

    test('traffic failure is marked, totals not zeroed', () async {
      final clash = FakeClash();
      final m = await makeState(clash: clash);
      await m.state.init();
      await m.state.connect();
      m.state.sessionTraffic = (up: 111, down: 222);
      clash.trafficStatus = 500;
      await m.state.refreshTraffic();
      expect(m.state.trafficError, isTrue);
      expect(m.state.sessionTraffic, (up: 111, down: 222));
    });

    test('refresh applies config even when me fails', () async {
      final api = FakeApi();
      final m = await makeState(api: api);
      await m.state.init();
      api.meFn = () => throw PortalException('账号接口异常', 500);
      api.configFn = () async => [nodeAChanged, nodeB];
      final ok = await m.state.refresh();
      expect(ok, isTrue);
      expect(m.state.nodes.first.host, 'a2.example.com');
      expect(m.state.refreshError, contains('账号信息更新失败'));
    });

    test('overlapping refresh: slow older response cannot overwrite', () async {
      final api = FakeApi();
      final m = await makeState(api: api);
      await m.state.init();
      final gate = Completer<List<PortalNode>>();
      var calls = 0;
      api.configFn = () {
        calls++;
        return calls == 1 ? gate.future : Future.value([nodeAChanged, nodeB]);
      };
      final first = m.state.refresh();
      await m.state.refresh();
      expect(m.state.nodes.first.host, 'a2.example.com');
      gate.complete([nodeA, nodeB]);
      await first;
      expect(m.state.nodes.first.host, 'a2.example.com');
    });

    test('node change while connected auto-reconnects', () async {
      final api = FakeApi();
      final core = FakeCore();
      final m = await makeState(api: api, core: core);
      await m.state.init();
      await m.state.connect();
      expect(core.startCount, 1);
      api.configFn = () async => [nodeAChanged, nodeB];
      await m.state.refresh();
      expect(core.startCount, 2);
      expect(m.state.health, HealthState.healthy);
      expect(m.notices.join(), contains('节点有更新'));
    });

    test('401 keeps tunnel; same-account re-login restores', () async {
      final api = FakeApi();
      final core = FakeCore();
      final m = await makeState(api: api, core: core);
      await m.state.init();
      await m.state.connect();
      api.meFn = () => throw PortalException('登录已过期', 401);
      api.configFn = () async => throw PortalException('登录已过期', 401);
      await m.state.refresh();
      expect(m.state.authExpired, isTrue);
      expect(m.state.token, isNull);
      expect(m.state.connected, isTrue); // tunnel kept
      expect(core.stopCount, 0);
      api.meFn = () => makeMe('alice');
      api.configFn = () async => [nodeA, nodeB];
      api.loginUser = 'alice';
      await m.state.login('alice', 'pw');
      expect(m.state.authExpired, isFalse);
      expect(m.state.connected, isTrue);
      expect(core.startCount, 1); // no needless reconnect
    });

    test(
      'account switch clears old nodes and blocks connect on failure',
      () async {
        final api = FakeApi();
        final core = FakeCore();
        final m = await makeState(api: api, core: core);
        await m.state.init();
        await m.state.connect();
        api.loginUser = 'bob';
        api.meFn = () => makeMe('bob');
        api.configFn = () async => throw PortalException('连不上 02 云网站');
        await m.state.login('bob', 'pw');
        expect(m.state.connected, isFalse); // old tunnel dropped
        expect(m.state.nodes, isEmpty); // alice's nodes gone
        expect(m.state.nodesVerified, isFalse);
        await expectLater(m.state.connect(), throwsA(isA<CoreException>()));
      },
    );

    test('select failure rolls back selection', () async {
      final clash = FakeClash()..selectStatus = 500;
      final m = await makeState(clash: clash);
      await m.state.init();
      await m.state.connect();
      await expectLater(
        m.state.selectNode('新加坡—02'),
        throwsA(isA<CoreException>()),
      );
      expect(m.state.selectedNode, 'auto');
    });

    test('mode switch failure rolls back to old mode', () async {
      final core = FakeCore();
      final m = await makeState(core: core);
      await m.state.init();
      await m.state.connect();
      core.failNextStart = true;
      final ok = await m.state.setRouteMode(RouteMode.global);
      expect(ok, isFalse);
      expect(m.state.routeMode, RouteMode.rule);
      expect(m.state.connected, isTrue);
      expect(m.state.health, HealthState.healthy);
      expect(m.notices.join(), contains('恢复原来的模式'));
    });

    test('process restart takeover via persisted clash secret', () async {
      final core = FakeCore(CoreState.running);
      final m = await makeState(core: core);
      await m.storage.saveClashSecret('persisted-secret');
      await m.state.init();
      expect(core.startCount, 0); // took over, did not restart
      expect(m.state.health, HealthState.healthy);
      expect(m.state.currentNodeLabel, '自动 · 新加坡—01');
    });

    test('stale running core with dead secret: stop and reconnect', () async {
      final core = FakeCore(CoreState.running);
      final clash = FakeClash()..failSecret = 'stale-secret';
      final m = await makeState(core: core, clash: clash);
      await m.storage.saveClashSecret('stale-secret');
      await m.state.init();
      expect(core.stopCount, greaterThanOrEqualTo(1));
      expect(core.startCount, 1);
      expect(m.state.health, HealthState.healthy);
    });

    test('disconnect keeps latency (307)', () async {
      final m = await makeState();
      await m.state.init();
      await m.state.connect();
      expect(m.state.latencyInfo, isNotEmpty);
      await m.state.disconnect();
      expect(m.state.latencyInfo, isNotEmpty);
      expect(m.state.health, HealthState.disconnected);
    });
  });

  group('Updater download cancel', () {
    test('cancel aborts promptly and keeps partial for resume', () async {
      final controllers = <StreamController<List<int>>>[];
      addTearDown(() async {
        for (final c in controllers) {
          await c.close();
        }
      });
      final client = MockClient.streaming((req, body) async {
        final controller = StreamController<List<int>>();
        controllers.add(controller);
        return http.StreamedResponse(
          controller.stream,
          200,
          contentLength: 1000000,
        );
      });
      const update = ClientUpdate(
        version: '9.9.9',
        downloadPath: '/downloads/x.apk',
        sha256:
            'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        size: 1000000,
      );
      final cancel = UpdateDownloadCancel();
      final future = Updater.download(
        'tok',
        update,
        onProgress: (_, _) {},
        cancel: cancel,
        clientOverride: client,
      );
      for (final c in controllers) {
        if (!c.isClosed) c.add(List.filled(1024, 1));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      cancel.cancel();
      await expectLater(
        future,
        throwsA(
          isA<PortalException>().having(
            (e) => e.message,
            'message',
            contains('已取消'),
          ),
        ),
      );
      final ext = Platform.isWindows ? 'exe' : 'apk';
      final installed = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}'
        '02cloud-update-9.9.9+0.$ext',
      );
      expect(await installed.exists(), isFalse);
      // Partial chunks stay on disk so the next attempt resumes.
      final partial = File('${installed.path}.part');
      expect(await partial.exists(), isTrue);
      await partial.delete();
      await File('${installed.path}.part.json').delete();
    });
  });
}
