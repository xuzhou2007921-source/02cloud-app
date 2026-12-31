import 'dart:async';
import 'dart:convert';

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

  group('v2.0.7 health anti-false-kill', () {
    test('healthy then one failed probe: retest rescues, no restart', () async {
      final core = FakeCore();
      final clash = FakeClash();
      final m = await makeState(core: core, clash: clash);
      await m.state.init();
      await m.state.connect();
      expect(m.state.health, HealthState.healthy);
      await m.state.selectNode('新加坡—01');
      expect(m.state.health, HealthState.healthy);
      // First probe: selected node dead. Retest: alive again.
      clash.latencyQueue = [
        {'新加坡—01': null, '新加坡—02': 80},
        {'新加坡—01': 55, '新加坡—02': 80},
      ];
      clash.delayCalls = 0;
      await m.state.onAppResumed();
      expect(m.state.health, HealthState.healthy);
      expect(core.startCount, 1); // never restarted
    });

    test('two consecutive failures judge problem; auto-heal cooldown '
        'blocks a second restart within a minute', () async {
      final core = FakeCore();
      final clash = FakeClash();
      final m = await makeState(core: core, clash: clash);
      await m.state.init();
      await m.state.connect();
      expect(m.state.health, HealthState.healthy);
      // Everything dead from now on (both probe targets).
      clash.latencyQueue = [
        {'新加坡—01': null, '新加坡—02': null},
      ];
      clash.delayCalls = 0;
      await m.state.onAppResumed();
      // Judged problem and auto-healed exactly once.
      expect(m.state.health, HealthState.problem);
      expect(core.startCount, 2);
      // Recover briefly, then die again inside the cooldown:
      // judged problem but no second auto-restart.
      clash.latencyQueue = [
        {'新加坡—01': 50, '新加坡—02': 80},
      ];
      clash.delayCalls = 0;
      await m.state.onAppResumed();
      expect(m.state.health, HealthState.healthy);
      clash.latencyQueue = [
        {'新加坡—01': null, '新加坡—02': null},
      ];
      clash.delayCalls = 0;
      await m.state.onAppResumed();
      expect(m.state.health, HealthState.problem);
      expect(core.startCount, 2); // cooldown held
      expect(m.state.reconnectHistory.map((r) => r.reason), contains('自动恢复'));
    });
  });

  group('v2.0.7 logout / disconnect', () {
    test('logout during connect leaves no tunnel behind', () async {
      final core = FakeCore()..startGate = Completer<void>();
      final clash = FakeClash();
      final m = await makeState(core: core, clash: clash);
      await m.state.init();
      final connectFuture = m.state.connect().then(
        (_) => 'connected',
        onError: (Object e) => 'error: $e',
      );
      // Let connect reach the gated core start.
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final logoutFuture = m.state.logout();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      core.startGate!.complete();
      await logoutFuture;
      await connectFuture;
      expect(m.state.connected, isFalse);
      expect(m.state.token, isNull);
      expect(core.stopCount, greaterThanOrEqualTo(1));
    });

    test('disconnectAndWait confirms stopped', () async {
      final core = FakeCore();
      final clash = FakeClash();
      final m = await makeState(core: core, clash: clash);
      await m.state.init();
      await m.state.connect();
      expect(await m.state.disconnectAndWait(), isTrue);
      expect(m.state.connected, isFalse);
    });
  });

  group('v2.0.7 rule-set self-heal', () {
    test('start failure with rule-sets retries without them', () async {
      // v2.0.8: only a rule-set error triggers the retry.
      final core = FakeCore()
        ..ruleDir = '/tmp/rules'
        ..failNextStart = true
        ..failKind = CoreErrorKind.ruleSetInvalid;
      final clash = FakeClash();
      final m = await makeState(core: core, clash: clash);
      await m.state.init();
      await m.state.connect();
      expect(core.startCount, 2);
      expect(core.configs.first, contains('rule_set'));
      expect(core.configs.last, isNot(contains('rule_set')));
      expect(m.state.health, HealthState.healthy);
      expect(m.notices.join(), contains('规则文件'));
    });

    test('missing rule-sets in rule mode is announced, not silent', () async {
      final core = FakeCore(); // ruleDir null
      final clash = FakeClash();
      final m = await makeState(core: core, clash: clash);
      await m.state.init();
      await m.state.connect();
      expect(m.notices.join(), contains('规则文件没准备好'));
    });
  });

  group('v2.0.7 log header / dialog guard', () {
    test('header carries message, latency, reconnects; still sanitized', () {
      final out = formatLogExport(
        appVersion: '2.0.7',
        time: DateTime(2026, 12, 31, 13, 44, 18),
        nodeLabel: '新加坡—01',
        modeLabel: '规则',
        healthLabel: '连接异常',
        healthMessage: '当前节点连不上，可以换个节点试试',
        transportLabel: 'TUN',
        latencyLines: const ['新加坡—01：连不上', '新加坡—02：80 ms'],
        reconnectLines: const ['13:44:09 自动恢复'],
        body: 'dial node1.secret-example.com password=hunter2',
      );
      expect(out, contains('提示：当前节点连不上'));
      expect(out, contains('测速：新加坡—01：连不上'));
      expect(out, contains('最近重连：13:44:09 自动恢复'));
      expect(out, contains('连接方式：TUN'));
      expect(out, isNot(contains('secret-example.com')));
      expect(out, isNot(contains('hunter2')));
    });

    test('DialogGuard only closes once', () {
      final g = DialogGuard();
      expect(g.tryClose(), isTrue);
      expect(g.tryClose(), isFalse);
      expect(g.isOpen, isFalse);
    });
  });
}
