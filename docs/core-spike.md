# Core spike: sing-box libbox (decision: GO)

Date: 2026-12-29. Scope: Android MVP first, Windows phase 2. Nodes:
Hysteria2 (UDP) x2, VLESS+Reality+Vision (TCP) x1.

## Decision

**Use sing-box libbox, pinned v1.14.12.** It covers every requirement
natively (Hysteria2, VLESS/Reality/uTLS/Vision, Android TUN via
VpnService fd, selector+urltest, per-app proxy, fakeip DNS, binary
rule-sets, in-process command client for latency/traffic/mode), the AAR
builds in this VM, and a full fixture config passes `sing-box check`.
mihomo is not needed as fallback (see bottom).

## Version / artifacts (official sources only)

| Artifact | Source | Size | SHA-256 |
|---|---|---|---|
| sing-box v1.14.12 (latest stable, 2026-12-28, commit `68c269c0f816ab3740a29f8531ba544e56694506`) | github.com/SagerNet/sing-box | — | — |
| `sing-box-1.14.12-linux-amd64.tar.gz` | GitHub release v1.14.12 | 30,321,950 B | `46c37c49897680f296d2af2b142ddc02fce6f9db139ffbf51b61389f6c22be2a` (matches release digest) |
| `libbox.aar` (built here, arm64-v8a only, minSdk 24) | gomobile bind of `experimental/libbox` @ v1.14.12 | 20,799,909 B (libbox.so 60,333,840 B uncompressed) | `c9e2efd4a5887687c5ba6da73f32e7324720a3c37fbdf0c5d255f0c318b520f1` |
| `geoip-cn.srs` | raw.githubusercontent.com/SagerNet/sing-geoip/rule-set | 36,036 B | `d6e50145ad38551756968453daa4477a4b8446870db93d4720fe1a2e5a390592` |
| `geosite-cn.srs` | raw.githubusercontent.com/SagerNet/sing-geosite/rule-set | 61,438 B | `17950a6ad273d8f13db55b1663cfdad8720cb79057adc71690e86bdb43f740e4` |
| gomobile/gobind `github.com/sagernet/gomobile@v0.1.13` | upstream `make lib_install` pin | — | — |

**No prebuilt libbox AAR in GitHub releases** (assets are SFA APKs +
per-platform binaries only). AAR must be built with the SagerNet
gomobile fork; upstream `cmd/internal/build_libbox -target android`
builds all ABIs (arm/arm64/386/amd64) at androidapi 24 (+legacy 21
variant). We built **arm64 only** for MVP; add ABIs later via
`-target android/arm64,android/arm,...` in `core/build-libbox.sh`.

Build facts (this VM, Go 1.27.3, JDK 17 Temurin, NDK 28.2.13676358;
upstream pins NDK 28.0 but falls back with a warning):

- Script: `core/build-libbox.sh` (source in `core/sing-box-src/`,
  caches in `core/.gopath`, `core/.gocache`; all gitignored).
- Tags (trimmed from upstream sharedTags): `with_gvisor,with_quic,
  with_utls,with_clash_api,http2legacy,badlinkname,tfogo_checklinkname0`.
  Dropped wireguard/tailscale/naive/usbip/openvpn/openconnect.
  Note: libbox's daemon still compiles tailscale packages
  unconditionally, so trimming saves less than expected; AAR is still
  20 MB. Official linux binary tags for reference:
  `with_gvisor,with_quic,with_dhcp,with_wireguard,with_utls,with_acme,
  with_clash_api,with_tailscale,...` (go1.26.12).
- Cold build: module download ~340 MB cache; compile was interrupted
  once by a VM restart and once by `/tmp` (512 MiB tmpfs) filling —
  script sets `TMPDIR/GOTMPDIR` under `core/.tmp`. Warm-cache rebuild:
  **1m26s** at GOMAXPROCS=1. Budget ~10 min cold on this VM.
- AAR contents: `jni/arm64-v8a/libbox.so`, `classes.jar` (223 classes,
  package `io.nekohasekai.libbox` + `go.Seq`), manifest minSdk 24,
  proguard `-keep class go.** / io.nekohasekai.**`.
- APK size implication: ~20 MB compressed native lib (SFA arm64 APK is
  37.7 MB total with full tags). Keep `useLegacyPackaging=false` so the
  .so stays compressed in the APK.

## License obligations

sing-box `LICENSE`: **GPL-3.0-or-later** plus additional term: "no
derivative work may use the name or imply association with this
application without prior consent" (so: don't brand as sing-box/SFA;
"powered by sing-box" style association needs care/consent).

Distributing our app with libbox linked in = distributing a GPL-3.0
combined work. Obligations:

- License the whole app under GPL-3.0 (or later) — our Flutter/Kotlin
  shell source must be offered to recipients under GPL-3.0.
- Provide corresponding source (app source + exact sing-box version/
  modifications + build scripts, e.g. `core/build-libbox.sh` + pinned
  tag/commit) with the APK download, or a written offer. Practical:
  publish source repo / source tarball next to the portal download and
  an in-app "开源许可" page with GPL-3.0 text + sing-box copyright.
- Keep copyright/license notices; no warranty disclaimer intact.
- Same posture as the current FlClash build (also GPL-3.0), so no new
  category of obligation. (Not legal advice.)

## Feature verification (docs/source @ v1.14.12)

- **Hysteria2 outbound**: `type:hysteria2`, server/port(s), password,
  required `tls{}` (server_name, alpn h3), optional obfs salamander/
  gecko, up/down_mbps (empty = BBR). Needs `with_quic` tag. Note:
  userpass auth = password is literally `user:pass` if server uses it.
- **VLESS+Reality+Vision**: `type:vless`, uuid, `flow:xtls-rprx-vision`,
  `packet_encoding:xudp`, `tls{enabled, server_name (SNI),
  utls{enabled, fingerprint:chrome}, reality{enabled, public_key,
  short_id}}`. Needs `with_utls`.
- **TUN on Android**: config `type:tun` inbound (address, mtu,
  auto_route, strict_route, stack `mixed`/`gvisor`/`system`,
  platform.http_proxy) + libbox `PlatformInterface.openTun(TunOptions)
  : Int` returning the VpnService fd. `autoDetectInterfaceControl(fd)`
  = `VpnService.protect(fd)` (return `usePlatformAutoDetectInterface
  Control()=true`). Docs' "Linux/Windows/macOS only" note is for
  standalone binary; Android goes through the platform interface.
- **Selector + urltest**: `type:selector` (outbounds, default,
  interrupt_exist_connections) and `type:urltest` (url default
  gstatic generate_204, interval 3m, tolerance 50ms). Switching/testing
  at runtime via libbox CommandClient (below) and/or Clash API.
- **Latency/traffic/mode**: prefer **libbox CommandClient** (gRPC over
  unix socket `command.sock` in basePath when
  `commandServerListenPort=0`; no TCP port, no secret needed
  in-process). Streams: status (uplink/downlink totals+rates,
  connections, memory), groups (selected + per-item `urlTestDelay`),
  logs, clash mode, connections. Calls: `selectOutbound(group, tag)`,
  `urlTest(tag)`, `setClashMode(mode)`, `closeConnection(s)`.
  Clash API (`experimental.clash_api.external_controller`, needs
  `with_clash_api`) also available; keep it for mode rules
  (`clash_mode` in route/DNS rules) and debugging, bind 127.0.0.1 with
  a secret if enabled in production.
- **DNS**: 1.14 format — servers are typed (`fakeip`, `https`, `udp`,
  `local`, ...); legacy `dns.fakeip{}` block removed in 1.14. Pattern:
  fakeip server (198.18.0.0/15) for A/AAAA, remote DoH with
  `detour:proxy`, direct UDP/local for CN, DNS rules by `clash_mode`
  and `rule_set`, `reverse_mapping:true`. TUN `dns_mode:hijack`
  (default with auto_route) + route rule `protocol:dns ->
  hijack-dns` + `sniff` action first.
- **Route rule-sets**: `route.rule_set[]` type `local|remote|inline`,
  format `binary` (.srs). Official sets live on `rule-set` branches of
  SagerNet/sing-geoip / sing-geosite (no releases). geoip-cn 36 KB +
  geosite-cn 61 KB — **bundle in APK assets**, copy to working dir,
  reference as local; update by shipping new .srs via portal/app
  update (GitHub raw is unreliable for CN users). Remote type supports
  `initial_path` + `update_interval` + `http_client` if we later serve
  them from the portal. Old `route.geoip/geosite` blocks removed.
- **Per-app proxy**: TUN `include_package`/`exclude_package` in config,
  or injected at start via `OverrideOptions.includePackage/
  excludePackage` (no config rewrite). openTun maps them to
  `addAllowedApplication`/`addDisallowedApplication`.
- **Config check in-app**: `Libbox.checkConfig(json)` /
  `parseConfig` / `formatConfig` before starting.

## libbox Java/Kotlin API (from AAR classes.jar, v1.14.12)

Package `io.nekohasekai.libbox`. Static entry `Libbox`:
`setup(SetupOptions)`, `checkConfig(String)`, `version()`,
`newCommandServer(handler, platform)`, `newCommandClient(handler,
options)`, constants `CommandLog/Status/Group/ClashMode/Connections/
Outbounds`.

`PlatformInterface` (26 methods; most can stub): `openTun(TunOptions)
:Int`, `autoDetectInterfaceControl(Int)`,
`usePlatformAutoDetectInterfaceControl():Boolean`,
`localDNSTransport():LocalDNSTransport?` (return null and use a UDP
direct DNS server, or implement via ConnectivityManager DNS — SFA
implements it; null is acceptable for MVP if dns-direct is UDP),
`startDefaultInterfaceMonitor/closeDefaultInterfaceMonitor
(InterfaceUpdateListener)`, `getInterfaces():NetworkInterfaceIterator`,
`findConnectionOwner(...)`, `readWIFIState():WIFIState?`,
`clearDNSCache()`, `registerMyInterface(String)`, plus
notification/shell/bridge/tailscale stubs returning false/throwing.

`TunOptions`: `getInet4/6Address():RoutePrefixIterator` (item:
`address():String`, `prefix():Int`), `getMTU()`, `getAutoRoute()`,
`getInet4/6RouteAddress()`, `...RouteExcludeAddress()`,
`getIncludePackage()/getExcludePackage():StringIterator`
(`len()/hasNext()/next()`), `getDNSServerAddress()`, `getDNSMode()`,
`isHTTPProxyEnabled()` + server/port/bypass/match domains.

`CommandServer(handler: CommandServerHandler, platform)`:
`start()`, `startOrReloadService(configJson, OverrideOptions)`,
`closeService()`, `close()`, `pause()/wake()/resetNetwork()`,
`writeMessage(level,msg)`. Handler: `serviceStop()`,
`serviceReload()`, `getSystemProxyStatus()`, `setSystemProxyEnabled()`,
`writeDebugMessage()`, `triggerNativeCrash()`, `connectSSHAgent()`.

`CommandClient(handler: CommandClientHandler, options)`:
`connect()/disconnect()`, `selectOutbound(group,tag)`, `urlTest(tag)`,
`setClashMode(mode)`, `closeConnections()`. Options:
`CommandClientOptions().apply{ addCommand(Libbox.CommandStatus); ...
statusInterval = 1000 }`. Handler callbacks: `connected()`,
`disconnected(msg)`, `writeStatus(StatusMessage)` (uplink/downlink/
totals/connectionsIn/Out/memory), `writeGroups(OutboundGroupIterator)`
(group: tag/type/selectable/selected/items[] with urlTestDelay),
`writeLogs(LogIterator)`, `initializeClashMode(modes,current)`,
`updateClashMode(mode)`, `writeConnectionEvents(...)`, `clearLogs()`,
`setDefaultLogLevel(Int)`, `writeOutbounds(...)`.

Caution: SFA `dev` branch (1.15.0-beta) already uses a newer FFI
(`InterfaceUpdateListenerRef`, `deviceHostname()`, auto-redirect) that
does **not** match this AAR. Use SFA only for logic reference
(VpnService.Builder usage), and this doc/javap for signatures. SFA has
no tag matching 1.14.12 (stable branch is 1.13.21).

### Minimal Kotlin skeleton

```kotlin
// Application.onCreate (once)
val opts = SetupOptions().apply {
    basePath = filesDir.absolutePath
    workingPath = File(filesDir, "working").absolutePath
    tempPath = cacheDir.absolutePath
    fixAndroidStack = true
    commandServerListenPort = 0          // unix socket command.sock
    logMaxLines = 3000L
}
Libbox.setup(opts)

// VpnService + PlatformInterface
class CoreVpnService : VpnService(), PlatformInterface {
    private var server: CommandServer? = null
    private var tunFd: ParcelFileDescriptor? = null

    fun startCore(configJson: String) {
        Libbox.checkConfig(configJson)
        server = Libbox.newCommandServer(handler, this).also { it.start() }
        server!!.startOrReloadService(configJson, OverrideOptions().apply {
            // per-app proxy without rewriting config:
            // excludePackage = stringIterator(listOf(packageName))
        })
    }
    fun stopCore() { server?.closeService(); server?.close(); tunFd?.close() }

    override fun usePlatformAutoDetectInterfaceControl() = true
    override fun autoDetectInterfaceControl(fd: Int) { protect(fd) }
    override fun openTun(options: TunOptions): Int {
        val b = Builder().setSession("02云").setMtu(options.getMTU())
        options.getInet4Address().forEach { b.addAddress(it.address(), it.prefix()) }
        options.getInet6Address().forEach { b.addAddress(it.address(), it.prefix()) }
        options.getDNSServerAddress().forEach { b.addDnsServer(it) }
        if (options.getAutoRoute()) {
            b.addRoute("0.0.0.0", 0); b.addRoute("::", 0)
        } // else add inet4/6RouteAddress + excludes per SFA logic
        options.getIncludePackage().forEach { runCatching { b.addAllowedApplication(it) } }
        options.getExcludePackage().forEach { runCatching { b.addDisallowedApplication(it) } }
        if (options.isHTTPProxyEnabled() && Build.VERSION.SDK_INT >= 29) {
            b.setHttpProxy(ProxyInfo.buildDirectProxy(
                options.getHTTPProxyServer(), options.getHTTPProxyServerPort()))
        }
        tunFd = b.establish() ?: error("VPN not prepared/revoked")
        return tunFd!!.detachFd()
    }
    // stubs: localDNSTransport()=null, underNetworkExtension()=false,
    // usePlatformShell/Bridge()=false, readWIFIState()=null, etc.
    // startDefaultInterfaceMonitor: register ConnectivityManager
    // NetworkCallback -> listener.updateDefaultInterface(name, index,
    // isExpensive, isConstrained); getInterfaces: enumerate LinkProperties.
}

// UI/control side (same process)
val client = Libbox.newCommandClient(handler, CommandClientOptions().apply {
    addCommand(Libbox.CommandStatus); addCommand(Libbox.CommandGroup)
    addCommand(Libbox.CommandClashMode); addCommand(Libbox.CommandLog)
    statusInterval = 1000
})
client.connect()                                   // after server.start()
client.selectOutbound("proxy", "sg-02")            // selector switch
client.urlTest("auto")                             // latency test group
client.setClashMode("Global")                      // Rule/Global/Direct
// handler.writeGroups -> items' urlTestDelay (ms, 0 = untested/timeout)
// handler.writeStatus -> uplink/downlink rates + totals
```

Iterator helpers (`forEach` above) are trivial wrappers over
`hasNext()/next()`; constructing a `StringIterator` from a Kotlin list
is an anonymous object with `len/hasNext/next`.

## Config validation

Fixture (fake credentials only):
`core/fixture/config-fixture.json` — TUN + mixed inbounds, selector
`proxy`[auto,sg-01,sg-02,sg-03], urltest `auto`, hysteria2 x2,
vless+reality+vision x1, direct/block, fakeip+DoH-remote+UDP-direct
DNS with clash_mode/rule_set rules, route sniff/hijack-dns/
clash_mode/ip_is_private/geosite-cn+geoip-cn(local .srs), cache_file
+ clash_api default_mode Rule.

```
$ sing-box check -c config-fixture.json   # v1.14.12 linux-amd64
exit 0 (PASS, no warnings)
```
Negative control: corrupting the Reality public_key makes check fail
(`decode public_key: illegal base64...`, exit 1), so the pass is
meaningful. Binary kept at `core/sing-box-1.14.12-linux-amd64/`
(gitignored, not committed).

## Windows phase 2 (brief)

Official `sing-box-1.14.12-windows-amd64.zip` (31,405,525 B, sha256
`9ac21f14aa2b5e7c9f93109959403fcdbce16932af774e134c34f0ee0da89a47`)
ships the exe; wintun.dll 0.14.1 (418 KB amd64) is **embedded** in
sing-tun and loaded from memory, so no separate driver file to ship,
but creating the TUN adapter/routes requires **administrator
elevation** (UAC runas helper or Windows service). Fallback without
elevation: `mixed` inbound with `set_system_proxy:true` (WinINET
system proxy) — same config minus TUN. Control via Clash API or the
command server TCP port+secret. See `docs/windows-plan.md`.

## mihomo fallback (not needed)

mihomo is also GPL-3.0 and would need the same gomobile AAR build
effort (ClashMetaForAndroid core), with YAML config instead of JSON.
It offers no advantage for our 3 nodes, and sing-box is verified
working here, so we do not switch. (GitHub API rate-limited during
the spike; mihomo version details not pinned — revisit only if
sing-box hits a blocker on-device.)

## Risks / open items

1. **No on-device test yet**: AAR builds and config validates, but
   TUN fd handoff, protect(), interface monitor and DoH/fakeip
   behavior need a real Android device (arm64, API 24+).
2. AAR 20 MB / .so 60 MB uncompressed — acceptable, watch APK size;
   consider full-tag vs trimmed parity if features are added later.
3. `localDNSTransport()=null` + UDP direct DNS may leak/be blocked on
   some networks; SFA-style local resolver is a phase-2 polish.
4. Upstream churn: 1.15 already changes the libbox FFI (SFA dev).
   Pin 1.14.12; upgrading core = rebuild AAR + re-check javap surface.
5. GPL-3.0 source-offer must be in place before public distribution;
   no sing-box branding/association without consent.
6. Rule-set freshness: bundled .srs go stale; plan portal-hosted
   update (remote rule_set with initial_path = bundled copy).
