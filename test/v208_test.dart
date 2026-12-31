import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:cloud/src/app_state.dart';
import 'package:cloud/src/config_gen.dart';
import 'package:cloud/src/core.dart';
import 'package:cloud/src/models.dart';
import 'package:cloud/src/portal_api.dart';
import 'package:cloud/src/storage.dart';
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

class FakeApi extends PortalApi {
  @override
  Future<MeInfo> me(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async => const MeInfo(
    username: 'alice',
    isAdmin: false,
    siteName: '02 云',
    announcement: '',
    announcementUpdatedAt: 0,
    traffic: TrafficInfo(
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

  @override
  Future<List<PortalNode>> config(
    String token, {
    Duration timeout = const Duration(seconds: 20),
  }) async => [nodeA, nodeB];

  @override
  Future<void> logout(String token) async {}
}

class FakeCore implements ProxyCore {
  CoreState _state = CoreState.stopped;
  final _controller = StreamController<CoreState>.broadcast();
  int startCount = 0;
  int stopCount = 0;
  bool failNextStart = false;
  CoreErrorKind failKind = CoreErrorKind.other;
  String? ruleDir;
  Completer<void>? startGate;
  final List<String> configs = [];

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
    configs.add(buildConfig(const StartPlan(inbound: InboundKind.androidTun)));
    if (startGate != null) await startGate!.future;
    if (failNextStart) {
      failNextStart = false;
      _set(CoreState.error);
      throw CoreException('启动失败（测试）', kind: failKind);
    }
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
  Future<String?> ruleSetDir() async => ruleDir;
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
  /// Each group-delay call pops the next map (last one repeats).
  List<Map<String, int?>> latencyQueue = [
    {'新加坡—01': 50, '新加坡—02': 80},
  ];
  int delayCalls = 0;
  Completer<void>? delayGate;
  String? lastTimeoutParam;

  ClashApi make(String secret, int port) {
    return ClashApi(
      secret,
      port: port,
      client: MockClient((req) async {
        final path = req.url.path;
        http.Response json(Object body) => http.Response.bytes(
          utf8.encode(jsonEncode(body)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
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
          return http.Response('', 204);
        }
        if (path == '/group/auto/delay') {
          lastTimeoutParam = req.url.queryParameters['timeout'];
          if (delayGate != null) await delayGate!.future;
          final i = delayCalls < latencyQueue.length
              ? delayCalls
              : latencyQueue.length - 1;
          delayCalls++;
          final map = latencyQueue[i];
          return json({for (final e in map.entries) e.key: e.value ?? 0});
        }
        if (path == '/connections') {
          return json({'uploadTotal': 10, 'downloadTotal': 20});
        }
        return http.Response('', 404);
      }),
    );
  }
}

Future<({AppState state, List<String> notices})> makeState({
  required FakeCore core,
  required FakeClash clash,
}) async {
  SharedPreferences.setMockInitialValues({});
  final storage = Storage();
  await storage.init();
  await storage.saveToken(
    'tok-alice',
    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400,
    'alice',
  );
  await storage.cacheNodes([nodeA, nodeB], owner: 'alice');
  final notices = <String>[];
  final state = AppState(
    api: FakeApi(),
    storage: storage,
    core: core,
    clashFactory: clash.make,
  );
  state.onNotice = notices.add;
  await state.init();
  addTearDown(state.dispose);
  return (state: state, notices: notices);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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

  group('v2.0.8 rule-set error classification', () {
    test('only rule-set messages count as rule file damage', () {
      expect(looksLikeRuleSetError('open geoip-cn.srs: invalid'), isTrue);
      expect(
        looksLikeRuleSetError('rule-set geosite-cn: decode error'),
        isTrue,
      );
      expect(looksLikeRuleSetError('这种连接方式需要你授权，刚才点了「否」'), isFalse);
      expect(looksLikeRuleSetError('bind: address already in use'), isFalse);
    });

    test(
      'UAC decline kind does not trigger rule-set self-heal retry',
      () async {
        final core = FakeCore()
          ..ruleDir = '/tmp/rules'
          ..failNextStart = true
          ..failKind = CoreErrorKind.userCancelled;
        final m = await makeState(core: core, clash: FakeClash());
        await expectLater(m.state.connect(), throwsA(isA<CoreException>()));
        expect(core.startCount, 1);
        expect(m.notices.join(), isNot(contains('规则文件可能损坏')));
      },
    );

    test('rule-set damage retries once without rule-sets', () async {
      final core = FakeCore()
        ..ruleDir = '/tmp/rules'
        ..failNextStart = true
        ..failKind = CoreErrorKind.ruleSetInvalid;
      final m = await makeState(core: core, clash: FakeClash());
      await m.state.connect();
      expect(core.startCount, 2);
      expect(m.notices.join(), contains('规则文件可能损坏'));
      expect(m.state.health, HealthState.healthy);
    });
  });

  group('v2.0.8 latency probe generation', () {
    test('delay timeout is 5000ms', () async {
      final clash = FakeClash();
      final m = await makeState(core: FakeCore(), clash: clash);
      await m.state.connect();
      expect(clash.lastTimeoutParam, '5000');
    });

    test('concurrent refreshLatency awaits the same probe', () async {
      final core = FakeCore();
      final clash = FakeClash();
      final m = await makeState(core: core, clash: clash);
      await m.state.connect();
      final callsBefore = clash.delayCalls;
      clash.delayGate = Completer<void>();
      final f1 = m.state.refreshLatency();
      final f2 = m.state.refreshLatency();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      clash.delayGate!.complete();
      clash.delayGate = null;
      expect(await f1, isTrue);
      expect(await f2, isTrue);
      expect(clash.delayCalls, callsBefore + 1);
    });

    test(
      'first probe failure after connect re-probes before judging',
      () async {
        final clash = FakeClash()
          ..latencyQueue = [
            // 309: one group call per testLatency (fallback is
            // per-node, faked as 404/timeout here), so the queue
            // is first round all-timeout, confirm round OK.
            {'新加坡—01': null, '新加坡—02': null},
            {'新加坡—01': 40, '新加坡—02': 60},
          ];
        final m = await makeState(core: FakeCore(), clash: clash);
        await m.state.connect();
        // First round all-timeout (group + fallback), confirm OK:
        // must end healthy, not 连接异常.
        expect(m.state.health, HealthState.healthy);
      },
    );

    test('stale probe result does not judge the new connection', () async {
      final core = FakeCore();
      final clash = FakeClash();
      final m = await makeState(core: core, clash: clash);
      await m.state.connect();
      expect(m.state.health, HealthState.healthy);
      // Start a probe that will report all-timeout, hold it, then
      // restart the core underneath it.
      clash.latencyQueue = [
        {'新加坡—01': null, '新加坡—02': null},
      ];
      clash.delayGate = Completer<void>();
      final stale = m.state.refreshLatency();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await m.state.disconnect();
      clash.latencyQueue = [
        {'新加坡—01': 40, '新加坡—02': 60},
      ];
      clash.delayGate!.complete();
      clash.delayGate = null;
      await stale;
      await m.state.connect();
      expect(m.state.health, HealthState.healthy);
      expect(m.state.latencyInfo['新加坡—01']?.status, LatencyStatus.ok);
    });
  });

  group('v2.0.8 logout race', () {
    test('logout during a stuck connect keeps the tunnel down', () async {
      final core = FakeCore()..startGate = Completer<void>();
      final m = await makeState(core: core, clash: FakeClash());
      final connecting = m.state.connect();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final loggingOut = m.state.logout();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      core.startGate!.complete();
      await expectLater(connecting, throwsA(isA<CoreException>()));
      await loggingOut;
      expect(m.state.connected, isFalse);
      expect(m.state.token, isNull);
    });
  });

  group('v2.0.8 log export / windows encoding', () {
    test('log header carries the last probe detail', () {
      final out = formatLogExport(
        appVersion: '2.0.8',
        time: DateTime(2026, 12, 31, 14, 11, 57),
        nodeLabel: '新加坡—01',
        modeLabel: '规则',
        healthLabel: '连接异常',
        latencyProbeLine:
            '14:11:55 https://www.gstatic.com/generate_204 新加坡—01=timeout',
        body: 'line',
      );
      expect(out, contains('最近测速：14:11:55'));
      expect(out, contains('gstatic'));
    });

    test('windows runner compiles sources as UTF-8', () {
      final cmake = File('windows/CMakeLists.txt').readAsStringSync();
      expect(cmake, contains('/utf-8'));
    });
  });

  group('version consistency', () {
    // v2.0.8 first release forgot lib/main.dart's appVersion constant,
    // so the UI kept showing 2.0.7 after updating. Keep them in sync.
    // v3.0.0: appBuild must match pubspec's +build too, or
    // same-version update detection compares against a wrong number,
    // and the Windows installer version must match appVersion.
    test('appVersion/appBuild match pubspec and installer', () {
      final main = File('lib/main.dart').readAsStringSync();
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final installer = File('installer/02cloud.iss').readAsStringSync();
      final constant = RegExp(r"const appVersion = '([0-9]+\.[0-9]+\.[0-9]+)';")
          .firstMatch(main)
          ?.group(1);
      final buildConstant = RegExp(r'const appBuild = ([0-9]+);')
          .firstMatch(main)
          ?.group(1);
      final pubspecMatch = RegExp(
        r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)\+([0-9]+)',
        multiLine: true,
      ).firstMatch(pubspec);
      final installerVersion = RegExp(
        r'#define MyAppVersion "([0-9]+\.[0-9]+\.[0-9]+)"',
      ).firstMatch(installer)?.group(1);
      expect(constant, isNotNull);
      expect(buildConstant, isNotNull);
      expect(pubspecMatch, isNotNull);
      expect(installerVersion, isNotNull);
      expect(constant, pubspecMatch!.group(1));
      expect(buildConstant, pubspecMatch.group(2));
      expect(installerVersion, constant);
    });
  });
}
