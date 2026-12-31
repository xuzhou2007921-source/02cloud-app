import 'dart:async';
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

// 3.0.0+302: Android interface-monitor self-heal (health all-fail
// forces an interface refresh + re-probe), log upload, register
// double-submit/uncertain-result fixes.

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

http.Response jsonResp(Object body, int status) => http.Response.bytes(
  utf8.encode(jsonEncode(body)),
  status,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

class FakeApi extends PortalApi {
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
}

class FakeCore implements ProxyCore, InterfaceRefresher {
  CoreState _state = CoreState.stopped;
  final _controller = StreamController<CoreState>.broadcast();
  int startCount = 0;
  int refreshCount = 0;
  void Function()? onRefreshInterface;

  void _set(CoreState s) {
    _state = s;
    _controller.add(s);
  }

  @override
  Future<void> refreshInterface() async {
    refreshCount++;
    onRefreshInterface?.call();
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
    buildConfig(const StartPlan(inbound: InboundKind.androidTun));
    _set(CoreState.running);
  }

  @override
  Future<void> recoverStaleState() async {}
  @override
  Future<void> stop() async => _set(CoreState.stopped);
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
  Map<String, int?> latency = {'新加坡—01': null, '新加坡—02': null};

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
        if (path == '/version') return http.Response('{}', 200);
        if (path == '/proxies' && req.method == 'GET') {
          return json({
            'proxies': {
              'proxy': {'now': 'auto'},
              'auto': {'now': '新加坡—01'},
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
          return http.Response('', 204);
        }
        if (path == '/group/auto/delay') {
          return json({for (final e in latency.entries) e.key: e.value ?? 0});
        }
        if (path == '/connections') {
          return json({'uploadTotal': 10, 'downloadTotal': 20});
        }
        return http.Response('', 404);
      }),
    );
  }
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

  group('health all-fail forces interface refresh', () {
    test('refresh + re-probe recovers without reconnect', () async {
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
      final clash = FakeClash();
      // The interface refresh is what makes nodes reachable again.
      core.onRefreshInterface = () =>
          clash.latency = {'新加坡—01': 42, '新加坡—02': null};
      final state = AppState(
        api: FakeApi(),
        storage: storage,
        core: core,
        clashFactory: clash.make,
      );
      addTearDown(state.dispose);
      await state.init();
      await state.connect();
      expect(core.refreshCount, 1);
      expect(state.health, HealthState.healthy);
      expect(core.startCount, 1); // recovered without auto-heal reconnect
    });
  });

  group('register uncertain result', () {
    test('502 tells the user to just log in', () async {
      final api = PortalApi(
        MockClient((req) async => jsonResp({'success': false}, 502)),
      );
      await expectLater(
        api.register(
          inviteCode: '',
          qqEmail: '123456@qq.com',
          username: 'friend_1',
          password: 'password8',
        ),
        throwsA(
          isA<PortalException>().having(
            (e) => e.message,
            'message',
            contains('注册可能已经成功'),
          ),
        ),
      );
    });

    test('400 rejection keeps the server message', () async {
      final api = PortalApi(
        MockClient(
          (req) async =>
              jsonResp({'success': false, 'error': '用户名已被注册'}, 400),
        ),
      );
      await expectLater(
        api.register(
          inviteCode: '',
          qqEmail: '123456@qq.com',
          username: 'friend_1',
          password: 'password8',
        ),
        throwsA(
          isA<PortalException>().having((e) => e.message, 'm', '用户名已被注册'),
        ),
      );
    });
  });

  group('log upload', () {
    test('payload has agreed fields, bearer token, no secrets', () async {
      http.Request? seen;
      final api = PortalApi(
        MockClient((req) async {
          seen = req;
          return jsonResp({'success': true, 'ok': true}, 200);
        }),
      );
      await api.uploadLog(
        'tok-123',
        logText: 'sanitized log',
        appVersion: '3.0.0',
        buildCode: 302,
        platform: 'android',
        osVersion: 'Android 14',
        node: '自动 · 新加坡—01',
        mode: '规则',
        health: '连接异常',
      );
      expect(seen?.url.path, '/api/client/log-upload');
      expect(seen?.headers['Authorization'], 'Bearer tok-123');
      expect(jsonDecode(seen!.body), {
        'log_text': 'sanitized log',
        'app_version': '3.0.0',
        'build_code': 302,
        'platform': 'android',
        'os_version': 'Android 14',
        'node': '自动 · 新加坡—01',
        'mode': '规则',
        'health': '连接异常',
      });
    });

    test('server failure surfaces plain message', () async {
      final api = PortalApi(
        MockClient(
          (req) async =>
              jsonResp({'success': false, 'error': '日志太大了'}, 413),
        ),
      );
      await expectLater(
        api.uploadLog(
          'tok',
          logText: 'x',
          appVersion: '3.0.0',
          buildCode: 302,
          platform: 'android',
          osVersion: '',
          node: '',
          mode: '',
          health: '',
        ),
        throwsA(
          isA<PortalException>().having((e) => e.message, 'm', '日志太大了'),
        ),
      );
    });
  });
}
