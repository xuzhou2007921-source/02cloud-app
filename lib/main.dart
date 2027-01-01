import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import 'src/app_state.dart';
import 'src/core.dart';
import 'src/models.dart';
import 'src/portal_api.dart';
import 'src/updater.dart';
import 'src/windows_platform.dart';

const appVersion = '3.0.0';

/// Build number, matching pubspec's `+312`. Same-version
/// re-releases bump only this; update detection compares it when
/// the server reports a build_code for the same version.
const appBuild = 312;

/// Desktop layout (side rail + centered column) applies on Windows
/// wide windows only; Android keeps the phone UI at every size.
bool get _isWindows => Platform.isWindows;

const _gradient = LinearGradient(
  colors: [Color(0xFFD6336C), Color(0xFFE14B78)],
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
);
const _accent = Color(0xFFE14B78);
const _greenDark = Color(0xFF22C55E);
const _greenLight = Color(0xFF047857);
const _amberDark = Color(0xFFF59E0B);
const _amberLight = Color(0xFFB45309);
const _redDark = Color(0xFFEF4444);
const _redLight = Color(0xFFB91C1C);

Color _greenOf(BuildContext c) => _isDark(c) ? _greenDark : _greenLight;
Color _amberOf(BuildContext c) => _isDark(c) ? _amberDark : _amberLight;
Color _redOf(BuildContext c) => _isDark(c) ? _redDark : _redLight;

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  if (!_isWindows) {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }
  runApp(const CloudApp());
}

bool _isDark(BuildContext c) => Theme.of(c).brightness == Brightness.dark;
Color _surface(BuildContext c) =>
    _isDark(c) ? const Color(0xFF2A1A22) : Colors.white;
Color _muted(BuildContext c) => Theme.of(c).colorScheme.onSurfaceVariant;

SystemUiOverlayStyle _overlayStyle(BuildContext c) => SystemUiOverlayStyle(
  statusBarColor: Colors.transparent,
  statusBarIconBrightness: _isDark(c) ? Brightness.light : Brightness.dark,
  systemNavigationBarColor: Colors.transparent,
  systemNavigationBarDividerColor: Colors.transparent,
  systemNavigationBarIconBrightness: _isDark(c)
      ? Brightness.light
      : Brightness.dark,
);

void _snack(BuildContext context, String msg) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(msg)));
}

class CloudApp extends StatefulWidget {
  const CloudApp({super.key});
  @override
  State<CloudApp> createState() => _CloudAppState();
}

class _CloudAppState extends State<CloudApp> {
  final state = AppState();
  final _messengerKey = GlobalKey<ScaffoldMessengerState>();
  StreamSubscription<String>? _traySub;

  @override
  void initState() {
    super.initState();
    state.appVersion = appVersion;
    state.appBuild = appBuild;
    state.onNotice = (msg) {
      _messengerKey.currentState
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(msg)));
    };
    state.init();
    if (_isWindows) {
      _traySub = WindowsPlatform.instance.trayActions.listen((action) async {
        switch (action) {
          case 'connect':
            if (!state.loggedIn) {
              await WindowsPlatform.instance.showWindow();
              break;
            }
            try {
              await state.connect();
            } on CoreException catch (e) {
              _messengerKey.currentState?.showSnackBar(
                SnackBar(content: Text(e.message)),
              );
            } catch (_) {}
          case 'disconnect':
            await state.disconnect();
          case 'quit':
            // Real quit: disconnect first (stops core, restores the
            // system proxy), then let the runner close the app.
            await state.disconnect();
            await WindowsPlatform.instance.exitApp();
        }
      });
    }
  }

  @override
  void dispose() {
    _traySub?.cancel();
    super.dispose();
  }

  ThemeData _theme(Brightness b) {
    final dark = b == Brightness.dark;
    final scheme = ColorScheme.fromSeed(seedColor: _accent, brightness: b)
        .copyWith(
          primary: _accent,
          onSurface: dark ? const Color(0xFFF7E8ED) : const Color(0xFF2B1E24),
          onSurfaceVariant: dark
              ? const Color(0xFFC4A3AE)
              : const Color(0xFF8A6B74),
          outlineVariant: dark
              ? const Color(0xFF452733)
              : const Color(0xFFF3D3DC),
        );
    return ThemeData(
      colorScheme: scheme,
      useMaterial3: true,
      scaffoldBackgroundColor: dark
          ? const Color(0xFF1D1117)
          : const Color(0xFFFFF5F7),
      splashFactory: InkSparkle.splashFactory,
      cardTheme: CardThemeData(
        elevation: 0,
        color: dark ? const Color(0xFF2A1A22) : Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(
            color: dark ? const Color(0xFF452733) : const Color(0xFFF3D3DC),
          ),
        ),
        margin: EdgeInsets.zero,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: dark ? const Color(0xFF33202A) : const Color(0xFFFBE7ED),
        hintStyle: TextStyle(color: scheme.onSurfaceVariant),
        prefixIconColor: scheme.onSurfaceVariant,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: const BorderSide(color: _accent, width: 1.6),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 16,
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? Colors.white : null,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (s) => s.contains(WidgetState.selected) ? _accent : null,
        ),
        trackOutlineColor: const WidgetStatePropertyAll(Colors.transparent),
      ),
      dialogTheme: DialogThemeData(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        backgroundColor: dark ? const Color(0xFF33202A) : Colors.white,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: dark ? const Color(0xFF33202A) : Colors.white,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        showDragHandle: true,
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: dark
            ? const Color(0xFF3D2430)
            : const Color(0xFF2B1E24),
        contentTextStyle: const TextStyle(color: Colors.white, fontSize: 14),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        insetPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant.withValues(alpha: dark ? .35 : .55),
        thickness: .7,
        space: 1,
      ),
      textTheme: const TextTheme(
        titleLarge: TextStyle(fontSize: 21, fontWeight: FontWeight.w700),
        titleMedium: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
        bodyMedium: TextStyle(fontSize: 14.5, height: 1.35),
        bodySmall: TextStyle(fontSize: 12.5, height: 1.35),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: state,
      builder: (context, _) {
        final mode = switch (state.ready ? state.storage.themeMode : 'light') {
          'light' => ThemeMode.light,
          'dark' => ThemeMode.dark,
          _ => ThemeMode.system,
        };
        return MaterialApp(
          title: '02 云',
          scaffoldMessengerKey: _messengerKey,
          debugShowCheckedModeBanner: false,
          theme: _theme(Brightness.light),
          darkTheme: _theme(Brightness.dark),
          themeMode: mode,
          home: !state.ready
              ? const _Splash()
              : !state.loggedIn
              ? LoginPage(state: state)
              : _forcedUpdate(state) != null
              ? _ForcedUpdatePage(state: state, update: _forcedUpdate(state)!)
              : HomeShell(state: state),
        );
      },
    );
  }
}

/// The update the server demands before this version may keep
/// being used, or null. When non-null the whole app is blocked
/// behind [_ForcedUpdatePage] — a real intercept, not a dismissible
/// dialog (P1-17).
ClientUpdate? _forcedUpdate(AppState s) {
  final u = s.me?.updateFor(isWindows: _isWindows);
  if (u == null) return null;
  return u.isForcedFor(appVersion) ? u : null;
}

class _ForcedUpdatePage extends StatelessWidget {
  final AppState state;
  final ClientUpdate update;
  const _ForcedUpdatePage({required this.state, required this.update});

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: _overlayStyle(context),
        child: Scaffold(
          body: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: _DesktopCenter(
                maxWidth: 420,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: ClipOval(
                        child: Image.asset(
                          'assets/logo.png',
                          width: 84,
                          height: 84,
                          fit: BoxFit.cover,
                        ),
                      ),
                    ),
                    const SizedBox(height: 22),
                    Text(
                      '需要更新到 ${update.version}',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '当前版本 $appVersion 太旧了，更新后才能继续使用。'
                      '你的登录和设置都会保留。'
                      '${update.releaseNotes.trim().isEmpty ? '' : '\n\n${update.releaseNotes.trim()}'}',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: _muted(context), height: 1.45),
                    ),
                    const SizedBox(height: 26),
                    GradientButton(
                      label: '立即更新',
                      onPressed: () =>
                          checkForUpdate(context, state, manual: true),
                    ),
                    const SizedBox(height: 12),
                    TextButton(
                      onPressed: () => launchUrl(
                        Uri.parse('https://02yun.top'),
                        mode: LaunchMode.externalApplication,
                      ),
                      child: const Text('打开 02yun.top 登录后下载'),
                    ),
                    if (state.connected)
                      TextButton(
                        onPressed: () => state.disconnect(),
                        child: const Text('断开连接'),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Splash extends StatelessWidget {
  const _Splash();
  @override
  Widget build(BuildContext context) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: _overlayStyle(context),
      child: Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipOval(
                child: Image.asset(
                  'assets/logo.png',
                  width: 84,
                  height: 84,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(height: 22),
              const SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(
                  strokeWidth: 3,
                  color: _accent,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Soft card: surface + hairline + subtle shadow (no hard outline).
class _Card extends StatelessWidget {
  final Widget child;
  final VoidCallback? onTap;
  final EdgeInsetsGeometry? padding;
  final Color? borderColor;
  final Color? color;
  const _Card({
    required this.child,
    this.onTap,
    this.padding,
    this.borderColor,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    final dark = _isDark(context);
    final radius = BorderRadius.circular(20);
    final inner = padding == null
        ? child
        : Padding(padding: padding!, child: child);
    return Container(
      decoration: BoxDecoration(
        color: color ?? _surface(context),
        borderRadius: radius,
        border: Border.all(
          color:
              borderColor ??
              (dark
                  ? Colors.white.withValues(alpha: .06)
                  : Colors.black.withValues(alpha: .04)),
          width: borderColor == null ? 1 : 1.4,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: dark ? .25 : .045),
            blurRadius: 18,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: onTap == null
          ? inner
          : Material(
              color: Colors.transparent,
              borderRadius: radius,
              clipBehavior: Clip.antiAlias,
              child: InkWell(onTap: onTap, child: inner),
            ),
    );
  }
}

/// Press-scale feedback (native feel: responds on finger-down).
class _Pressable extends StatefulWidget {
  final Widget child;
  final VoidCallback? onTap;
  const _Pressable({required this.child, this.onTap});
  @override
  State<_Pressable> createState() => _PressableState();
}

class _PressableState extends State<_Pressable> {
  bool _down = false;
  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: widget.onTap == null
          ? null
          : (_) => setState(() => _down = true),
      onTapUp: widget.onTap == null
          ? null
          : (_) => setState(() => _down = false),
      onTapCancel: () => setState(() => _down = false),
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _down ? .97 : 1,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOut,
        child: widget.child,
      ),
    );
  }
}

/// Subtle staggered entrance for list items.
class _FadeIn extends StatelessWidget {
  final Widget child;
  final int index;
  const _FadeIn({super.key, required this.child, this.index = 0});
  @override
  Widget build(BuildContext context) {
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: Duration(milliseconds: 320 + index * 45),
      curve: Curves.easeOutCubic,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: Transform.translate(
          offset: Offset(0, 10 * (1 - t)),
          child: child,
        ),
      ),
      child: child,
    );
  }
}

class _GradientIcon extends StatelessWidget {
  final IconData icon;
  final double size;
  const _GradientIcon(this.icon, {this.size = 40});
  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      gradient: _gradient,
      borderRadius: BorderRadius.circular(size * .3),
      boxShadow: [
        BoxShadow(
          color: _accent.withValues(alpha: .3),
          blurRadius: 10,
          offset: const Offset(0, 4),
        ),
      ],
    ),
    child: Icon(icon, color: Colors.white, size: size * .54),
  );
}

/// Tinted icon square used consistently in 我的 / settings rows.
class _TintIcon extends StatelessWidget {
  final IconData icon;
  const _TintIcon(this.icon);
  @override
  Widget build(BuildContext context) => Container(
    width: 38,
    height: 38,
    decoration: BoxDecoration(
      color: _accent.withValues(alpha: _isDark(context) ? .2 : .11),
      borderRadius: BorderRadius.circular(11),
    ),
    child: Icon(icon, color: _accent, size: 20),
  );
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
    // 308: Enter key / double tap while a login is in flight.
    if (widget.state.busy) return;
    if (_user.text.trim().isEmpty || _pass.text.isEmpty) {
      setState(() => _error = '请输入用户名或 QQ 邮箱和密码');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _error = null);
    try {
      await widget.state.login(_user.text, _pass.text);
    } on PortalException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final error = _error ?? s.loadError;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: _overlayStyle(context),
      child: Scaffold(
        body: SafeArea(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              28,
              48,
              28,
              28 + MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: _DesktopCenter(
              maxWidth: 420,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _FadeIn(
                    child: Center(
                      child: Container(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: _accent.withValues(alpha: .25),
                              blurRadius: 28,
                              offset: const Offset(0, 10),
                            ),
                          ],
                        ),
                        child: ClipOval(
                          child: Image.asset(
                            'assets/logo.png',
                            width: 88,
                            height: 88,
                            fit: BoxFit.cover,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  const _FadeIn(
                    index: 1,
                    child: Text(
                      '02 云',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 34,
                        fontWeight: FontWeight.w800,
                        letterSpacing: .5,
                      ),
                    ),
                  ),
                  const SizedBox(height: 6),
                  _FadeIn(
                    index: 2,
                    child: Text(
                      '登录账号，自动导入订阅',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: _muted(context), fontSize: 14.5),
                    ),
                  ),
                  if (s.authExpired) ...[
                    const SizedBox(height: 22),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 11,
                      ),
                      decoration: BoxDecoration(
                        color: _amberOf(context)
                            .withValues(alpha: _isDark(context) ? .16 : .1),
                        borderRadius: BorderRadius.circular(13),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            s.connected
                                ? '登录已过期，连接先保留着。重新登录后会自动恢复，不用断开。'
                                : '登录已过期，请重新登录。',
                            style: TextStyle(
                              color: _amberOf(context),
                              fontSize: 13.5,
                              height: 1.4,
                            ),
                          ),
                          if (s.connected)
                            Align(
                              alignment: Alignment.centerRight,
                              child: TextButton(
                                onPressed: () => s.disconnect(),
                                child: const Text('断开连接'),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 38),
                  _FadeIn(
                    index: 3,
                    child: TextField(
                      controller: _user,
                      autocorrect: false,
                      keyboardType: TextInputType.emailAddress,
                      autofillHints: const [
                        AutofillHints.username,
                        AutofillHints.email,
                      ],
                      textInputAction: TextInputAction.next,
                      style: const TextStyle(fontSize: 16),
                      decoration: const InputDecoration(
                        hintText: '用户名或 QQ 邮箱',
                        prefixIcon: Icon(Icons.person_outline, size: 21),
                      ),
                    ),
                  ),
                  const SizedBox(height: 13),
                  _FadeIn(
                    index: 4,
                    child: TextField(
                      controller: _pass,
                      obscureText: !_showPass,
                      autofillHints: const [AutofillHints.password],
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _login(),
                      style: const TextStyle(fontSize: 16),
                      decoration: InputDecoration(
                        hintText: '密码',
                        prefixIcon: const Icon(Icons.lock_outline, size: 21),
                        suffixIcon: IconButton(
                          icon: Icon(
                            _showPass
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            size: 21,
                          ),
                          onPressed: () =>
                              setState(() => _showPass = !_showPass),
                        ),
                      ),
                    ),
                  ),
                  AnimatedSize(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOut,
                    child: error == null
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.only(top: 14),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: _redOf(context).withValues(
                                  alpha: _isDark(context) ? .16 : .09,
                                ),
                                borderRadius: BorderRadius.circular(13),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.error_outline,
                                    size: 18,
                                    color: _redOf(context),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      error,
                                      style: TextStyle(
                                        color: _redOf(context),
                                        fontSize: 13.5,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                  ),
                  const SizedBox(height: 22),
                  _FadeIn(
                    index: 5,
                    child: GradientButton(
                      label: s.busy ? '登录中…' : '登录',
                      loading: s.busy,
                      onPressed: s.busy ? null : _login,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        '还没有账号？',
                        style: TextStyle(color: _muted(context), fontSize: 14),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => RegisterPage(state: s),
                          ),
                        ),
                        child: const Text(
                          '注册账号',
                          style: TextStyle(
                            color: _accent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// In-app registration: QQ email (invite code optional), same checks as
/// the website. Success logs straight in (AppState.register) and
/// pops back to the root, which is now the home page.
class RegisterPage extends StatefulWidget {
  final AppState state;
  const RegisterPage({super.key, required this.state});
  @override
  State<RegisterPage> createState() => _RegisterPageState();
}

class _RegisterPageState extends State<RegisterPage> {
  final _invite = TextEditingController();
  final _qq = TextEditingController();
  final _code = TextEditingController();
  final _user = TextEditingController();
  final _pass = TextEditingController();
  final _pass2 = TextEditingController();
  bool _showPass = false;
  bool _submitting = false;
  String? _error;

  /// Server registration rules; null while loading or when the fetch
  /// failed — the code field stays hidden then, and if the server
  /// does require a code its error message (and the re-fetch below)
  /// brings the field up instead of dead-ending the user.
  RegisterConfig? _config;
  bool _selfHealed = false;
  bool _sendingCode = false;
  int _cooldown = 0;
  int _codeExpiresMinutes = 10;
  Timer? _cooldownTimer;
  String _codeSentTo = '';

  bool get _codeRequired =>
      (_config?.emailCodeRequired ?? false) && !(_config?.closed ?? false);

  @override
  void initState() {
    super.initState();
    _qq.addListener(_onQqChanged);
    _loadConfig();
  }

  Future<void> _loadConfig() async {
    try {
      final config = await widget.state.fetchRegisterConfig();
      // A late answer must not hide a code field the self-heal
      // below already brought up.
      if (mounted && !_selfHealed) setState(() => _config = config);
    } catch (_) {
      // Keep the plain form for now; _register retries the fetch
      // before submitting, and the server error self-heals too.
    }
  }

  void _onQqChanged() {
    // The code is bound to the address it was sent to.
    if (_qq.text.trim().toLowerCase() != _codeSentTo && _code.text.isNotEmpty) {
      _code.clear();
    }
  }

  void _startCooldown(int seconds) {
    _cooldownTimer?.cancel();
    setState(() => _cooldown = seconds.clamp(1, 600));
    _cooldownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() => _cooldown -= 1);
      if (_cooldown <= 0) timer.cancel();
    });
  }

  void _showSendError(String message) {
    // The inline error sits below the password fields, off-screen
    // while the keyboard is up; mirror it in a SnackBar.
    setState(() => _error = message);
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _sendCode() async {
    if (_sendingCode || _cooldown > 0 || _submitting) return;
    final qq = _qq.text.trim();
    if (!qqEmailRegExp.hasMatch(qq.toLowerCase())) {
      _showSendError('先填正确的 QQ 邮箱，再获取验证码');
      return;
    }
    if ((_config?.inviteOnly ?? false) && _invite.text.trim().isEmpty) {
      _showSendError('先填邀请码，再获取验证码');
      return;
    }
    setState(() {
      _error = null;
      _sendingCode = true;
    });
    try {
      final sent = await widget.state.sendEmailCode(
        qqEmail: qq,
        inviteCode: _invite.text,
      );
      if (!mounted) return;
      _codeSentTo = qq.toLowerCase();
      if (_qq.text.trim().toLowerCase() != _codeSentTo) _code.clear();
      _codeExpiresMinutes = (sent.expiresInSeconds / 60).ceil().clamp(1, 60);
      _startCooldown(sent.cooldownSeconds);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('验证码已发到你的 QQ 邮箱，$_codeExpiresMinutes 分钟内有效，没收到看一下垃圾箱'),
        ),
      );
    } on PortalException catch (e) {
      if (!mounted) return;
      _showSendError(
        e.message.contains('超时') ? '${e.message}，验证码可能已经发出，先看一下邮箱' : e.message,
      );
      if (e.retryAfter != null && e.retryAfter! > 0) {
        _startCooldown(e.retryAfter!);
      }
    } catch (e) {
      if (mounted) _showSendError('验证码没发出去，请稍后再试');
    } finally {
      if (mounted) setState(() => _sendingCode = false);
    }
  }

  @override
  void dispose() {
    _cooldownTimer?.cancel();
    _qq.removeListener(_onQqChanged);
    for (final c in [_invite, _qq, _code, _user, _pass, _pass2]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _register() async {
    // Enter in the last field and the button both land here; a
    // second submit while one is in flight used to race and report
    // 用户名已被注册 for the account the first submit just created.
    if (_submitting || _sendingCode || widget.state.busy) return;
    // Claim the submit slot before any await (config retry below),
    // so a double tap cannot run two registrations.
    setState(() => _submitting = true);
    // Config never arrived (fetch failed at page open): retry once
    // now, so invite/closed/code rules are right before submitting.
    if (_config == null) {
      await _loadConfig();
      if (!mounted) return;
    }
    final problem = validateRegistration(
      inviteCode: _invite.text,
      qqEmail: _qq.text,
      username: _user.text,
      password: _pass.text,
      confirmPassword: _pass2.text,
      emailCode: _code.text,
      emailCodeRequired: _codeRequired,
      inviteRequired: _config?.inviteOnly ?? false,
    );
    if (problem != null) {
      setState(() {
        _error = problem;
        _submitting = false;
      });
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() => _error = null);
    try {
      await widget.state.register(
        inviteCode: _invite.text,
        qqEmail: _qq.text,
        username: _user.text,
        password: _pass.text,
        emailCode: _code.text,
      );
      if (mounted) {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
    } on PortalException catch (e) {
      if (mounted) {
        setState(() => _error = e.message);
        // The server requires a code but this page did not know
        // (config fetch failed, or the switch flipped after the
        // page opened): show the code field so the user can finish
        // here instead of starting over.
        if (!_codeRequired && e.message.contains('验证码')) {
          _selfHealed = true;
          setState(
            () => _config = RegisterConfig(
              registrationMode: _config?.registrationMode ?? 'open',
              emailCodeRequired: true,
              adminQq: _config?.adminQq ?? '',
            ),
          );
        }
      }
    } catch (e) {
      if (mounted) setState(() => _error = '注册失败，请稍后再试');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  Widget _field(
    int index,
    TextEditingController controller, {
    required String fieldKey,
    required String hint,
    required IconData icon,
    bool obscure = false,
    TextInputType? keyboardType,
    List<String>? autofillHints,
    TextInputAction action = TextInputAction.next,
    VoidCallback? onSubmitted,
    Widget? suffix,
    int? maxLength,
    List<TextInputFormatter>? inputFormatters,
  }) {
    return _FadeIn(
      key: ValueKey(fieldKey),
      index: index,
      child: TextField(
        controller: controller,
        autocorrect: false,
        obscureText: obscure,
        keyboardType: keyboardType,
        autofillHints: autofillHints,
        textInputAction: action,
        onSubmitted: onSubmitted == null ? null : (_) => onSubmitted(),
        maxLength: maxLength,
        inputFormatters: inputFormatters,
        style: const TextStyle(fontSize: 16),
        decoration: InputDecoration(
          hintText: hint,
          prefixIcon: Icon(icon, size: 21),
          suffixIcon: suffix,
          counterText: maxLength == null ? null : '',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: _overlayStyle(context),
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          title: const Text(
            '注册账号',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
        ),
        body: SafeArea(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              28,
              20,
              28,
              28 + MediaQuery.viewInsetsOf(context).bottom,
            ),
            child: _DesktopCenter(
              maxWidth: 420,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _FadeIn(
                    child: Text(
                      (_config?.closed ?? false)
                          ? '现在暂停注册。已经有账号的可以直接登录。${(_config?.adminQq.isNotEmpty ?? false) ? '有问题联系管理员 QQ ${_config!.adminQq}。' : ''}'
                          : (_config?.inviteOnly ?? false)
                          ? '填邀请码和 QQ 邮箱注册${_codeRequired ? '，还要填邮箱验证码' : ''}。注册完直接登录。'
                          : '填 QQ 邮箱就能注册，邀请码有就填、没有也能注册${_codeRequired ? '，还要填邮箱验证码' : ''}。注册完直接登录。',
                      style: TextStyle(color: _muted(context), fontSize: 14.5),
                    ),
                  ),
                  const SizedBox(height: 24),
                  _field(
                    1,
                    _invite,
                    fieldKey: 'invite',
                    hint: (_config?.inviteOnly ?? false)
                        ? '邀请码（必填）'
                        : '邀请码（选填）',
                    icon: Icons.confirmation_number_outlined,
                  ),
                  const SizedBox(height: 13),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: _field(
                          2,
                          _qq,
                          fieldKey: 'qq',
                          hint: _codeRequired ? 'QQ 邮箱' : 'QQ 邮箱（数字@qq.com）',
                          icon: Icons.mail_outline,
                          keyboardType: TextInputType.emailAddress,
                          autofillHints: const [AutofillHints.email],
                        ),
                      ),
                      if (_codeRequired) ...[
                        const SizedBox(width: 10),
                        _FadeIn(
                          index: 2,
                          child: SizedBox(
                            height: 56,
                            child: OutlinedButton(
                              onPressed:
                                  (_sendingCode || _cooldown > 0 || _submitting)
                                  ? null
                                  : _sendCode,
                              child: Text(
                                _sendingCode
                                    ? '发送中…'
                                    : _cooldown > 90
                                    ? '${(_cooldown / 60).ceil()} 分钟后重发'
                                    : _cooldown > 0
                                    ? '$_cooldown 秒后重发'
                                    : '获取验证码',
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (_codeRequired) ...[
                    const SizedBox(height: 13),
                    _field(
                      3,
                      _code,
                      fieldKey: 'code',
                      hint: '邮箱验证码（6 位数字）',
                      icon: Icons.pin_outlined,
                      keyboardType: TextInputType.number,
                      autofillHints: const [AutofillHints.oneTimeCode],
                      maxLength: 6,
                      inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    ),
                    const SizedBox(height: 6),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        '点「获取验证码」后，验证码会发到上面填的 QQ 邮箱，$_codeExpiresMinutes 分钟内有效。没收到先看垃圾箱。',
                        style: TextStyle(
                          color: _muted(context),
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 13),
                  _field(
                    3,
                    _user,
                    fieldKey: 'user',
                    hint: '用户名（3-20 位字母、数字或下划线）',
                    icon: Icons.person_outline,
                    autofillHints: const [AutofillHints.newUsername],
                  ),
                  const SizedBox(height: 13),
                  _field(
                    4,
                    _pass,
                    fieldKey: 'pass',
                    hint: '密码（至少 8 位）',
                    icon: Icons.lock_outline,
                    obscure: !_showPass,
                    autofillHints: const [AutofillHints.newPassword],
                    suffix: IconButton(
                      icon: Icon(
                        _showPass
                            ? Icons.visibility_off_outlined
                            : Icons.visibility_outlined,
                        size: 21,
                      ),
                      onPressed: () => setState(() => _showPass = !_showPass),
                    ),
                  ),
                  const SizedBox(height: 13),
                  _field(
                    5,
                    _pass2,
                    fieldKey: 'pass2',
                    hint: '再输入一次密码',
                    icon: Icons.lock_outline,
                    obscure: !_showPass,
                    action: TextInputAction.done,
                    onSubmitted: _register,
                  ),
                  AnimatedSize(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOut,
                    child: _error == null
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.only(top: 14),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: _redOf(context).withValues(
                                  alpha: _isDark(context) ? .16 : .09,
                                ),
                                borderRadius: BorderRadius.circular(13),
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.error_outline,
                                    size: 18,
                                    color: _redOf(context),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      _error!,
                                      style: TextStyle(
                                        color: _redOf(context),
                                        fontSize: 13.5,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                  ),
                  const SizedBox(height: 22),
                  _FadeIn(
                    index: 6,
                    child: GradientButton(
                      label: (_config?.closed ?? false)
                          ? '现在暂停注册'
                          : s.busy || _submitting
                          ? '注册中…'
                          : '注册并登录',
                      loading:
                          (s.busy || _submitting) &&
                          !(_config?.closed ?? false),
                      onPressed:
                          (s.busy || _submitting || (_config?.closed ?? false))
                          ? null
                          : _register,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        '已经有账号？',
                        style: TextStyle(color: _muted(context), fontSize: 14),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text(
                          '去登录',
                          style: TextStyle(
                            color: _accent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// On Windows, centers [child] in a max-width column so wide windows
/// don't stretch the phone layout; a pass-through elsewhere.
class _DesktopCenter extends StatelessWidget {
  final double maxWidth;
  final Widget child;
  const _DesktopCenter({required this.maxWidth, required this.child});

  @override
  Widget build(BuildContext context) {
    if (!_isWindows) return child;
    return Center(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: child,
      ),
    );
  }
}

class GradientButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final bool loading;
  const GradientButton({
    super.key,
    required this.label,
    this.onPressed,
    this.loading = false,
  });

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    return _Pressable(
      onTap: onPressed,
      child: AnimatedOpacity(
        opacity: enabled || loading ? 1 : .55,
        duration: const Duration(milliseconds: 160),
        child: Container(
          height: 54,
          decoration: BoxDecoration(
            gradient: _gradient,
            borderRadius: BorderRadius.circular(27),
            boxShadow: [
              BoxShadow(
                color: _accent.withValues(alpha: .35),
                blurRadius: 18,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (loading) ...[
                const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.4,
                    color: Colors.white,
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Text(
                label,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 检查更新：有新版就弹框，点「立即更新」在 app 内下载、校验，
/// 然后交给系统安装（安卓）或运行安装包覆盖安装（Windows）。
///
/// [manual] 为 false 时是启动后的静默检查：不刷新、不提示「已是
/// 最新」，用户点过「暂不更新」的版本不再弹（手动检查仍会弹）。
/// 服务器下发的 min_version 高于当前版本时强制更新，不能暂缓。
bool _updateCheckInFlight = false;

Future<void> checkForUpdate(
  BuildContext context,
  AppState s, {
  bool manual = true,
}) async {
  // 308: startup check + manual tap must not stack dialogs or
  // start two downloads of the same package.
  if (_updateCheckInFlight) return;
  _updateCheckInFlight = true;
  try {
    await _checkForUpdateInner(context, s, manual: manual);
  } finally {
    _updateCheckInFlight = false;
  }
}

Future<void> _checkForUpdateInner(
  BuildContext context,
  AppState s, {
  bool manual = true,
}) async {
  if (manual) await s.refresh();
  if (!context.mounted) return;
  final update = s.me?.updateFor(isWindows: _isWindows);
  // Newer version, or same version with a higher build number
  // (same-version re-release). No build_code from the server
  // means version-only comparison, as before.
  if (update == null || !update.isNewerThan(appVersion, appBuild)) {
    if (manual) {
      _snack(
        context,
        _forcedUpdate(s) != null ? '这个版本太旧了，请打开 02yun.top 登录后下载最新版' : '已是最新版本',
      );
    }
    return;
  }
  final forced = update.isForcedFor(appVersion);
  if (!manual &&
      !forced &&
      s.storage.dismissedUpdateVersion == update.dismissKey) {
    return;
  }
  if (!update.canInstallInApp) {
    if (manual || forced) {
      _snack(
        context,
        compareVersions(update.version, appVersion) == 0
            ? '有更新可以装，打开 02yun.top 登录后下载'
            : '有新版本 ${update.version}，打开 02yun.top 登录后下载',
      );
    }
    return;
  }
  if (_isWindows && !Updater.windowsIsInstalled()) {
    // 便携版没法在 app 内覆盖，引导去网站下安装版。
    final go = await showDialog<bool>(
      context: context,
      barrierDismissible: !forced,
      builder: (c) => PopScope(
        canPop: !forced,
        child: AlertDialog(
          title: Text(
            compareVersions(update.version, appVersion) == 0
                ? '有更新可以装'
                : '有新版本 ${update.version}',
          ),
          content: const Text(
            '你现在用的是便携版，没法在 app 里直接更新。'
            '请打开 02yun.top 登录后下载 Windows 安装版，装好以后就能在 app 里点更新了。',
          ),
          actions: [
            if (!forced)
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('暂不更新'),
              ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('打开网站'),
            ),
          ],
        ),
      ),
    );
    if (go == true) {
      await launchUrl(
        Uri.parse('https://02yun.top'),
        mode: LaunchMode.externalApplication,
      );
    } else if (!forced) {
      await s.storage.setDismissedUpdateVersion(update.dismissKey);
    }
    return;
  }
  final sizeText = update.size > 0 ? '，大小 ${fmtBytes(update.size)}' : '';
  final notes = update.releaseNotes.trim();
  final go = await showDialog<bool>(
    context: context,
    barrierDismissible: !forced,
    builder: (c) => PopScope(
      canPop: !forced,
      child: AlertDialog(
        title: Text(
          forced
              ? '需要更新到 ${update.version}'
              : compareVersions(update.version, appVersion) == 0
              ? '有更新可以装'
              : '有新版本 ${update.version}',
        ),
        content: Text(
          '${notes.isEmpty ? '' : '$notes\n\n'}'
          '当前版本 $appVersion$sizeText。点「立即更新」会在 app 里下载并安装，'
          '你的登录和设置都会保留。'
          '${compareVersions(update.version, appVersion) == 0 ? '这次版本号不变，装好后还是显示 $appVersion。' : ''}'
          '${forced ? '\n\n这个版本太旧了，更新后才能继续使用。' : ''}',
        ),
        actions: [
          if (!forced)
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('暂不更新'),
            ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('立即更新'),
          ),
        ],
      ),
    ),
  );
  if (go != true) {
    if (!forced) await s.storage.setDismissedUpdateVersion(update.dismissKey);
    return;
  }
  if (!context.mounted) return;
  await _downloadAndInstall(context, s, update);
}

Future<void> _downloadAndInstall(
  BuildContext context,
  AppState s,
  ClientUpdate update,
) async {
  final token = s.token;
  if (token == null) {
    _snack(context, '请先登录再更新');
    return;
  }
  if (!_isWindows && !await Updater.androidCanInstall()) {
    if (!context.mounted) return;
    final open = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('还差一步'),
        content: const Text(
          '安卓需要你先允许 02 云安装更新：点「去打开开关」，'
          '在系统设置里打开「允许安装未知应用」，然后回来再点一次「检查更新」。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('以后再说'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('去打开开关'),
          ),
        ],
      ),
    );
    if (open == true) await Updater.androidOpenInstallSettings();
    return;
  }
  if (!context.mounted) return;
  // (received, total, bytesPerSecond) — speed is smoothed here so
  // the dialog can show the combined multi-source rate.
  final progress = ValueNotifier<(int, int, double)>((0, update.size, 0));
  final speedWatch = Stopwatch()..start();
  var speedLastBytes = -1;
  var speedLastMs = 0;
  var speedEma = 0.0;
  final cancel = UpdateDownloadCancel();
  // Download in the background of a progress dialog; the dialog is
  // closed exactly once, when the download finishes or fails.
  // dialogOpen guards every pop: a failure after the dialog was
  // already closed must not pop the page underneath (P1-1).
  final dialogGuard = DialogGuard();
  void closeProgressDialog() {
    if (!dialogGuard.tryClose()) return;
    if (context.mounted) {
      Navigator.of(context, rootNavigator: true).pop();
    }
  }

  final downloadFuture = Updater.download(
    token,
    update,
    onProgress: (received, total) {
      final nowMs = speedWatch.elapsedMilliseconds;
      if (speedLastBytes < 0) {
        speedLastBytes = received;
        speedLastMs = nowMs;
      } else if (nowMs - speedLastMs >= 500 && received > speedLastBytes) {
        final instant =
            (received - speedLastBytes) * 1000 / (nowMs - speedLastMs);
        speedEma = speedEma == 0 ? instant : speedEma * 0.6 + instant * 0.4;
        speedLastBytes = received;
        speedLastMs = nowMs;
      }
      progress.value = (received, total, speedEma);
    },
    cancel: cancel,
  );
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => PopScope(
        canPop: false,
        child: AlertDialog(
          title: Text('正在下载 ${update.version}'),
          content: ValueListenableBuilder<(int, int, double)>(
            valueListenable: progress,
            builder: (_, v, _) {
              final (received, total, speed) = v;
              final speedText = speed >= 1024 * 1024
                  ? ' · ${(speed / 1024 / 1024).toStringAsFixed(1)} MB/s'
                  : speed >= 1024
                  ? ' · ${(speed / 1024).toStringAsFixed(0)} KB/s'
                  : '';
              final ratio = total > 0
                  ? (received / total).clamp(0.0, 1.0)
                  : null;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  LinearProgressIndicator(value: ratio),
                  const SizedBox(height: 12),
                  Text(
                    total > 0
                        ? '${fmtBytes(received)} / ${fmtBytes(total)}'
                              '（${(ratio! * 100).toStringAsFixed(0)}%）$speedText'
                        : '已下载 ${fmtBytes(received)}$speedText',
                  ),
                  const SizedBox(height: 6),
                  const Text('下载完会自动校验，校验通过才会安装。'),
                ],
              );
            },
          ),
          actions: [
            TextButton(onPressed: cancel.cancel, child: const Text('取消下载')),
          ],
        ),
      ),
    ),
  );
  try {
    final file = await downloadFuture;
    if (!context.mounted) return;
    closeProgressDialog();
    if (_isWindows) {
      final wasConnected = s.connected;
      if (wasConnected) await s.storage.setResumeAfterUpdate(true);
      // Really disconnect first and confirm the core stopped:
      // the elevated helper must release its files before the
      // installer replaces them (Windows P1-2).
      final stopped = await s.disconnectAndWait();
      if (!stopped) {
        await s.storage.setResumeAfterUpdate(false);
        if (context.mounted) {
          _snack(context, '没能断开连接，已取消安装。请先手动断开，再点检查更新。');
        }
        return;
      }
      // Remember what we are installing; if the next launch is
      // still on this version, the install did not take and the
      // user is told (see AppState.init).
      await s.storage.setPendingUpdateVersion(
        update.version,
        buildCode: update.buildCode ?? 0,
      );
      try {
        await Updater.windowsLaunchInstaller(file);
      } catch (_) {
        await s.storage.setPendingUpdateVersion('');
        await s.storage.setResumeAfterUpdate(false);
        if (context.mounted) {
          _snack(
            context,
            '安装包没能打开，更新取消。'
            '${s.me?.clientConfig.updateFallbackHint ?? '请打开 02yun.top 登录后下载安装。'}',
          );
        }
        if (wasConnected) {
          try {
            await s.connect();
          } catch (_) {}
        }
        return;
      }
      if (context.mounted) {
        _snack(context, '下载完成，正在安装，app 会自动重新打开');
      }
      await WindowsPlatform.instance.exitApp();
    } else {
      // Package name + newer versionCode + same signing certificate
      // as this app, on top of the SHA-256 check during download.
      try {
        await Updater.androidVerifyApk(file);
      } catch (_) {
        try {
          await file.delete();
        } catch (_) {}
        rethrow;
      }
      if (s.connected) {
        if (!context.mounted) return;
        final go = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('安装时会先断开连接'),
            content: const Text(
              '点「开始安装」会先断开当前连接，再打开系统安装界面。'
              '装好后打开 02 云会自动重新连接；如果取消安装，回来也会自动恢复连接。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('先不更新'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('开始安装'),
              ),
            ],
          ),
        );
        if (go != true) {
          if (context.mounted) _snack(context, '已取消更新，连接保持不变');
          return;
        }
        await s.storage.setResumeAfterUpdate(true);
        final stopped = await s.disconnectAndWait();
        if (!stopped) {
          await s.storage.setResumeAfterUpdate(false);
          if (context.mounted) {
            _snack(context, '没能断开连接，已取消安装。请先手动断开，再点检查更新。');
          }
          return;
        }
      }
      await Updater.androidInstall(file);
    }
  } on PortalException catch (e) {
    closeProgressDialog();
    if (!context.mounted) return;
    if (e.isAuth) {
      await s.markAuthExpired();
    }
    if (context.mounted) _snack(context, e.message);
  } catch (_) {
    closeProgressDialog();
    if (!context.mounted) return;
    _snack(
      context,
      '更新失败，请稍后再试。${s.me?.clientConfig.updateFallbackHint ?? ''}',
    );
  } finally {
    progress.dispose();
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
  void initState() {
    super.initState();
    // Silent update check a few seconds after opening (reuses the
    // /api/client/me data already fetched at login); quiet when the
    // user already tapped 暂不更新 for this version.
    Future<void>.delayed(const Duration(seconds: 3), () {
      if (!mounted || !widget.state.loggedIn) return;
      checkForUpdate(context, widget.state, manual: false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final pages = [
      _HomeTab(
        state: s,
        goNodes: () => setState(() => _tab = 1),
        goMe: () => setState(() => _tab = 2),
      ),
      _NodesTab(state: s),
      _MeTab(state: s),
    ];
    final pageStack = Stack(
      children: [
        for (var i = 0; i < pages.length; i++)
          ExcludeFocus(
            excluding: _tab != i,
            child: ExcludeSemantics(
              excluding: _tab != i,
              child: AnimatedOpacity(
                opacity: _tab == i ? 1 : 0,
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOut,
                child: IgnorePointer(
                  ignoring: _tab != i,
                  child: AnimatedSlide(
                    offset: _tab == i ? Offset.zero : const Offset(0, .012),
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOut,
                    child: pages[i],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: _overlayStyle(context),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Desktop: side rail + centered max-width content column.
          final desktop = _isWindows && constraints.maxWidth >= 900;
          return Scaffold(
            body: SafeArea(
              bottom: false,
              child: desktop
                  ? Row(
                      children: [
                        _SideRail(
                          state: s,
                          index: _tab,
                          onChanged: (i) => setState(() => _tab = i),
                        ),
                        Expanded(
                          child: Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 780),
                              child: pageStack,
                            ),
                          ),
                        ),
                      ],
                    )
                  : pageStack,
            ),
            bottomNavigationBar: desktop
                ? null
                : _BottomBar(
                    index: _tab,
                    onChanged: (i) => setState(() => _tab = i),
                  ),
          );
        },
      ),
    );
  }
}

/// Desktop side rail (Windows wide windows): brand, the same three
/// destinations as the bottom bar, connection state + version footer.
class _SideRail extends StatelessWidget {
  final AppState state;
  final int index;
  final ValueChanged<int> onChanged;
  const _SideRail({
    required this.state,
    required this.index,
    required this.onChanged,
  });

  static const _items = [
    (Icons.home_outlined, Icons.home, '首页'),
    (Icons.hub_outlined, Icons.hub, '节点'),
    (Icons.person_outline, Icons.person, '我的'),
  ];

  @override
  Widget build(BuildContext context) {
    final dark = _isDark(context);
    final s = state;
    return Container(
      width: 216,
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF24141D) : Colors.white,
        border: Border(
          right: BorderSide(
            color: dark
                ? Colors.white.withValues(alpha: .07)
                : Colors.black.withValues(alpha: .055),
            width: .7,
          ),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(16, 22, 16, 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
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
              const SizedBox(width: 11),
              const Text(
                '02 云',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
              ),
            ],
          ),
          const SizedBox(height: 30),
          for (var i = 0; i < _items.length; i++) ...[
            _SideRailItem(
              icon: _items[i].$1,
              selectedIcon: _items[i].$2,
              label: _items[i].$3,
              selected: index == i,
              onTap: () => onChanged(i),
            ),
            const SizedBox(height: 6),
          ],
          const Spacer(),
          Row(
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: s.healthy
                      ? _greenOf(context)
                      : s.hasProblem
                      ? _redOf(context)
                      : s.connected
                      ? _amberOf(context)
                      : _muted(context),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  switch (s.health) {
                    HealthState.healthy =>
                      '已连接${s.transportLabel == null ? '' : ' · ${s.transportLabel}'}',
                    HealthState.problem => '连接异常',
                    HealthState.checking || HealthState.connecting => '连接中…',
                    HealthState.disconnected => '未连接',
                  },
                  style: TextStyle(color: _muted(context), fontSize: 12.5),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '版本 $appVersion',
            style: TextStyle(
              color: _muted(context).withValues(alpha: .75),
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }
}

class _SideRailItem extends StatelessWidget {
  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _SideRailItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final dark = _isDark(context);
    final color = selected ? _accent : _muted(context);
    return Material(
      color: selected
          ? _accent.withValues(alpha: dark ? .22 : .12)
          : Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          child: Row(
            children: [
              Icon(selected ? selectedIcon : icon, size: 21, color: color),
              const SizedBox(width: 12),
              Text(
                label,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  color: selected ? _accent : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Slim mockup-style bottom bar: clean surface, hairline top divider,
/// compact soft-tinted sliding indicator, brand-colored selected
/// icon+label, blends into the system gesture area (edge-to-edge).
class _BottomBar extends StatelessWidget {
  final int index;
  final ValueChanged<int> onChanged;
  const _BottomBar({required this.index, required this.onChanged});

  static const _items = [
    (Icons.home_outlined, Icons.home, '首页'),
    (Icons.hub_outlined, Icons.hub, '节点'),
    (Icons.person_outline, Icons.person, '我的'),
  ];

  @override
  Widget build(BuildContext context) {
    final dark = _isDark(context);
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    return Container(
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF24141D) : Colors.white,
        border: Border(
          top: BorderSide(
            color: dark
                ? Colors.white.withValues(alpha: .07)
                : Colors.black.withValues(alpha: .055),
            width: .7,
          ),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: dark ? .3 : .05),
            blurRadius: 16,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      padding: EdgeInsets.only(bottom: bottomInset > 0 ? bottomInset - 4 : 6),
      child: SizedBox(
        height: 58,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final itemW = constraints.maxWidth / _items.length;
            return Stack(
              children: [
                AnimatedPositioned(
                  duration: const Duration(milliseconds: 280),
                  curve: Curves.easeOutCubic,
                  left: itemW * index + (itemW - 56) / 2,
                  top: 6,
                  child: Container(
                    width: 56,
                    height: 30,
                    decoration: BoxDecoration(
                      color: _accent.withValues(alpha: dark ? .24 : .13),
                      borderRadius: BorderRadius.circular(15),
                    ),
                  ),
                ),
                Row(
                  children: [
                    for (var i = 0; i < _items.length; i++)
                      Expanded(
                        child: _BottomBarItem(
                          icon: _items[i].$1,
                          selectedIcon: _items[i].$2,
                          label: _items[i].$3,
                          selected: index == i,
                          onTap: () => onChanged(i),
                        ),
                      ),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _BottomBarItem extends StatefulWidget {
  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  const _BottomBarItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.onTap,
  });
  @override
  State<_BottomBarItem> createState() => _BottomBarItemState();
}

class _BottomBarItemState extends State<_BottomBarItem> {
  bool _down = false;
  @override
  Widget build(BuildContext context) {
    final color = widget.selected
        ? _accent
        : _muted(context).withValues(alpha: .85);
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => setState(() => _down = true),
        onTapUp: (_) => setState(() => _down = false),
        onTapCancel: () => setState(() => _down = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _down ? .92 : 1,
          duration: const Duration(milliseconds: 110),
          curve: Curves.easeOut,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SizedBox(
                height: 30,
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 180),
                  transitionBuilder: (child, anim) =>
                      ScaleTransition(scale: anim, child: child),
                  child: Icon(
                    widget.selected ? widget.selectedIcon : widget.icon,
                    key: ValueKey(widget.selected),
                    size: 23,
                    color: color,
                  ),
                ),
              ),
              const SizedBox(height: 2),
              AnimatedDefaultTextStyle(
                duration: const Duration(milliseconds: 180),
                style: TextStyle(
                  fontSize: 11.5,
                  height: 1.1,
                  fontWeight: widget.selected
                      ? FontWeight.w600
                      : FontWeight.w500,
                  color: color,
                ),
                child: Text(widget.label),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------- home
class _HomeTab extends StatelessWidget {
  final AppState state;
  final VoidCallback goNodes;
  final VoidCallback goMe;
  const _HomeTab({
    required this.state,
    required this.goNodes,
    required this.goMe,
  });

  @override
  Widget build(BuildContext context) {
    final s = state;
    final me = s.me;
    return RefreshIndicator(
      color: _accent,
      onRefresh: () => s.refresh(),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(20, 10, 20, 28),
        children: [
          Row(
            children: [
              ClipOval(
                child: Image.asset(
                  'assets/logo.png',
                  width: 36,
                  height: 36,
                  fit: BoxFit.cover,
                ),
              ),
              const SizedBox(width: 10),
              const Text(
                '02 云',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
              ),
              const Spacer(),
              IconButton(
                icon: const Icon(Icons.refresh, size: 21),
                tooltip: '刷新',
                color: _muted(context),
                onPressed: () => s.refresh(),
              ),
              _Pressable(
                onTap: goMe,
                child: ClipOval(
                  child: Image.asset(
                    'assets/logo.png',
                    width: 34,
                    height: 34,
                    fit: BoxFit.cover,
                  ),
                ),
              ),
            ],
          ),
          if (s.showAnnouncement) ...[
            const SizedBox(height: 12),
            _AnnouncementStrip(state: s),
          ],
          if (s.me != null && !s.me!.traffic.enable) ...[
            const SizedBox(height: 12),
            const _AccountAlertStrip(
              message: '账号已停用，节点暂不可用，请联系管理员处理。',
              severe: true,
            ),
          ],
          if (s.me != null && s.me!.warnings.isNotEmpty) ...[
            for (final w in s.me!.warnings) ...[
              const SizedBox(height: 10),
              _AccountAlertStrip(
                message: w.message,
                severe: w.level == 'critical' || w.level == 'danger',
              ),
            ],
          ],
          if (s.refreshError != null) ...[
            const SizedBox(height: 12),
            _RefreshErrorStrip(state: s),
          ],
          if (s.updateFailureNotice != null) ...[
            const SizedBox(height: 12),
            _AccountAlertStrip(message: s.updateFailureNotice!, severe: false),
          ],
          if (s.connected && s.transportNotice != null) ...[
            const SizedBox(height: 12),
            _AccountAlertStrip(message: s.transportNotice!, severe: false),
          ],
          const SizedBox(height: 30),
          Center(child: _PowerButton(state: s)),
          const SizedBox(height: 18),
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 240),
            child: Text(
              switch (s.health) {
                HealthState.healthy =>
                  '已连接 · ${s.currentNodeLabel}'
                      '${_isWindows && s.transportLabel != null ? ' · ${s.transportLabel}' : ''}',
                HealthState.checking => '已启动，正在检查节点…',
                HealthState.problem => '连接异常 · ${s.currentNodeLabel}',
                HealthState.connecting => '连接中…',
                HealthState.disconnected =>
                  s.coreState == CoreState.stopping
                      ? '断开中…'
                      : s.coreState == CoreState.error
                      ? '连接失败，点按重试'
                      : '未连接',
              },
              key: ValueKey((s.health, s.coreState)),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 18,
                fontWeight: FontWeight.w600,
                color: s.coreState == CoreState.error || s.hasProblem
                    ? _redOf(context)
                    : null,
              ),
            ),
          ),
          if (s.coreState == CoreState.error) ...[
            const SizedBox(height: 6),
            Center(
              child: TextButton.icon(
                onPressed: () => Navigator.of(context)
                    .push(MaterialPageRoute(builder: (_) => LogPage(state: s))),
                icon: const Icon(Icons.article_outlined, size: 16),
                label: Text(
                  s.lastError == null || s.lastError!.isEmpty
                      ? '查看日志'
                      : '${s.lastError} · 查看日志',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                style: TextButton.styleFrom(
                  foregroundColor: _redOf(context),
                  textStyle: const TextStyle(fontSize: 13),
                ),
              ),
            ),
          ] else if (s.connected || s.hasProblem) ...[
            if (s.connected) ...[
              const SizedBox(height: 10),
              Center(child: _LatencyPill(state: s)),
            ],
            if (s.healthMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                s.healthMessage!,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: s.hasProblem ? _redOf(context) : _muted(context),
                  fontSize: 13,
                ),
              ),
            ],
            if (s.hasProblem) ...[
              const SizedBox(height: 10),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: () async {
                      try {
                        await s.reconnect();
                      } catch (e) {
                        if (context.mounted) _snack(context, e.toString());
                      }
                    },
                    icon: const Icon(Icons.refresh, size: 17),
                    label: const Text('重新连接'),
                  ),
                  const SizedBox(width: 10),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final switched = await s.switchToBestNode();
                      if (!switched) goNodes();
                    },
                    icon: const Icon(Icons.swap_horiz, size: 17),
                    label: const Text('换个节点'),
                  ),
                ],
              ),
            ],
            if (s.connected) ...[
              const SizedBox(height: 9),
              Text(
                s.trafficError
                    ? '本次流量读不到（连接可能异常）'
                    : '本次会话 ↑ ${fmtBytes(s.sessionTraffic.up)}   ↓ ${fmtBytes(s.sessionTraffic.down)}'
                          '\n实时 ↑ ${fmtBytes(s.speedBps.up.round())}/s   ↓ ${fmtBytes(s.speedBps.down.round())}/s',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: s.trafficError ? _amberOf(context) : _muted(context),
                  fontSize: 13,
                ),
              ),
            ],
          ] else ...[
            const SizedBox(height: 8),
            Text(
              '点按按钮连接 ${s.currentNodeLabel}',
              textAlign: TextAlign.center,
              style: TextStyle(color: _muted(context), fontSize: 13),
            ),
          ],
          const SizedBox(height: 26),
          if (me != null)
            _FadeIn(index: 1, child: _TrafficCard(me: me))
          else
            const _FadeIn(index: 1, child: _TrafficSkeleton()),
          const SizedBox(height: 13),
          _FadeIn(
            index: 2,
            child: _Card(
              onTap: goNodes,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
              child: Row(
                children: [
                  const _GradientIcon(Icons.language, size: 40),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '当前节点',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          s.currentNodeLabel,
                          style: TextStyle(
                            color: _muted(context),
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (s.connected) _LatencyPill(state: s, compact: true),
                  const SizedBox(width: 4),
                  Icon(
                    Icons.chevron_right,
                    size: 20,
                    color: _muted(context).withValues(alpha: .7),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AnnouncementStrip extends StatelessWidget {
  final AppState state;
  const _AnnouncementStrip({required this.state});
  @override
  Widget build(BuildContext context) {
    final text = state.me?.announcement ?? '';
    return Container(
      decoration: BoxDecoration(
        color: _accent.withValues(alpha: _isDark(context) ? .16 : .09),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(13, 11, 0, 11),
            child: Icon(Icons.campaign_outlined, size: 18, color: _accent),
          ),
          Expanded(
            child: InkWell(
              onTap: () => showDialog<void>(
                context: context,
                builder: (c) => AlertDialog(
                  title: const Text('公告'),
                  content: Text(text),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(c),
                      child: const Text('知道了'),
                    ),
                  ],
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(9, 10, 4, 10),
                child: Text(
                  text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, height: 1.35),
                ),
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 17),
            tooltip: '关闭公告',
            color: _muted(context),
            visualDensity: VisualDensity.compact,
            onPressed: () => state.dismissAnnouncement(),
          ),
        ],
      ),
    );
  }
}

class _LatencyPill extends StatelessWidget {
  final AppState state;
  final bool compact;
  const _LatencyPill({required this.state, this.compact = false});

  @override
  Widget build(BuildContext context) {
    final s = state;
    // 默认分流 pointing at 直连 has no node latency to show.
    if (s.selectedNode == StrategyGroup.directSelection) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4.5),
        decoration: BoxDecoration(
          color: _greenOf(context)
              .withValues(alpha: _isDark(context) ? .18 : .11),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.arrow_forward, size: 14, color: _greenOf(context)),
            const SizedBox(width: 3),
            Text(
              '直连',
              style: TextStyle(
                color: _greenOf(context),
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      );
    }
    // Latency of the node actually in use (selector truth), with an
    // honest label: 测速中 only while a test is really running,
    // 未测速 / 连不上 / 连接异常 otherwise — never a fake 测速中….
    final info = s.currentLatency;
    final label = latencyLabel(info, testing: s.testingLatency);
    final stale = info?.isStale ?? false;
    final color = switch (info?.status) {
      LatencyStatus.ok when stale => _muted(context),
      LatencyStatus.ok =>
        (info!.ms ?? 9999) < 80
            ? _greenOf(context)
            : (info.ms ?? 9999) < 150
            ? _amberOf(context)
            : _redOf(context),
      LatencyStatus.timeout || LatencyStatus.interfaceDown => _redOf(context),
      _ => _muted(context),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 4.5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: _isDark(context) ? .18 : .11),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.bolt, size: 14, color: color),
          const SizedBox(width: 3),
          Text(
            stale && info?.status == LatencyStatus.ok && !compact
                ? '$label · ${info!.testedAt!.hour.toString().padLeft(2, '0')}:${info.testedAt!.minute.toString().padLeft(2, '0')} 测的'
                : label,
            style: TextStyle(
              color: color,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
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

class _PowerButtonState extends State<_PowerButton>
    with SingleTickerProviderStateMixin {
  bool _pressed = false;
  late final AnimationController _spin = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  );

  @override
  void dispose() {
    _spin.dispose();
    super.dispose();
  }

  Future<void> _toggle() async {
    try {
      await widget.state.toggle();
    } catch (e) {
      if (mounted) _snack(context, e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.state;
    final connected = s.connected;
    final transitioning = s.transitioning;
    final error = s.coreState == CoreState.error;
    if (transitioning && !_spin.isAnimating) {
      _spin.repeat();
    } else if (!transitioning && _spin.isAnimating) {
      _spin.stop();
    }
    final ringColor = error || s.hasProblem
        ? _redOf(context).withValues(alpha: .3)
        : _accent.withValues(alpha: connected ? .3 : .16);
    return Semantics(
      button: true,
      label: connected ? '断开连接' : '连接',
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: _toggle,
        child: AnimatedScale(
          scale: _pressed ? .95 : 1,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
          child: SizedBox(
            width: 164,
            height: 164,
            child: Stack(
              alignment: Alignment.center,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 350),
                  curve: Curves.easeOut,
                  width: 164,
                  height: 164,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: ringColor, width: 13),
                  ),
                ),
                if (transitioning)
                  RotationTransition(
                    turns: _spin,
                    child: SizedBox(
                      width: 164,
                      height: 164,
                      child: CircularProgressIndicator(
                        strokeWidth: 13,
                        color: _accent.withValues(alpha: .55),
                        backgroundColor: Colors.transparent,
                      ),
                    ),
                  ),
                AnimatedContainer(
                  duration: const Duration(milliseconds: 350),
                  curve: Curves.easeOut,
                  width: 128,
                  height: 128,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: connected || transitioning ? _gradient : null,
                    color: connected || transitioning
                        ? null
                        : _surface(context),
                    boxShadow: [
                      BoxShadow(
                        color: (error ? _redOf(context) : _accent).withValues(
                          alpha: connected ? .45 : .22,
                        ),
                        blurRadius: connected ? 36 : 24,
                        offset: const Offset(0, 12),
                      ),
                    ],
                  ),
                  child: Icon(
                    Icons.power_settings_new,
                    size: 54,
                    color: connected || transitioning
                        ? Colors.white
                        : error || s.hasProblem
                        ? _redOf(context)
                        : _accent,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TrafficSkeleton extends StatelessWidget {
  const _TrafficSkeleton();
  @override
  Widget build(BuildContext context) {
    final c = _muted(context).withValues(alpha: .14);
    Widget bar(double w, double h) => Container(
      width: w,
      height: h,
      decoration: BoxDecoration(
        color: c,
        borderRadius: BorderRadius.circular(7),
      ),
    );
    return _Card(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              bar(40, 40),
              const SizedBox(width: 13),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  bar(64, 13),
                  const SizedBox(height: 8),
                  bar(130, 17),
                ],
              ),
            ],
          ),
          const SizedBox(height: 18),
          bar(double.infinity, 9),
          const SizedBox(height: 16),
          bar(180, 13),
        ],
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
    final expiry = t.expiry;
    final expiryDate = expiry == null
        ? null
        : '${expiry.year}-${expiry.month.toString().padLeft(2, '0')}-${expiry.day.toString().padLeft(2, '0')}';
    final expiryText = expiryDate == null
        ? '永不过期'
        : t.isExpired
        ? '$expiryDate（已过期）'
        : '$expiryDate（剩 ${t.daysLeft ?? 0} 天）';
    final remainRatio = t.total <= 0
        ? 1.0
        : (t.remaining / t.total).clamp(0.0, 1.0);
    final lowTraffic = t.total > 0 && remainRatio < .1;
    return _Card(
      padding: const EdgeInsets.all(18),
      child: Column(
        children: [
          Row(
            children: [
              const _GradientIcon(Icons.data_usage, size: 40),
              const SizedBox(width: 13),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '剩余流量',
                      style: TextStyle(color: _muted(context), fontSize: 13),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      t.total <= 0
                          ? '不限流量'
                          : '${fmtBytes(t.remaining)} / ${fmtBytes(t.total)}',
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
              SizedBox(
                width: 54,
                height: 54,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CircularProgressIndicator(
                      value: remainRatio,
                      strokeWidth: 5.5,
                      strokeCap: StrokeCap.round,
                      backgroundColor: _accent.withValues(alpha: .13),
                      color: lowTraffic ? _redOf(context) : _accent,
                    ),
                    Center(
                      child: Text(
                        t.total <= 0 ? '∞' : '${(remainRatio * 100).round()}%',
                        style: TextStyle(
                          color: lowTraffic ? _redOf(context) : _accent,
                          fontSize: t.total <= 0 ? 19 : 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 15),
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: LinearProgressIndicator(
              value: remainRatio,
              minHeight: 8,
              backgroundColor: _accent.withValues(alpha: .13),
              color: lowTraffic ? _redOf(context) : _accent,
            ),
          ),
          const SizedBox(height: 14),
          _InfoRow(
            icon: Icons.calendar_month_outlined,
            label: '到期时间',
            value: expiryText,
          ),
          const SizedBox(height: 9),
          _InfoRow(
            icon: Icons.bar_chart,
            label: '今日用量',
            value:
                '${fmtBytes(me.usageToday)} · 近7天 ${fmtBytes(me.usageLast7)}',
          ),
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  const _InfoRow({
    required this.icon,
    required this.label,
    required this.value,
  });
  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 18, color: _muted(context)),
        const SizedBox(width: 8),
        Text(label, style: TextStyle(color: _muted(context), fontSize: 13.5)),
        const Spacer(),
        Text(
          value,
          style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
        ),
      ],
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
    final auto = s.selectedNode == 'auto';
    return RefreshIndicator(
      color: _accent,
      onRefresh: () => s.refresh(),
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(20, 14, 20, 28),
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      '选择节点',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '这里选的是「默认分流」走哪个节点',
                      style: TextStyle(color: _muted(context), fontSize: 13.5),
                    ),
                  ],
                ),
              ),
              ClipOval(
                child: Image.asset(
                  'assets/logo.png',
                  width: 42,
                  height: 42,
                  fit: BoxFit.cover,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  s.nodesUpdatedLabel,
                  style: TextStyle(
                    color: s.nodesStale ? _amberOf(context) : _muted(context),
                    fontSize: 12.5,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: s.refreshing ? null : () => s.refresh(),
                icon: s.refreshing
                    ? const SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh, size: 17),
                label: Text(s.refreshing ? '刷新中…' : '刷新节点'),
              ),
            ],
          ),
          if (s.refreshError != null) ...[
            const SizedBox(height: 8),
            _RefreshErrorStrip(state: s),
          ],
          const SizedBox(height: 12),
          _ModeSegmented(
            value: s.routeMode,
            onChanged: (mode) async {
              try {
                await s.setRouteMode(mode);
              } catch (e) {
                if (context.mounted) _snack(context, e.toString());
              }
            },
          ),
          const SizedBox(height: 13),
          _Card(
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => _StrategyGroupsPage(state: s)),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                const _GradientIcon(Icons.account_tree_outlined, size: 40),
                const SizedBox(width: 13),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '策略组',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '不同网站走不同节点，比如人工智能、谷歌服务',
                        style: TextStyle(
                          color: _muted(context),
                          fontSize: 12.5,
                        ),
                      ),
                    ],
                  ),
                ),
                Icon(
                  Icons.chevron_right,
                  size: 20,
                  color: _muted(context).withValues(alpha: .7),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          if (s.nodes.isEmpty)
            _Card(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 30),
              child: Column(
                children: [
                  Icon(
                    Icons.cloud_off_outlined,
                    size: 40,
                    color: _muted(context).withValues(alpha: .6),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    s.loadError ?? '暂无节点',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: _muted(context)),
                  ),
                  const SizedBox(height: 14),
                  OutlinedButton(
                    onPressed: () => s.refresh(),
                    child: const Text('重新加载'),
                  ),
                ],
              ),
            ),
          for (var i = 0; i < s.nodes.length; i++) ...[
            _FadeIn(
              index: i,
              child: _NodeCard(state: s, node: s.nodes[i]),
            ),
            const SizedBox(height: 11),
          ],
          _FadeIn(
            index: s.nodes.length,
            child: _Card(
              borderColor: auto ? _accent.withValues(alpha: .55) : null,
              color: auto
                  ? _accent.withValues(alpha: _isDark(context) ? .14 : .06)
                  : null,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Row(
                children: [
                  const _GradientIcon(Icons.autorenew, size: 40),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Text(
                              '自动选择最快节点',
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (auto) ...[
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  gradient: _gradient,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: const Text(
                                  '已启用',
                                  style: TextStyle(
                                    color: Colors.white,
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '开启后将自动测速并连接',
                          style: TextStyle(
                            color: _muted(context),
                            fontSize: 12.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  Switch(
                    value: auto,
                    onChanged: (v) async {
                      try {
                        if (v) {
                          await s.selectNode('auto');
                        } else if (s.usableNodeNames.isNotEmpty) {
                          await s.selectNode(s.usableNodeNames.first);
                        }
                      } catch (e) {
                        if (context.mounted) _snack(context, e.toString());
                      }
                    },
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 48,
            child: OutlinedButton.icon(
              onPressed: !s.testingLatency && s.nodes.isNotEmpty
                  ? () => s.connected
                        ? s.refreshLatency()
                        : s.probeLatencyDisconnected()
                  : null,
              icon: s.testingLatency
                  ? const SizedBox(
                      width: 17,
                      height: 17,
                      child: CircularProgressIndicator(strokeWidth: 2.2),
                    )
                  : const Icon(Icons.speed, size: 19),
              label: Text(
                s.testingLatency
                    ? '测速中…'
                    : s.connected
                    ? '重新测速'
                    : '测速（不用先连接）',
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: _accent,
                side: BorderSide(color: _accent.withValues(alpha: .4)),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(24),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Custom pill segmented control with sliding indicator (mockup style).
class _ModeSegmented extends StatelessWidget {
  final RouteMode value;
  final ValueChanged<RouteMode> onChanged;
  const _ModeSegmented({required this.value, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final dark = _isDark(context);
    const modes = RouteMode.values;
    final index = modes.indexOf(value);
    return Container(
      height: 46,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: dark ? const Color(0xFF33202A) : const Color(0xFFFBE7ED),
        borderRadius: BorderRadius.circular(23),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final itemW = constraints.maxWidth / modes.length;
          return Stack(
            children: [
              AnimatedPositioned(
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeOutCubic,
                left: itemW * index,
                top: 0,
                bottom: 0,
                width: itemW,
                child: Container(
                  decoration: BoxDecoration(
                    color: dark ? const Color(0xFF452733) : Colors.white,
                    borderRadius: BorderRadius.circular(19),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: dark ? .3 : .08),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                ),
              ),
              Row(
                children: [
                  for (final m in modes)
                    Expanded(
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => onChanged(m),
                        child: Center(
                          child: AnimatedDefaultTextStyle(
                            duration: const Duration(milliseconds: 200),
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: m == value
                                  ? FontWeight.w600
                                  : FontWeight.w500,
                              color: m == value
                                  ? (_isDark(context)
                                        ? Colors.white
                                        : const Color(0xFF2B1E24))
                                  : _muted(context),
                            ),
                            child: Text(m.label),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          );
        },
      ),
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
    // 309: a dropped node is shown as unusable and cannot be
    // selected (it is not in the core config).
    final usable = s.isNodeUsable(node.name);
    final selected = usable && s.selectedNode == node.name;
    final info = s.latencyInfo[node.name];
    final ms = info?.status == LatencyStatus.ok ? info?.ms : null;
    // Gray = not tested (or not connected), amber = testing,
    // green = probed OK, red = probed and failed. A red dot must
    // never mean merely "no data yet" (P0-4).
    final dotColor = !s.connected
        ? _muted(context).withValues(alpha: .45)
        : switch (info?.status) {
            LatencyStatus.ok => _greenOf(context),
            LatencyStatus.timeout ||
            LatencyStatus.interfaceDown => _redOf(context),
            LatencyStatus.testing => _amberOf(context),
            _ => _muted(context).withValues(alpha: .45),
          };
    final latencyColor = switch (info?.status) {
      LatencyStatus.ok =>
        ms! < 80
            ? _greenOf(context)
            : ms < 150
            ? _amberOf(context)
            : _redOf(context),
      LatencyStatus.timeout || LatencyStatus.interfaceDown => _redOf(context),
      _ => _muted(context),
    };
    return _Card(
      borderColor: selected ? _accent.withValues(alpha: .6) : null,
      color: selected
          ? _accent.withValues(alpha: _isDark(context) ? .14 : .055)
          : null,
      onTap: usable
          ? () async {
              try {
                await s.selectNode(node.name);
              } catch (e) {
                if (context.mounted) _snack(context, e.toString());
              }
            }
          : () => _snack(context, '这个节点设置有问题，暂时不能用，请换个节点'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: Row(
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 250),
            width: 9,
            height: 9,
            decoration: BoxDecoration(shape: BoxShape.circle, color: dotColor),
          ),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  node.name,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  usable ? 'Singapore · ${node.protocolLabel}' : '设置有问题，已跳过',
                  style: TextStyle(color: _muted(context), fontSize: 12.5),
                ),
              ],
            ),
          ),
          _SignalBars(ms: ms, color: latencyColor),
          const SizedBox(width: 8),
          SizedBox(
            width: 68,
            child: Text(
              !usable
                  ? '不可用'
                  : !s.connected
                  ? '未测速'
                  : latencyLabel(info, testing: s.testingLatency),
              textAlign: TextAlign.right,
              style: TextStyle(
                color: latencyColor,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
            child: selected
                ? Padding(
                    padding: const EdgeInsets.only(left: 10),
                    child: Container(
                      width: 25,
                      height: 25,
                      decoration: const BoxDecoration(
                        gradient: _gradient,
                        shape: BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.check,
                        color: Colors.white,
                        size: 15,
                      ),
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _SignalBars extends StatelessWidget {
  final int? ms;
  final Color color;
  const _SignalBars({required this.ms, required this.color});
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
          AnimatedContainer(
            duration: const Duration(milliseconds: 250),
            width: 3.5,
            height: 4.5 + i * 2.8,
            margin: const EdgeInsets.only(right: 2),
            decoration: BoxDecoration(
              color: i <= level
                  ? color
                  : _muted(context).withValues(alpha: .22),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
      ],
    );
  }
}

// ---------------------------------------------------------- strategy
/// 策略组二级页：每组一行，显示现在走什么，点开换。组名单来自
/// 服务器下发（没有下发时用内置名单），这里不写死任何组名。
class _StrategyGroupsPage extends StatelessWidget {
  final AppState state;
  const _StrategyGroupsPage({required this.state});

  String _groupHint(StrategyGroup group) {
    if (group.isDefaultGroup) return '没单独分出来的网站都走这里';
    final parts = <String>[
      if (group.domains.isNotEmpty) '${group.domains.length} 个网站',
      if (group.cidrs.isNotEmpty) '${group.cidrs.length} 段地址',
    ];
    return parts.isEmpty ? '' : '包含 ${parts.join('、')}';
  }

  Future<void> _pick(BuildContext context, StrategyGroup group) async {
    final s = state;
    final current = s.selectionForGroup(group);
    final options = <(String, String, IconData)>[
      (StrategyGroup.autoSelection, '自动测速', Icons.autorenew),
      // 309: dropped nodes are not offered as a choice.
      for (final node in s.nodes)
        if (s.isNodeUsable(node.name)) (node.name, node.name, Icons.language),
      (StrategyGroup.directSelection, '直连', Icons.arrow_forward),
    ];
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                group.name,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                group.isDefaultGroup
                    ? '没单独分出来的网站走这里，选哪个？'
                    : '「${group.name}」这类网站走哪里？',
                style: TextStyle(color: _muted(c), fontSize: 13),
              ),
              const SizedBox(height: 12),
              for (final (value, label, icon) in options)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                  leading: _TintIcon(icon),
                  title: Text(label),
                  subtitle: value == StrategyGroup.autoSelection
                      ? const Text('自动选最快的节点')
                      : value == StrategyGroup.directSelection
                      ? const Text('不走节点，直接连接')
                      : null,
                  trailing: current == value
                      ? const Icon(Icons.check, color: _accent)
                      : null,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  onTap: () => Navigator.pop(c, value),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked == null || picked == current) return;
    try {
      await s.selectGroup(group.name, picked);
      if (context.mounted) {
        _snack(
          context,
          s.routeMode == RouteMode.rule
              ? '「${group.name}」已改成${s.groupSelectionLabel(group)}'
              : '已记下来，切回规则模式后生效',
        );
      }
    } catch (e) {
      if (context.mounted) _snack(context, e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = state;
    return AnimatedBuilder(
      animation: s,
      builder: (context, _) {
        final groups = s.strategyGroups;
        return AnnotatedRegion<SystemUiOverlayStyle>(
          value: _overlayStyle(context),
          child: Scaffold(
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              elevation: 0,
              scrolledUnderElevation: 0,
              title: const Text(
                '策略组',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
              ),
            ),
            body: SafeArea(
              child: _DesktopCenter(
                maxWidth: 640,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 6, 20, 28),
                  children: [
                    Text(
                      '把网站分成几类，每类可以单独选走哪个节点，或者直连。'
                      '点一行就能换。连接中换节点马上生效；换成直连或从直连换回来时会自动重新连接一次。',
                      style: TextStyle(
                        color: _muted(context),
                        fontSize: 13.5,
                        height: 1.4,
                      ),
                    ),
                    if (s.routeMode != RouteMode.rule) ...[
                      const SizedBox(height: 13),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        decoration: BoxDecoration(
                          color: _amberOf(context)
                              .withValues(alpha: _isDark(context) ? .16 : .1),
                          borderRadius: BorderRadius.circular(13),
                        ),
                        child: Text(
                          '策略组只在规则模式生效。现在是${s.routeMode.label}模式，'
                          '在这里改的选择会先记下来，切回规则模式后生效。',
                          style: TextStyle(
                            color: _amberOf(context),
                            fontSize: 13.5,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 16),
                    for (var i = 0; i < groups.length; i++) ...[
                      _FadeIn(
                        index: i,
                        child: _Card(
                          onTap: () => _pick(context, groups[i]),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 14,
                          ),
                          child: Row(
                            children: [
                              _GradientIcon(
                                groups[i].isDefaultGroup
                                    ? Icons.hub_outlined
                                    : Icons.folder_outlined,
                                size: 40,
                              ),
                              const SizedBox(width: 13),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      groups[i].name,
                                      style: const TextStyle(
                                        fontSize: 15,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      _groupHint(groups[i]),
                                      style: TextStyle(
                                        color: _muted(context),
                                        fontSize: 12.5,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Text(
                                s.groupSelectionLabel(groups[i]),
                                style: const TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: _accent,
                                ),
                              ),
                              const SizedBox(width: 4),
                              Icon(
                                Icons.chevron_right,
                                size: 20,
                                color: _muted(context).withValues(alpha: .7),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 11),
                    ],
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------- me
class _MeTab extends StatelessWidget {
  final AppState state;
  const _MeTab({required this.state});

  String _themeLabel(String m) => switch (m) {
    'light' => '浅色',
    'dark' => '深色',
    _ => '跟随系统',
  };

  String _winModeLabel(String m) => switch (m) {
    'tun' => 'TUN',
    'proxy' => '系统代理',
    _ => '自动',
  };

  String _winModeSubtitle(String m) => switch (m) {
    'tun' => '全局接管，需要管理员权限',
    'proxy' => '无需管理员权限，覆盖浏览器等应用',
    _ => '优先 TUN，取消授权时自动改用系统代理',
  };

  Future<void> _pickWinMode(BuildContext context, AppState s) async {
    const options = [
      ('auto', '自动', Icons.auto_mode_outlined),
      ('tun', 'TUN', Icons.settings_ethernet_outlined),
      ('proxy', '系统代理', Icons.language),
    ];
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '连接模式',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              for (final (value, label, icon) in options)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                  leading: _TintIcon(icon),
                  title: Text(label),
                  subtitle: Text(_winModeSubtitle(value)),
                  trailing: s.storage.winConnectMode == value
                      ? const Icon(Icons.check, color: _accent)
                      : null,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  onTap: () => Navigator.pop(c, value),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked != null && picked != s.storage.winConnectMode) {
      await s.storage.setWinConnectMode(picked);
      s.poke();
      if (s.connected) {
        // Apply immediately, like route-mode switching.
        await s.disconnect();
        try {
          await s.connect();
        } on CoreException catch (e) {
          if (context.mounted) _snack(context, e.message);
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = state;
    final me = s.me;
    final latest = me?.latestVersion(isWindows: _isWindows);
    final latestUpdate = me?.updateFor(isWindows: _isWindows);
    final hasUpdate =
        latestUpdate != null && latestUpdate.isNewerThan(appVersion, appBuild);
    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
      children: [
        Row(
          children: [
            Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: _accent.withValues(alpha: .22),
                    blurRadius: 18,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: ClipOval(
                child: Image.asset(
                  'assets/logo.png',
                  width: 54,
                  height: 54,
                  fit: BoxFit.cover,
                ),
              ),
            ),
            const SizedBox(width: 14),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  me?.username ?? s.storage.username ?? '',
                  style: const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  me?.isAdmin == true ? '管理员' : '02 云用户',
                  style: TextStyle(color: _muted(context), fontSize: 13.5),
                ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 22),
        _FadeIn(
          child: _Card(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: Column(
              children: [
                _SettingRow(
                  icon: Icons.play_circle_outline,
                  title: '打开自动连接',
                  trailing: Switch(
                    value: s.storage.autoConnect,
                    onChanged: (v) async {
                      await s.storage.setAutoConnect(v);
                      s.poke();
                    },
                  ),
                ),
                const Divider(indent: 51),
                _SettingRow(
                  icon: Icons.brightness_6_outlined,
                  title: '外观',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        _themeLabel(s.storage.themeMode),
                        style: TextStyle(color: _muted(context), fontSize: 14),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        Icons.chevron_right,
                        size: 19,
                        color: _muted(context).withValues(alpha: .7),
                      ),
                    ],
                  ),
                  onTap: () => _pickAppearance(context, s),
                ),
                const Divider(indent: 51),
                _SettingRow(
                  icon: Icons.language,
                  title: '打开 02 云网站',
                  subtitle: '02yun.top',
                  trailing: Icon(
                    Icons.open_in_new,
                    size: 17,
                    color: _muted(context).withValues(alpha: .8),
                  ),
                  onTap: () => launchUrl(
                    Uri.parse('https://02yun.top'),
                    mode: LaunchMode.externalApplication,
                  ),
                ),
                const Divider(indent: 51),
                _SettingRow(
                  icon: Icons.article_outlined,
                  title: '查看日志',
                  subtitle: '连接出问题时复制发给管理员',
                  trailing: Icon(
                    Icons.chevron_right,
                    size: 19,
                    color: _muted(context).withValues(alpha: .7),
                  ),
                  onTap: () => Navigator.of(
                    context,
                  ).push(MaterialPageRoute(builder: (_) => LogPage(state: s))),
                ),
                const Divider(indent: 51),
                _SettingRow(
                  icon: Icons.upload_outlined,
                  title: '上传日志',
                  subtitle: '直接发给管理员，不用复制',
                  trailing: Icon(
                    Icons.chevron_right,
                    size: 19,
                    color: _muted(context).withValues(alpha: .7),
                  ),
                  onTap: () => showLogUploadPreview(context, s),
                ),
                const Divider(indent: 51),
                _SettingRow(
                  icon: Icons.system_update_outlined,
                  title: '检查更新',
                  subtitle: hasUpdate
                      ? latest != null &&
                                compareVersions(latest, appVersion) > 0
                            ? '当前版本 $appVersion · 最新版本 $latest'
                            : '当前版本 $appVersion · 有更新可以装'
                      : '当前版本 $appVersion · 已是最新版本',
                  trailing: hasUpdate
                      ? Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            gradient: _gradient,
                            borderRadius: BorderRadius.circular(9),
                          ),
                          child: const Text(
                            '有更新',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        )
                      : Icon(
                          Icons.chevron_right,
                          size: 19,
                          color: _muted(context).withValues(alpha: .7),
                        ),
                  onTap: () => checkForUpdate(context, s),
                ),
                const Divider(indent: 51),
                _SettingRow(
                  icon: Icons.support_agent_outlined,
                  title: '联系管理员',
                  subtitle:
                      me?.clientConfig.contactHint ??
                      '遇到问题可联系管理员 QQ：3309259623',
                  trailing: Icon(
                    Icons.copy_outlined,
                    size: 17,
                    color: _muted(context).withValues(alpha: .8),
                  ),
                  onTap: () async {
                    final qq = me?.clientConfig.supportQq ?? '3309259623';
                    await Clipboard.setData(ClipboardData(text: qq));
                    if (context.mounted) _snack(context, '已复制管理员 QQ：$qq');
                  },
                ),
                const Divider(indent: 51),
                _SettingRow(
                  icon: Icons.restart_alt_outlined,
                  title: '重置订阅',
                  subtitle: '链接泄露或换设备时用，旧配置立刻失效',
                  trailing: s.resettingSubscription
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          Icons.chevron_right,
                          size: 19,
                          color: _muted(context).withValues(alpha: .7),
                        ),
                  onTap: s.resettingSubscription
                      ? null
                      : () => _confirmResetSubscription(context, s),
                ),
              ],
            ),
          ),
        ),
        if (_isWindows) ...[
          const SizedBox(height: 13),
          _FadeIn(
            index: 1,
            child: _Card(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(
                children: [
                  _SettingRow(
                    icon: Icons.settings_ethernet_outlined,
                    title: '连接模式',
                    subtitle: _winModeSubtitle(s.storage.winConnectMode),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _winModeLabel(s.storage.winConnectMode),
                          style: TextStyle(
                            color: _muted(context),
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.chevron_right,
                          size: 19,
                          color: _muted(context).withValues(alpha: .7),
                        ),
                      ],
                    ),
                    onTap: () => _pickWinMode(context, s),
                  ),
                  const Divider(indent: 51),
                  _SettingRow(
                    icon: Icons.rocket_launch_outlined,
                    title: '开机自启',
                    subtitle: '登录 Windows 后自动启动并最小化到托盘',
                    trailing: Switch(
                      value: s.autostart,
                      onChanged: (v) => s.setAutostart(v),
                    ),
                  ),
                  const Divider(indent: 51),
                  _SettingRow(
                    icon: Icons.minimize_outlined,
                    title: '关闭窗口最小化到托盘',
                    subtitle: '从托盘菜单「退出」才会真正退出',
                    trailing: Switch(
                      value: s.storage.closeToTray,
                      onChanged: (v) async {
                        await s.storage.setCloseToTray(v);
                        await WindowsPlatform.instance.setCloseToTray(v);
                        s.poke();
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
        const SizedBox(height: 13),
        _FadeIn(
          index: 1,
          child: _Card(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            child: _SettingRow(
              icon: Icons.info_outline,
              title: '关于 02 云',
              subtitle: '版本 $appVersion · 开源组件 sing-box（GPL-3.0）',
              trailing: Icon(
                Icons.chevron_right,
                size: 19,
                color: _muted(context).withValues(alpha: .7),
              ),
              onTap: () => _showAbout(context),
            ),
          ),
        ),
        const SizedBox(height: 20),
        _FadeIn(
          index: 2,
          child: _Pressable(
            onTap: () => _confirmLogout(context, s),
            child: Container(
              height: 52,
              decoration: BoxDecoration(
                color: _redOf(context)
                    .withValues(alpha: _isDark(context) ? .14 : .07),
                borderRadius: BorderRadius.circular(26),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.logout, size: 19, color: _redOf(context)),
                  const SizedBox(width: 8),
                  Text(
                    '退出登录',
                    style: TextStyle(
                      color: _redOf(context),
                      fontSize: 15.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Future<void> _pickAppearance(BuildContext context, AppState s) async {
    const options = [
      ('system', '跟随系统', Icons.brightness_auto_outlined),
      ('light', '浅色', Icons.light_mode_outlined),
      ('dark', '深色', Icons.dark_mode_outlined),
    ];
    final picked = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '外观',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 12),
              for (final (value, label, icon) in options)
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                  leading: _TintIcon(icon),
                  title: Text(label),
                  trailing: s.storage.themeMode == value
                      ? const Icon(Icons.check, color: _accent)
                      : null,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  onTap: () => Navigator.pop(c, value),
                ),
            ],
          ),
        ),
      ),
    );
    if (picked != null) {
      await s.storage.setThemeMode(picked);
      s.poke();
    }
  }

  void _showAbout(BuildContext context) {
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ClipOval(
              child: Image.asset(
                'assets/logo.png',
                width: 64,
                height: 64,
                fit: BoxFit.cover,
              ),
            ),
            const SizedBox(height: 14),
            const Text(
              '02 云',
              style: TextStyle(fontSize: 19, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 4),
            Text(
              '版本 $appVersion',
              style: TextStyle(color: _muted(c), fontSize: 13),
            ),
            const SizedBox(height: 14),
            Text(
              '02 云官方客户端，登录账号自动导入订阅。\n\n'
              '连接程序：sing-box（github.com/SagerNet/sing-box），'
              'GPL-3.0 开源协议。本应用源码在 02 云网站提供。',
              style: TextStyle(color: _muted(c), fontSize: 13.5, height: 1.45),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmResetSubscription(
    BuildContext context,
    AppState s,
  ) async {
    if (s.resetFlowActive) return;
    s.resetFlowActive = true;
    try {
      await _resetSubscriptionFlow(context, s);
    } finally {
      s.resetFlowActive = false;
    }
  }

  Future<void> _resetSubscriptionFlow(BuildContext context, AppState s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('重置订阅？'),
        content: Text(
          '重置后，旧的订阅链接和已经导入其他设备的配置立刻不能用了，'
          '其他设备要重新导入。\n\n'
          '这个设备会自动换成新节点，正在连接的话会重新连接。'
          '${_isWindows ? '重新连接时可能会弹出 Windows 授权窗口（个别情况下两次），请点「是」。' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, true),
            style: TextButton.styleFrom(foregroundColor: _redOf(c)),
            child: const Text('重置'),
          ),
        ],
      ),
    );
    if (ok != true || !context.mounted) return;
    // Progress dialog while the website rotates credentials and
    // the app pulls the new nodes (and reconnects when needed).
    // The result itself is announced via the state's notice.
    // Capture the navigator now: if the reset ends in auth expiry
    // the root swaps to the login page and this page's context is
    // unmounted, but the dialog route must still be closed.
    final navigator = Navigator.of(context);
    Route<void>? dialogRoute;
    var dialogOpen = true;
    final dialogFuture = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) {
        dialogRoute = ModalRoute.of(c);
        return const PopScope(
          canPop: false,
          child: AlertDialog(
            content: Row(
              children: [
                SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
                SizedBox(width: 16),
                Expanded(child: Text('正在重置订阅…')),
              ],
            ),
          ),
        );
      },
    );
    dialogFuture.whenComplete(() => dialogOpen = false);
    try {
      await s.resetSubscription();
    } finally {
      if (dialogOpen) {
        // Close this dialog's route specifically, never whatever
        // happens to be on top of the stack.
        final route = dialogRoute;
        if (route != null) {
          navigator.removeRoute(route);
        } else {
          navigator.pop();
        }
      }
    }
  }

  Future<void> _confirmLogout(BuildContext context, AppState s) async {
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
            style: TextButton.styleFrom(foregroundColor: _redOf(c)),
            child: const Text('退出'),
          ),
        ],
      ),
    );
    if (ok == true) await s.logout();
  }
}

class _SettingRow extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  const _SettingRow({
    required this.icon,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: 11),
      child: Row(
        children: [
          _TintIcon(icon),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: TextStyle(color: _muted(context), fontSize: 12.5),
                  ),
                ],
              ],
            ),
          ),
          ?trailing,
        ],
      ),
    );
    if (onTap == null) return row;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(onTap: onTap, child: row),
    );
  }
}

// ---------------------------------------------------------------- logs

/// Preview-then-upload for connection logs: the user sees exactly
/// what will be sent (account, version, node/mode/health and the
/// sanitized log text) before confirming. No password/token/
/// subscription material is in the payload; the server identifies
/// the account from the login token.
Future<void> showLogUploadPreview(
  BuildContext context,
  AppState state, [
  String? preloadedLogs,
]) async {
  String logs;
  try {
    logs = preloadedLogs ?? await state.fetchLogs();
  } catch (e) {
    if (context.mounted) _snack(context, e.toString());
    return;
  }
  if (!context.mounted) return;
  if (logs.trim().isEmpty) {
    _snack(context, '暂无日志，连接一次后再上传');
    return;
  }
  var uploading = false;
  await showDialog<void>(
    context: context,
    builder: (dialogContext) => StatefulBuilder(
      builder: (dialogContext, setDialogState) => AlertDialog(
        title: const Text('上传日志给管理员'),
        content: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '账号：${state.accountLabel}\n'
                '版本：${state.appVersionLabel} · 节点：${state.currentNodeLabel} · '
                '模式：${state.routeMode.label} · 状态：${state.healthLabel}\n'
                '日志已隐藏密码和节点地址，不含密码和订阅链接。',
                style: TextStyle(
                  color: _muted(dialogContext),
                  fontSize: 13,
                  height: 1.45,
                ),
              ),
              const SizedBox(height: 12),
              Flexible(
                child: Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: _muted(dialogContext).withValues(alpha: .08),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      logs,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        height: 1.4,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: uploading
                ? null
                : () => Navigator.of(dialogContext).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: uploading
                ? null
                : () async {
                    setDialogState(() => uploading = true);
                    try {
                      await state.uploadLogs(logs);
                      if (dialogContext.mounted) {
                        Navigator.of(dialogContext).pop();
                      }
                      if (context.mounted) {
                        _snack(context, '已上传，管理员能看到你的账号和日志');
                      }
                    } catch (e) {
                      setDialogState(() => uploading = false);
                      if (context.mounted) {
                        _snack(
                          context,
                          e is PortalException ? e.message : '上传失败，请稍后再试',
                        );
                      }
                    }
                  },
            child: Text(uploading ? '上传中…' : '确认上传'),
          ),
        ],
      ),
    ),
  );
}

/// Sanitized core logs, copyable for support. Credentials/tokens/node
/// addresses are stripped natively and again in Dart before display.
class LogPage extends StatefulWidget {
  final AppState state;
  const LogPage({super.key, required this.state});
  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  String? _logs;
  String? _error;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      final logs = await widget.state.fetchLogs();
      if (!mounted) return;
      setState(() => _logs = logs);
    } catch (e) {
      // Reading failed is not the same as "no logs" (P1-14).
      if (!mounted) return;
      setState(() {
        _logs = null;
        _error = e.toString();
      });
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final logs = _logs;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: _overlayStyle(context),
      child: Scaffold(
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          title: const Text(
            '连接日志',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
          ),
          actions: [
            IconButton(
              icon: const Icon(Icons.refresh, size: 21),
              tooltip: '刷新',
              onPressed: _load,
            ),
            IconButton(
              icon: const Icon(Icons.download_outlined, size: 20),
              tooltip: '导出到文件',
              onPressed: logs == null || logs.isEmpty
                  ? null
                  : () async {
                      try {
                        final path = await widget.state.exportLogsToFile();
                        if (context.mounted) {
                          await Clipboard.setData(ClipboardData(text: path));
                          if (context.mounted) {
                            _snack(context, '日志已导出到文件，路径已复制：$path');
                          }
                        }
                      } catch (e) {
                        if (context.mounted) _snack(context, e.toString());
                      }
                    },
            ),
            IconButton(
              icon: const Icon(Icons.upload_outlined, size: 20),
              tooltip: '上传日志',
              onPressed: logs == null || logs.isEmpty
                  ? null
                  : () => showLogUploadPreview(context, widget.state, logs),
            ),
            IconButton(
              icon: const Icon(Icons.copy_outlined, size: 20),
              tooltip: '复制全部',
              onPressed: logs == null || logs.isEmpty
                  ? null
                  : () async {
                      await Clipboard.setData(ClipboardData(text: logs));
                      if (context.mounted) _snack(context, '日志已复制');
                    },
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline, size: 21),
              tooltip: '清空',
              onPressed: () async {
                try {
                  await widget.state.clearLogs();
                } catch (e) {
                  if (context.mounted) _snack(context, e.toString());
                  return;
                }
                await _load();
              },
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 2, 20, 12),
                child: Text(
                  '已自动隐藏密码和节点地址。点右上角上传可以直接发给管理员，也可以复制。',
                  style: TextStyle(color: _muted(context), fontSize: 12.5),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  child: _Card(
                    padding: const EdgeInsets.all(14),
                    child: _error != null
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.error_outline,
                                  size: 38,
                                  color: _redOf(context),
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  _error!,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: _redOf(context)),
                                ),
                                const SizedBox(height: 12),
                                OutlinedButton(
                                  onPressed: _load,
                                  child: const Text('再试一次'),
                                ),
                              ],
                            ),
                          )
                        : logs == null
                        ? const Center(
                            child: CircularProgressIndicator(color: _accent),
                          )
                        : logs.isEmpty
                        ? Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.article_outlined,
                                  size: 38,
                                  color: _muted(context).withValues(alpha: .55),
                                ),
                                const SizedBox(height: 10),
                                Text(
                                  '暂无日志\n连接一次后再回来看看',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: _muted(context)),
                                ),
                              ],
                            ),
                          )
                        : SingleChildScrollView(
                            controller: _scroll,
                            child: SelectableText(
                              logs,
                              style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.5,
                                height: 1.45,
                              ),
                            ),
                          ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Visible refresh failure with a retry button. Stale node data is
/// never used silently (P0-2).
class _RefreshErrorStrip extends StatelessWidget {
  final AppState state;
  const _RefreshErrorStrip({required this.state});

  @override
  Widget build(BuildContext context) {
    final s = state;
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      decoration: BoxDecoration(
        color: _amberOf(context)
            .withValues(alpha: _isDark(context) ? .15 : .09),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _amberOf(context).withValues(alpha: .3)),
      ),
      child: Row(
        children: [
          Icon(Icons.cloud_off_outlined, size: 18, color: _amberOf(context)),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              s.refreshError ?? '',
              style: TextStyle(
                color: _amberOf(context),
                fontSize: 13,
                height: 1.35,
              ),
            ),
          ),
          TextButton(
            onPressed: s.refreshing ? null : () => s.refresh(),
            child: Text(s.refreshing ? '刷新中…' : '刷新'),
          ),
        ],
      ),
    );
  }
}

class _AccountAlertStrip extends StatelessWidget {
  final String message;
  final bool severe;
  const _AccountAlertStrip({required this.message, required this.severe});

  @override
  Widget build(BuildContext context) {
    final color = severe ? _redOf(context) : _amberOf(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      decoration: BoxDecoration(
        color: color.withValues(alpha: _isDark(context) ? .16 : .09),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: .28)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(
              severe ? Icons.error_outline : Icons.warning_amber_rounded,
              size: 18,
              color: color,
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                color: color,
                fontSize: 13.5,
                fontWeight: FontWeight.w500,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
