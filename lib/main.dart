import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import 'src/app_state.dart';
import 'src/core.dart';
import 'src/models.dart';
import 'src/portal_api.dart';

const _gradient = LinearGradient(
  colors: [Color(0xFF3D7BFF), Color(0xFF7B5CFF)],
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
);
const _accent = Color(0xFF5B6CFF);

void main() => runApp(const CloudApp());

class CloudApp extends StatefulWidget {
  const CloudApp({super.key});
  @override
  State<CloudApp> createState() => _CloudAppState();
}

class _CloudAppState extends State<CloudApp> {
  final state = AppState();

  @override
  void initState() {
    super.initState();
    state.init();
  }

  ThemeData _theme(Brightness b) {
    final scheme = ColorScheme.fromSeed(seedColor: _accent, brightness: b);
    return ThemeData(
      colorScheme: scheme,
      useMaterial3: true,
      scaffoldBackgroundColor: b == Brightness.light
          ? const Color(0xFFF7F8FC)
          : const Color(0xFF101018),
      cardTheme: CardThemeData(
        elevation: 0,
        color: b == Brightness.light ? Colors.white : const Color(0xFF1B1B28),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: .5)),
        ),
        margin: EdgeInsets.zero,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: b == Brightness.light
            ? const Color(0xFFF1F2F8)
            : const Color(0xFF1E1E2C),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide.none,
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 16,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final mode = switch (state.ready ? state.storage.themeMode : 'system') {
          'light' => ThemeMode.light,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.system,
        };
        return MaterialApp(
          title: '02 云',
          debugShowCheckedModeBanner: false,
          theme: _theme(Brightness.light),
          darkTheme: _theme(Brightness.dark),
          themeMode: mode,
          home: !state.ready
              ? const Scaffold(body: Center(child: CircularProgressIndicator()))
              : state.loggedIn
              ? HomeShell(state: state)
              : LoginPage(state: state),
        );
      },
    );
  }
}

// ---------------------------------------------------------------- login
class LoginPage extends StatefulWidget {
  final AppState state;
  const LoginPage({super.key, required this.state});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final _user = TextEditingController();
  final _pass = TextEditingController();
  bool _showPass = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _user.text = widget.state.storage.username ?? '';
  }

  Future<void> _login() async {
    if (_user.text.trim().isEmpty || _pass.text.isEmpty) {
      setState(() => _error = '请输入用户名和密码');
      return;
    }
    setState(() => _error = null);
    try {
      await widget.state.login(_user.text, _pass.text);
    } on PortalException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(28, 56, 28, 28),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: ClipOval(
                  child: Image.asset(
                    'assets/logo.png',
                    width: 96,
                    height: 96,
                    fit: BoxFit.cover,
                  ),
                ),
              ),
              const SizedBox(height: 18),
              const Text(
                '02 云',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 40, fontWeight: FontWeight.w800),
              ),
              const SizedBox(height: 6),
              Text(
                '登录账号，自动导入订阅',
                textAlign: TextAlign.center,
                style: TextStyle(color: muted, fontSize: 15),
              ),
              const SizedBox(height: 40),
              TextField(
                controller: _user,
                autocorrect: false,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  hintText: '用户名',
                  prefixIcon: Icon(Icons.person_outline),
                ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _pass,
                obscureText: !_showPass,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _login(),
                decoration: InputDecoration(
                  hintText: '密码',
                  prefixIcon: const Icon(Icons.lock_outline),
                  suffixIcon: IconButton(
                    icon: Icon(
                      _showPass
                          ? Icons.visibility_off_outlined
                          : Icons.visibility_outlined,
                    ),
                    onPressed: () => setState(() => _showPass = !_showPass),
                  ),
                ),
              ),
              if (_error != null || s.loadError != null) ...[
                const SizedBox(height: 14),
                Text(
                  _error ?? s.loadError!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              const SizedBox(height: 22),
              GradientButton(
                label: s.busy ? '登录中…' : '登录',
                onPressed: s.busy ? null : _login,
              ),
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text('还没有账号？', style: TextStyle(color: muted)),
                  TextButton(
                    onPressed: () => launchUrl(
                      Uri.parse('https://02yun.top'),
                      mode: LaunchMode.externalApplication,
                    ),
                    child: const Text('使用邀请码注册'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class GradientButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  const GradientButton({super.key, required this.label, this.onPressed});

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: _gradient,
        borderRadius: BorderRadius.circular(28),
        boxShadow: [
          BoxShadow(
            color: _accent.withValues(alpha: .35),
            blurRadius: 18,
            offset: const Offset(0, 8),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(28),
          onTap: onPressed,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- shell
class HomeShell extends StatefulWidget {
  final AppState state;
  const HomeShell({super.key, required this.state});
  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return Scaffold(
      body: SafeArea(
        child: IndexedStack(
          index: _tab,
          children: [
            _HomeTab(state: s, goNodes: () => setState(() => _tab = 1)),
            _NodesTab(state: s),
            _MeTab(state: s),
          ],
        ),
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.home_outlined),
            selectedIcon: Icon(Icons.home),
            label: '首页',
          ),
          NavigationDestination(
            icon: Icon(Icons.hub_outlined),
            selectedIcon: Icon(Icons.hub),
            label: '节点',
          ),
          NavigationDestination(
            icon: Icon(Icons.person_outline),
            selectedIcon: Icon(Icons.person),
            label: '我的',
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------- home
class _HomeTab extends StatelessWidget {
  final AppState state;
  final VoidCallback goNodes;
  const _HomeTab({required this.state, required this.goNodes});

  @override
  Widget build(BuildContext context) {
    final s = state;
    final me = s.me;
    return RefreshIndicator(
      onRefresh: () => s.refresh(),
      child: ListView(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
        children: [
          Row(
            children: [
              ClipOval(
                child: Image.asset(
                  'assets/logo.png',
                  width: 38,
                  height: 38,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(width: 10),
              const Text(
                '02 云',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.refresh),
                tooltip: '刷新',
                onPressed: () => s.refresh(),
              ),
            ],
          ),
          if (me != null && me.announcement.isNotEmpty) ...[
            const SizedBox(height: 12),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.campaign_outlined, color: _accent),
                    const SizedBox(width: 10),
                    Expanded(child: Text(me.announcement)),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 28),
          Center(child: _PowerButton(state: s)),
          const SizedBox(height: 18),
          Text(
            switch (s.coreState) {
              CoreState.running => '已连接 · ${s.currentNodeLabel}',
              CoreState.starting => '连接中…',
              CoreState.stopping => '断开中…',
              CoreState.error => '连接失败，点按重试',
              CoreState.stopped => '未连接',
            },
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 10),
          Center(child: _LatencyPill(state: s)),
          if (s.connected) ...[
            const SizedBox(height: 10),
            Text(
              '本次会话 ↑ ${fmtBytes(s.sessionTraffic.up)}   ↓ ${fmtBytes(s.sessionTraffic.down)}',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 26),
          if (me != null) _TrafficCard(me: me),
          const SizedBox(height: 14),
          Card(
            child: ListTile(
              leading: const _GradientIcon(Icons.language),
              title: const Text('当前节点'),
              subtitle: Text(s.currentNodeLabel),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _LatencyPill(state: s, compact: true),
                  const Icon(Icons.chevron_right),
                ],
              ),
              onTap: goNodes,
            ),
          ),
        ],
      ),
    );
  }
}

class _GradientIcon extends StatelessWidget {
  final IconData icon;
  const _GradientIcon(this.icon);
  @override
  Widget build(BuildContext context) => Container(
    width: 42,
    height: 42,
    decoration: BoxDecoration(
      gradient: _gradient,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Icon(icon, color: Colors.white, size: 22),
  );
}

class _LatencyPill extends StatelessWidget {
  final AppState state;
  final bool compact;
  const _LatencyPill({required this.state, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final s = state;
    int? ms;
    if (s.selectedNode != 'auto') {
      ms = s.latency[s.selectedNode];
    } else {
      for (final v in s.latency.values) {
        if (v != null && (ms == null || v < ms)) ms = v;
      }
    }
    final label = !s.connected
        ? (compact ? '—' : '连接后测速')
        : s.testingLatency
        ? '测速中…'
        : ms == null
        ? '— ms'
        : '$ms ms';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
      decoration: BoxDecoration(
        color: _accent.withValues(alpha: .12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.bolt, size: 15, color: Color(0xFF22C55E)),
          const SizedBox(width: 3),
          Text(
            label,
            style: const TextStyle(color: _accent, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class _PowerButton extends StatefulWidget {
  final AppState state;
  const _PowerButton({required this.state});
  @override
  State<_PowerButton> createState() => _PowerButtonState();
}

class _PowerButtonState extends State<_PowerButton> {
  bool _pressed = false;

  Future<void> _toggle() async {
    try {
      await widget.state.toggle();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.toString())));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final active = s.connected || s.transitioning;
    return GestureDetector(
      onTapDown: (_) => setState(() => _pressed = true),
      onTapUp: (_) => setState(() => _pressed = false),
      onTapCancel: () => setState(() => _pressed = false),
      onTap: _toggle,
      child: AnimatedScale(
        scale: _pressed ? .95 : 1,
        duration: const Duration(milliseconds: 120),
        curve: Curves.easeOut,
        child: Container(
          width: 168,
          height: 168,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: _accent.withValues(alpha: active ? .25 : .12),
              width: 14,
            ),
          ),
          child: Container(
            margin: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: active
                  ? _gradient
                  : LinearGradient(
                      colors: [Colors.grey.shade400, Colors.grey.shade500],
                    ),
              boxShadow: [
                BoxShadow(
                  color: (active ? _accent : Colors.grey).withValues(
                    alpha: .45,
                  ),
                  blurRadius: 32,
                  offset: const Offset(0, 12),
                ),
              ],
            ),
            child: s.transitioning
                ? const Center(
                    child: SizedBox(
                      width: 44,
                      height: 44,
                      child: CircularProgressIndicator(
                        color: Colors.white,
                        strokeWidth: 3.5,
                      ),
                    ),
                  )
                : const Icon(
                    Icons.power_settings_new,
                    color: Colors.white,
                    size: 58,
                  ),
          ),
        ),
      ),
    );
  }
}

class _TrafficCard extends StatelessWidget {
  final MeInfo me;
  const _TrafficCard({required this.me});

  @override
  Widget build(BuildContext context) {
    final t = me.traffic;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final expiry = t.expiry;
    final expiryText = expiry == null
        ? '永不过期'
        : '${expiry.year}-${expiry.month.toString().padLeft(2, '0')}-${expiry.day.toString().padLeft(2, '0')}'
              '${t.daysLeft != null ? '（剩 ${t.daysLeft} 天）' : ''}';
    final remainRatio = t.total <= 0
        ? 1.0
        : (t.remaining / t.total).clamp(0.0, 1.0);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          children: [
            Row(
              children: [
                const _GradientIcon(Icons.storage),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('剩余流量', style: TextStyle(color: muted)),
                      const SizedBox(height: 3),
                      Text(
                        t.total <= 0
                            ? '不限流量'
                            : '${fmtBytes(t.remaining)} / ${fmtBytes(t.total)}',
                        style: const TextStyle(
                          fontSize: 19,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  width: 58,
                  height: 58,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      CircularProgressIndicator(
                        value: remainRatio,
                        strokeWidth: 6,
                        backgroundColor: _accent.withValues(alpha: .15),
                        color: _accent,
                      ),
                      Center(
                        child: Text(
                          t.total <= 0
                              ? '∞'
                              : '${(remainRatio * 100).round()}%',
                          style: const TextStyle(
                            color: _accent,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: LinearProgressIndicator(
                value: remainRatio,
                minHeight: 9,
                backgroundColor: _accent.withValues(alpha: .15),
                color: _accent,
              ),
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                Icon(Icons.calendar_month_outlined, size: 19, color: muted),
                const SizedBox(width: 8),
                Text('到期时间', style: TextStyle(color: muted)),
                const Spacer(),
                Text(
                  expiryText,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Icon(Icons.bar_chart, size: 19, color: muted),
                const SizedBox(width: 8),
                Text('今日用量', style: TextStyle(color: muted)),
                const Spacer(),
                Text(
                  '${fmtBytes(me.usageToday)} · 近7天 ${fmtBytes(me.usageLast7)}',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- nodes
class _NodesTab extends StatelessWidget {
  final AppState state;
  const _NodesTab({required this.state});

  @override
  Widget build(BuildContext context) {
    final s = state;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '选择节点',
                    style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 4),
                  Text('选择最快的节点连接', style: TextStyle(color: muted)),
                ],
              ),
            ),
            ClipOval(
              child: Image.asset(
                'assets/logo.png',
                width: 44,
                height: 44,
                fit: BoxFit.cover,
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        SegmentedButton<RouteMode>(
          segments: const [
            ButtonSegment(value: RouteMode.rule, label: Text('规则')),
            ButtonSegment(value: RouteMode.global, label: Text('全局')),
            ButtonSegment(value: RouteMode.direct, label: Text('直连')),
          ],
          selected: {s.routeMode},
          onSelectionChanged: (sel) async {
            try {
              await s.setRouteMode(sel.first);
            } catch (e) {
              if (context.mounted) {
                ScaffoldMessenger.of(context)
                    .showSnackBar(SnackBar(content: Text(e.toString())));
              }
            }
          },
        ),
        const SizedBox(height: 18),
        if (s.nodes.isEmpty)
          Card(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Text(
                s.loadError ?? '暂无节点，下拉刷新或重新登录',
                textAlign: TextAlign.center,
              ),
            ),
          ),
        for (final n in s.nodes) ...[
          _NodeCard(state: s, node: n),
          const SizedBox(height: 12),
        ],
        Card(
          child: SwitchListTile(
            secondary: const _GradientIcon(Icons.autorenew),
            title: const Text(
              '自动选择最快节点',
              style: TextStyle(fontWeight: FontWeight.w600),
            ),
            subtitle: const Text('开启后将自动测速并连接'),
            value: s.selectedNode == 'auto',
            onChanged: (v) async {
              if (v) {
                await s.selectNode('auto');
              } else if (s.nodes.isNotEmpty) {
                await s.selectNode(s.nodes.first.name);
              }
            },
          ),
        ),
        const SizedBox(height: 14),
        OutlinedButton.icon(
          onPressed: s.connected && !s.testingLatency
              ? () => s.refreshLatency()
              : null,
          icon: const Icon(Icons.speed),
          label: Text(s.connected ? '重新测速' : '连接后可测速'),
        ),
      ],
    );
  }
}

class _NodeCard extends StatelessWidget {
  final AppState state;
  final PortalNode node;
  const _NodeCard({required this.state, required this.node});

  @override
  Widget build(BuildContext context) {
    final s = state;
    final selected = s.selectedNode == node.name;
    final ms = s.latency[node.name];
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return Card(
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: BorderSide(
          color: selected
              ? _accent.withValues(alpha: .65)
              : Theme.of(context).colorScheme.outlineVariant
                    .withValues(alpha: .5),
          width: selected ? 1.6 : 1,
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: () async {
          try {
            await s.selectNode(node.name);
          } catch (e) {
            if (context.mounted) {
              ScaffoldMessenger.of(context)
                  .showSnackBar(SnackBar(content: Text(e.toString())));
            }
          }
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
          child: Row(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: ms == null && s.connected
                      ? Colors.redAccent
                      : const Color(0xFF22C55E),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      node.name,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'Singapore · ${node.protocolLabel}',
                      style: TextStyle(color: muted, fontSize: 13),
                    ),
                  ],
                ),
              ),
              _SignalBars(ms: ms),
              const SizedBox(width: 8),
              Text(
                ms == null ? '— ms' : '$ms ms',
                style: TextStyle(
                  color: selected ? _accent : muted,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (selected) ...[
                const SizedBox(width: 10),
                Container(
                  width: 26,
                  height: 26,
                  decoration: const BoxDecoration(
                    gradient: _gradient,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(Icons.check, color: Colors.white, size: 16),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _SignalBars extends StatelessWidget {
  final int? ms;
  const _SignalBars({required this.ms});
  @override
  Widget build(BuildContext context) {
    final level = ms == null
        ? 0
        : ms! < 80
        ? 4
        : ms! < 150
        ? 3
        : ms! < 300
        ? 2
        : 1;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (var i = 1; i <= 4; i++)
          Container(
            width: 4,
            height: 5.0 + i * 3,
            margin: const EdgeInsets.only(right: 2),
            decoration: BoxDecoration(
              color: i <= level ? _accent : _accent.withValues(alpha: .18),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------------- me
class _MeTab extends StatelessWidget {
  final AppState state;
  const _MeTab({required this.state});

  @override
  Widget build(BuildContext context) {
    final s = state;
    final me = s.me;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
      children: [
        Row(
          children: [
            ClipOval(
              child: Image.asset(
                'assets/logo.png',
                width: 56,
                height: 56,
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(width: 14),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  me?.username ?? s.storage.username ?? '',
                  style: const TextStyle(
                    fontSize: 21,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                Text(
                  me?.isAdmin == true ? '管理员' : '02 云用户',
                  style: TextStyle(color: muted),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 22),
        Card(
          child: Column(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.play_circle_outline),
                title: const Text('打开自动连接'),
                value: s.storage.autoConnect,
                onChanged: (v) async {
                  await s.storage.setAutoConnect(v);
                  s.poke();
                },
              ),
              const Divider(height: 1, indent: 56),
              ListTile(
                leading: const Icon(Icons.brightness_6_outlined),
                title: const Text('外观'),
                trailing: DropdownButton<String>(
                  value: s.storage.themeMode,
                  underline: const SizedBox.shrink(),
                  items: const [
                    DropdownMenuItem(value: 'system', child: Text('跟随系统')),
                    DropdownMenuItem(value: 'light', child: Text('浅色')),
                    DropdownMenuItem(value: 'dark', child: Text('深色')),
                  ],
                  onChanged: (v) async {
                    if (v == null) return;
                    await s.storage.setThemeMode(v);
                    s.poke();
                  },
                ),
              ),
              const Divider(height: 1, indent: 56),
              ListTile(
                leading: const Icon(Icons.language),
                title: const Text('打开门户'),
                subtitle: const Text('02yun.top'),
                trailing: const Icon(Icons.open_in_new, size: 18),
                onTap: () => launchUrl(
                  Uri.parse('https://02yun.top'),
                  mode: LaunchMode.externalApplication,
                ),
              ),
              const Divider(height: 1, indent: 56),
              ListTile(
                leading: const Icon(Icons.system_update_outlined),
                title: const Text('检查更新'),
                subtitle: Text(
                  me?.latestAndroidVersion == null
                      ? '当前版本 2.0.0'
                      : '当前版本 2.0.0 · 门户最新 ${me!.latestAndroidVersion}',
                ),
                onTap: () async {
                  await s.refresh();
                  if (context.mounted) {
                    final latest = s.me?.latestAndroidVersion;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          latest == null || latest == '2.0.0'
                              ? '已是最新版本'
                              : '门户有新版本 $latest，请到门户下载',
                        ),
                      ),
                    );
                  }
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Card(
          child: ListTile(
            leading: const Icon(Icons.info_outline),
            title: const Text('关于 02 云'),
            subtitle: const Text('版本 2.0.0 · 核心 sing-box（GPL-3.0）'),
            onTap: () => showAboutDialog(
              context: context,
              applicationName: '02 云',
              applicationVersion: '2.0.0',
              applicationIcon: ClipOval(
                child: Image.asset(
                  'assets/logo.png',
                  width: 48,
                  height: 48,
                  fit: BoxFit.cover,
                ),
              ),
              children: const [
                Text(
                  '02 云官方客户端，登录账号自动导入订阅。\n\n'
                  '代理核心：sing-box（https://github.com/SagerNet/sing-box），'
                  'GPL-3.0 开源协议。本应用源码随门户提供。',
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 22),
        OutlinedButton.icon(
          onPressed: () async {
            final ok = await showDialog<bool>(
              context: context,
              builder: (c) => AlertDialog(
                title: const Text('退出登录？'),
                content: const Text('退出后将断开连接，需要重新输入账号密码。'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c, false),
                    child: const Text('取消'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(c, true),
                    child: const Text('退出'),
                  ),
                ],
              ),
            );
            if (ok == true) await s.logout();
          },
          icon: const Icon(Icons.logout),
          label: const Text('退出登录'),
          style: OutlinedButton.styleFrom(
            foregroundColor: Theme.of(context).colorScheme.error,
            padding: const EdgeInsets.symmetric(vertical: 14),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(28),
            ),
          ),
        ),
      ],
    );
  }
}
