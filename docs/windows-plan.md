# Windows phase-2 plan

Same approach as Android: our Flutter shell (shared `lib/`) + open-source
core. No FlClash fork code.

## Core

- Official sing-box **windows-amd64** release binary (pinned
  `SING_BOX_VERSION` in `.github/workflows/build-windows.yml`, keep in sync
  with the Android libbox version, currently 1.14.12), fetched from
  github.com/SagerNet/sing-box releases in CI, shipped next to the exe
  (`sing-box.exe` + `libcronet.dll` if present in the release zip).
- Config generation is already shared: `lib/src/config_gen.dart` produces
  the same JSON; only the TUN inbound differs in practice (sing-box
  creates the adapter itself on Windows instead of receiving an fd).

## TUN / elevation / fallback

- TUN mode needs the **wintun** driver: sing-box embeds/loads wintun.dll;
  creating the adapter + routes requires **administrator elevation**.
  Plan: a small privileged helper pattern — main app runs unelevated,
  starts `sing-box.exe run -c config.json` via `ShellExecute` runas
  (UAC prompt once per connect), or installs a Windows service helper
  on first run (better UX, more installer work; decide after MVP).
- Fallback when elevation is declined: **system proxy mode** — core
  config variant with a `mixed` inbound on 127.0.0.1:7890 instead of
  TUN, app sets WinINET system proxy (registry) while connected and
  restores it on disconnect/exit. No admin needed; covers browsers and
  most apps, not TUN-only traffic.
- Control plane unchanged: Clash API on 127.0.0.1 (selector, urltest
  latency, traffic totals) — `ClashApi` in `lib/src/core.dart` is
  platform-agnostic. Windows needs a `WindowsCore implements ProxyCore`
  (subprocess lifecycle + state stream) replacing `AndroidCore`.
- Token storage: replace Keystore channel with DPAPI
  (`CryptProtectData`) via FFI or a small platform channel in the
  Windows runner; until then shared_preferences fallback is plaintext —
  do not ship Windows publicly before DPAPI.

## Build / CI / installer

- GitHub Actions `windows-2022` runner, workflow already scaffolded at
  `.github/workflows/build-windows.yml`: Flutter build, fetch pinned
  sing-box, package portable zip + SHA256SUMS as artifact.
- Installer: Inno Setup (free, scriptable in CI) producing
  `02Cloud-<version>-windows-amd64-setup.exe`, per-user install to avoid
  admin for install itself; desktop/start-menu shortcuts; uninstaller
  must stop the core and restore system proxy.
- Code signing: unsigned initially (SmartScreen warning expected);
  revisit if a cert becomes available.
- Hosting: portal download page + homepage official card get a Windows
  button (replace 即将推出 placeholder), file in portal
  `/opt/portal-3xui/downloads/` + `DOWNLOAD_FILES` whitelist, same as APK.
- Repo: separate GitHub repo `02cloud-app` under xuzhou2007921-source
  (GPL-3.0 because sing-box core is GPL-3.0; source offered publicly).
  Creating the repo may need the browser/account flow; CI cannot run
  until it exists.
