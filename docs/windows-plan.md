# Windows implementation

Same approach as Android: our Flutter shell (shared `lib/`) + open-source
core. No FlClash fork code. Implemented 2026-12-29 (v2.0.2); **not yet
verified on a real Windows machine** — CI build + device test pending.

## Core

- Official sing-box **windows-amd64** release binary, pinned 1.14.12
  (keep in sync with Android libbox), fetched in CI from
  github.com/SagerNet/sing-box releases and verified against the
  release asset SHA-256
  `9ac21f14aa2b5e7c9f93109959403fcdbce16932af774e134c34f0ee0da89a47`
  (hardcoded in `.github/workflows/build-windows.yml`). Shipped next to
  the exe (`sing-box.exe` + `libcronet.dll`; wintun is embedded in
  sing-box, no separate driver file). Dev fallback: `windows/core/`.
- `WindowsCore implements ProxyCore` (`lib/src/windows_core.dart`):
  subprocess lifecycle + state stream, config written to
  `%APPDATA%\02Cloud\config.json` (deleted on stop — it carries node
  credentials), `sing-box check` before launch, readiness via Clash
  API ping, logs in `%APPDATA%\02Cloud\logs\core.log` (same sanitized
  log page as Android), rule-sets from exe-dir `rules\` or extracted
  from bundled assets. Clash/mixed ports are probed (19090/7890 with
  fallbacks) so a busy port doesn't break connect.
- Config variants in `lib/src/config_gen.dart` (`InboundKind`):
  `windowsTun` (tun inbound, auto_route + strict_route + stack mixed,
  no Android platform/package fields) and `windowsProxy` (mixed
  inbound on 127.0.0.1, `set_system_proxy:false` — the app manages the
  registry itself). Both validated with `sing-box check` (linux binary)
  for rule/global/direct; fixtures in `docs/fixture-config-windows-*.json`.
  Android output unchanged.

## TUN / elevation / fallback (decided)

- **TUN preferred.** Creating the wintun adapter + routes needs admin.
  The app itself always runs unelevated (`asInvoker` manifest). On
  connect it relaunches **its own exe elevated** via ShellExecuteEx
  `runas` (UAC once per connect; no prompt if the app already runs
  elevated) in `--core-helper` mode (`windows/runner/core_helper.cpp`).
  The helper owns sing-box (same integrity level) because an
  unelevated app cannot terminate an elevated process. It starts the
  core in its own console process group (hidden console) so stop =
  Ctrl+Break (graceful: adapter/routes/strict_route WFP rules removed
  by sing-box), TerminateProcess fallback after 4 s. Stop is requested
  via a stop-file; the helper also stops the core if the parent app
  dies, so a crash never leaves a tunnel behind. A Windows service
  helper was rejected for MVP (installer/upgrade complexity); revisit
  if per-connect UAC annoys users.
- **Fallback:** if the user declines UAC (ERROR_CANCELLED) in 自动
  mode, the app starts the core unelevated with the mixed inbound and
  sets the WinINET system proxy (HKCU Internet Settings) to
  127.0.0.1:7890 (or probed fallback port). Previous proxy values are
  saved to a guard file before flipping; restored exactly on
  disconnect, tray quit, window destroy, session end (runner-side
  restore), next startup after a crash (Dart-side recovery), and
  best-effort by the uninstaller. Restore only happens if the registry
  still points at us (never clobbers a user change). 我的 → 连接模式
  can force TUN （取消授权即失败） or 系统代理 (never prompts).
- Control plane unchanged: Clash API on 127.0.0.1 (selector, urltest
  latency, traffic totals), shared with Android.
- Token storage: **DPAPI** (`CryptProtectData`, per-user, app entropy)
  behind the same `com.portal02.cloud/secure` channel as Android
  Keystore (`windows/runner/platform_channel.cpp`); ciphertext stored
  as `dpapi:<base64>` in shared_preferences. No plaintext fallback on
  Windows: if DPAPI ever fails, token save throws instead of
  downgrading (storage.dart).

## Desktop shell

All native bits are a hand-written platform channel in the runner
(`com.portal02.cloud/windows`, no new pub dependencies):

- Window: default 1080×720 centered, min 860×560 (WM_GETMINMAXINFO,
  DPI-scaled), title 02 云， exe `02Cloud.exe`.
- Layout: ≥900 px wide → side rail （首页/节点/我的 + connection state
  + version) and centered max-width (780) content; narrower keeps the
  bottom bar. Login centered max-width 420. Android UI unchanged
  (gated on Platform.isWindows).
- Tray: Shell_NotifyIcon with the app icon, tooltip shows connection
  state/transport, menu 显示主窗口/连接/断开/退出； left-click shows
  window; close button hides to tray (toggle in 我的， default on);
  tray 退出 disconnects first (restores proxy) then quits.
- Autostart: HKCU Run key `02Cloud` → `"<exe>" --minimized` (starts
  hidden in tray; combine with 打开自动连接）. Toggle in 我的.
- Single instance: named mutex; second launch focuses the existing
  window (including from tray) and exits.

## Build / CI / installer

- GitHub Actions `windows-2022`, `.github/workflows/build-windows.yml`:
  analyze + test, fetch pinned sing-box with SHA-256 verification,
  `flutter build windows --release`, assemble Release (core DLLs,
  rulesets, LICENSE + LICENSE-sing-box.txt), portable zip, Inno Setup
  installer (`installer/02cloud.iss`; uses preinstalled ISCC, choco
  fallback), SHA256SUMS, artifacts
  `02Cloud-<version>-windows-amd64-setup.exe` +
  `02Cloud-<version>-windows-amd64-portable.zip` (version read from
  pubspec). Triggers: tag `v*` + workflow_dispatch.
- Installer: per-user (`%LOCALAPPDATA%\Programs\02Cloud`, no admin to
  install), desktop/start-menu shortcuts, stable AppId for in-place
  upgrade, stops app/core + proxy guard + autostart cleanup on
  uninstall/upgrade. User data in `%APPDATA%\02Cloud` kept.
- Code signing: unsigned initially (SmartScreen warning expected).
- Hosting (coordinator): portal download page Windows button, file in
  `/opt/portal-3xui/downloads/` + `DOWNLOAD_FILES` whitelist, same as
  APK. Repo `02cloud-app` under xuzhou2007921-source, GPL-3.0.

## First-run verification checklist (real Windows)

1. Install (per-user), launch: window size/rail layout, tray icon,
   second launch focuses existing window.
2. Login (DPAPI token survives restart), connect 自动 → UAC prompt →
   TUN up, node switch/latency/traffic work, disconnect removes
   adapter/routes.
3. Decline UAC → falls back to 系统代理， browser traffic proxied,
   disconnect restores previous proxy values exactly.
4. Kill app while proxy-connected → next start restores proxy; kill
   while TUN-connected → helper stops core (no leftover routes).
5. Close → tray; tray 连接/断开/退出； autostart + --minimized +
   打开自动连接.
6. Uninstall while connected → no dead system proxy, no autostart.
