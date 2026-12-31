// 310: in-app subscription reset.
// PortalApi request shape, AppState success/failure/ambiguous
// paths, reconnect with new credentials when connected.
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

PortalNode node(String cred) => PortalNode(
  name: '新加坡—01',
  protocol: 'hysteria2',
  host: 'a.example.com',
  port: 443,
  credential: cred,
  params: const {},
);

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

  group('310 portal api', () {
    test('reset posts to client endpoint with bearer token', () async {
      late http.Request seen;
      final api = PortalApi(
        MockClient((req) async {
          seen = req;
          return http.Response(
            jsonEncode({'success': true}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      await api.resetSubscription('tok-1');
      expect(seen.method, 'POST');
      expect(seen.url.path, '/api/client/reset-subscription');
      expect(seen.headers['Authorization'], 'Bearer tok-1');
    });

    test('server error surfaces as PortalException with status', () async {
      final api = PortalApi(
        MockClient(
          (req) async => http.Response(
            jsonEncode({'success': false, 'error': '重置太频繁，请稍后再试'}),
            429,
            headers: {'content-type': 'application/json'},
          ),
        ),
      );
      await expectLater(
        api.resetSubscription('tok-1'),
        throwsA(
          isA<PortalException>()
              .having((e) => e.status, 'status', 429)
              .having((e) => e.message, 'message', contains('太频繁')),
        ),
      );
    });
  });

  group('310 app state reset', () {
    test('success pulls new nodes, stays disconnected', () async {
      final env = await makeEnv();
      expect(env.state.nodes.single.credential, 'old-cred');
      final ok = await env.state.resetSubscription();
      expect(ok, isTrue);
      expect(env.api.resetCalls, 1);
      expect(env.state.nodes.single.credential, 'new-cred');
      expect(env.state.connected, isFalse);
      expect(env.state.resettingSubscription, isFalse);
    });

    test('failure keeps old nodes and says so', () async {
      final env = await makeEnv(resetError: PortalException('重置失败，请稍后再试', 502));
      // 502 is ambiguous: refresh shows unchanged nodes -> failure.
      final ok = await env.state.resetSubscription();
      expect(ok, isFalse);
      expect(env.state.nodes.single.credential, 'old-cred');
    });

    test('definite failure (429) keeps old nodes, no refresh swap', () async {
      final env = await makeEnv(
        resetError: PortalException('重置太频繁，请稍后再试', 429),
      );
      final ok = await env.state.resetSubscription();
      expect(ok, isFalse);
      expect(env.state.nodes.single.credential, 'old-cred');
      expect(
        env.api.configCalls,
        2,
        reason: 'init refresh + baseline refresh, no pull after failure',
      );
    });

    test('ambiguous timeout but rotation happened: new nodes win', () async {
      final env = await makeEnv(
        resetError: PortalException('连接 02 云网站超时，请检查网络'),
        rotateOnError: true,
      );
      final ok = await env.state.resetSubscription();
      expect(ok, isTrue);
      expect(env.state.nodes.single.credential, 'new-cred');
    });

    test('connected: reconnects with new credentials', () async {
      final env = await makeEnv();
      await env.state.connect();
      expect(env.state.connected, isTrue);
      final startsBefore = env.core.starts;
      final ok = await env.state.resetSubscription();
      expect(ok, isTrue);
      expect(env.state.nodes.single.credential, 'new-cred');
      expect(env.state.connected, isTrue);
      expect(env.core.starts, greaterThan(startsBefore));
    });

    test('transitioning core: reset rejected, nothing rotated', () async {
      final env = await makeEnv();
      env.core.forceState(CoreState.starting);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final ok = await env.state.resetSubscription();
      expect(ok, isFalse);
      expect(env.api.resetCalls, 0);
      expect(env.state.nodes.single.credential, 'old-cred');
    });

    test('stale first refresh retried until new nodes land', () async {
      final env = await makeEnv();
      env.api.configSequence = [
        [node('old-cred')],
        [node('new-cred')],
      ];
      final ok = await env.state.resetSubscription();
      expect(ok, isTrue);
      expect(env.state.nodes.single.credential, 'new-cred');
    });

    test(
      'new nodes never land: tunnel stopped, freshness invalidated',
      () async {
        final env = await makeEnv();
        await env.state.connect();
        expect(env.state.connected, isTrue);
        env.api.configSequence = [
          [node('old-cred')],
        ];
        final ok = await env.state.resetSubscription();
        expect(ok, isTrue, reason: 'reset itself succeeded server-side');
        expect(env.state.connected, isFalse);
        expect(env.state.nodesVerified, isFalse);
      },
    );

    test('deduped second reset keeps working tunnel and nodes', () async {
      final env = await makeEnv();
      await env.state.connect();
      expect(await env.state.resetSubscription(), isTrue);
      expect(env.state.connected, isTrue);
      expect(env.state.nodes.single.credential, 'new-cred');
      final startsBefore = env.core.starts;
      // Server dedupes a repeat within 20s: nothing rotates, so
      // unchanged nodes must NOT be read as a failed pull.
      env.api.dedupedNext = true;
      expect(await env.state.resetSubscription(), isTrue);
      expect(env.state.connected, isTrue);
      expect(env.state.nodesVerified, isTrue);
      expect(env.core.starts, startsBefore);
    });

    test('double reset while busy is rejected', () async {
      final env = await makeEnv();
      final gate = Completer<void>();
      env.api.resetGate = gate;
      final first = env.state.resetSubscription();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(env.state.resettingSubscription, isTrue);
      final second = await env.state.resetSubscription();
      expect(second, isFalse);
      gate.complete();
      expect(await first, isTrue);
      expect(env.api.resetCalls, 1);
    });
  });
}

class FakeApi extends PortalApi {
  List<PortalNode> current;
  final PortalException? resetError;
  final bool rotateOnError;
  int resetCalls = 0;
  int configCalls = 0;
  Completer<void>? resetGate;

  /// When set, config() returns these lists in order (last repeats)
  /// instead of [current] — simulates a superseded/stale refresh.
  List<List<PortalNode>>? configSequence;
  FakeApi(this.current, {this.resetError, this.rotateOnError = false});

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
  }) async {
    configCalls++;
    final seq = configSequence;
    if (seq != null && seq.isNotEmpty) {
      return seq.length == 1 ? seq.first : seq.removeAt(0);
    }
    return current;
  }

  bool dedupedNext = false;

  @override
  Future<bool> resetSubscription(String token) async {
    resetCalls++;
    if (resetGate != null) await resetGate!.future;
    if (resetError != null) {
      if (rotateOnError) current = [node('new-cred')];
      throw resetError!;
    }
    if (dedupedNext) return true;
    current = [node('new-cred')];
    return false;
  }

  @override
  Future<void> logout(String token) async {}
}

class FakeCore implements ProxyCore {
  CoreState _state = CoreState.stopped;
  final _c = StreamController<CoreState>.broadcast();
  int starts = 0;
  void forceState(CoreState s) => _set(s);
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
    starts++;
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
  Future<String> fetchLogs() async => 'fake log';
  @override
  Future<void> clearLogs() async {}
  @override
  Future<String?> lastError() async => null;
}

ClashApi fakeClash(String secret, int port) => ClashApi(
  secret,
  port: port,
  client: MockClient((req) async {
    final path = req.url.path;
    http.Response json(Object body) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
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
      return http.Response('', 204);
    }
    if (path == '/group/auto/delay') return json({'新加坡—01': 50});
    if (path.startsWith('/proxies/') && path.endsWith('/delay')) {
      return json({'delay': 42});
    }
    if (path == '/connections') {
      return json({'uploadTotal': 10, 'downloadTotal': 20});
    }
    return http.Response('', 404);
  }),
);

Future<({AppState state, FakeApi api, FakeCore core})> makeEnv({
  PortalException? resetError,
  bool rotateOnError = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  final storage = Storage();
  await storage.init();
  await storage.saveToken(
    'tok-alice',
    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 86400,
    'alice',
  );
  await storage.cacheNodes([node('old-cred')], owner: 'alice');
  final api = FakeApi(
    [node('old-cred')],
    resetError: resetError,
    rotateOnError: rotateOnError,
  );
  final core = FakeCore();
  final state = AppState(
    api: api,
    storage: storage,
    core: core,
    clashFactory: fakeClash,
  );
  await state.init();
  addTearDown(state.dispose);
  return (state: state, api: api, core: core);
}
