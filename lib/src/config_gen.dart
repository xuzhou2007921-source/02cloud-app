import 'dart:convert';

import 'models.dart';

/// Which inbound the generated config carries.
///
/// - [androidTun]: TUN inbound; libbox receives the fd from VpnService,
///   per-app include/exclude packages and the platform http_proxy block
///   apply. This is the historical default — output must stay identical.
/// - [windowsTun]: TUN inbound; sing-box creates the wintun adapter and
///   routes itself (needs administrator elevation). No platform block,
///   no package lists.
/// - [windowsProxy]: no TUN; a `mixed` (HTTP+SOCKS) inbound on
///   127.0.0.1 that the app points the WinINET system proxy at. No
///   elevation needed; fallback when the user declines UAC.
enum InboundKind { androidTun, windowsTun, windowsProxy }

/// Generates a sing-box configuration JSON from portal nodes.
///
/// Pure function (no I/O) so it is unit-testable and shared verbatim by
/// Android (libbox) and Windows (sing-box subprocess) builds.
///
/// Layout:
/// - TUN inbound (platform layer supplies the fd on Android via
///   VpnService; on Windows sing-box creates the wintun adapter itself).
/// - Outbounds: selector "proxy" (default urltest "auto"), one outbound
///   per node, direct, block.
/// - DNS: remote DoH through proxy, direct resolver for CN/direct,
///   fakeip for A/AAAA in rule/global modes; hijack-dns route action so
///   app DNS cannot leak around the tunnel.
/// - Rule mode: private + geoip-cn/geosite-cn -> direct, rest -> proxy.
///   Global: everything -> proxy. Direct: everything -> direct.
/// - 02yun.top (the 02 云 website + node hostnames) always goes direct,
///   in every mode: routing it through a node loops back to the same
///   server, wastes traffic, and makes the website unreachable exactly
///   when the node is down and the user needs the website.
/// - Clash API on 127.0.0.1 for selector switching, latency (urltest
///   history) and traffic totals — the cross-platform control plane.
class SingBoxConfig {
  static const selectorTag = 'proxy';
  static const autoTag = 'auto';
  static const clashApiPort = 19090;

  /// Default local port for the Windows system-proxy (mixed) inbound.
  static const mixedPort = 7890;

  static bool _truthy(String? v) =>
      v != null && ['1', 'true', 'yes'].contains(v.trim().toLowerCase());

  static bool _needsInsecure(PortalNode n) {
    if (_truthy(n.params['insecure'])) return true;
    final sni = n.params['sni'] ?? '';
    return sni.isNotEmpty && sni.toLowerCase() != n.host.toLowerCase();
  }

  static Map<String, dynamic> nodeOutbound(PortalNode n) {
    final p = n.params;
    if (n.protocol == 'hysteria2') {
      final tls = <String, dynamic>{
        'enabled': true,
        'server_name': (p['sni']?.isNotEmpty ?? false) ? p['sni'] : n.host,
        if (_needsInsecure(n)) 'insecure': true,
      };
      return {
        'type': 'hysteria2',
        'tag': n.name,
        'server': n.host,
        'server_port': n.port,
        'password': n.credential,
        if ((p['obfs']?.isNotEmpty ?? false))
          'obfs': {'type': p['obfs'], 'password': p['obfs-password'] ?? ''},
        'tls': tls,
      };
    }
    // vless (+ Reality / TLS)
    final tls = <String, dynamic>{
      'enabled': true,
      if ((p['sni']?.isNotEmpty ?? false)) 'server_name': p['sni'],
      if (_needsInsecure(n)) 'insecure': true,
      'utls': {
        'enabled': true,
        'fingerprint': (p['fp']?.isNotEmpty ?? false) ? p['fp'] : 'chrome',
      },
      if ((p['pbk']?.isNotEmpty ?? false))
        'reality': {
          'enabled': true,
          'public_key': p['pbk'],
          'short_id': p['sid'] ?? '',
        },
    };
    return {
      'type': 'vless',
      'tag': n.name,
      'server': n.host,
      'server_port': n.port,
      'uuid': n.credential,
      if ((p['flow']?.isNotEmpty ?? false)) 'flow': p['flow'],
      'packet_encoding': 'xudp',
      'tls': tls,
    };
  }

  /// [ruleSetDir] — directory holding bundled geoip-cn.srs / geosite-cn.srs
  /// (extracted from app assets on first run). When null, CN rule-sets are
  /// omitted (never downloaded at core start).
  /// [includePackages]/[excludePackages] — Android per-app proxy lists;
  /// empty = all apps. Ignored for Windows inbound kinds.
  /// [inbound] — see [InboundKind]; defaults to the Android TUN inbound
  /// so existing Android output is unchanged.
  /// [mixedPort] — listen port for [InboundKind.windowsProxy].
  /// [clashPort] — Clash API port (Windows probes for a free one).
  static Map<String, dynamic> build({
    required List<PortalNode> nodes,
    required RouteMode mode,
    required String clashSecret,
    String? ruleSetDir,
    String? logPath,
    List<String> includePackages = const [],
    List<String> excludePackages = const [],
    bool ipv6 = true,
    InboundKind inbound = InboundKind.androidTun,
    int mixedPort = SingBoxConfig.mixedPort,
    int clashPort = clashApiPort,
    RoutingRules? routing,
  }) {
    if (nodes.isEmpty) {
      throw ArgumentError('no nodes');
    }
    final effectiveRouting = routing ?? RoutingRules.defaults();
    final directDomains = effectiveRouting.directDomains;
    final proxyDomains = effectiveRouting.proxyDomains;
    final names = nodes.map((n) => n.name).toList();
    // Only use CN rule-sets when the bundled local files are present.
    // Downloading remote rule-sets through the proxy during core start
    // can stall/fail first connect, so never do that implicitly.
    final hasRuleSets = mode == RouteMode.rule && ruleSetDir != null;

    final dnsServers = <Map<String, dynamic>>[
      {
        'type': 'https',
        'tag': 'remote',
        'server': '8.8.8.8',
        'detour': selectorTag,
      },
      // AliDNS over HTTPS (TCP 443 to IP literal 223.5.5.5): fast in CN,
      // immune to ISP plaintext DNS hijacking, and still resolves domain
      // nodes on corporate/campus/overseas networks that block UDP 53.
      {'type': 'https', 'tag': 'direct-dns', 'server': '223.5.5.5'},
      if (mode != RouteMode.direct)
        {
          'type': 'fakeip',
          'tag': 'fakeip',
          'inet4_range': '198.18.0.0/15',
          if (ipv6) 'inet6_range': 'fc00::/18',
        },
    ];

    final dnsRules = <Map<String, dynamic>>[
      // Own domain + server-delivered direct domains first: real answers
      // via direct-dns, never fakeip, so the route rule below can match
      // the domain and go direct in both rule and global modes.
      {'domain_suffix': directDomains, 'server': 'direct-dns'},
      if (mode == RouteMode.rule && proxyDomains.isNotEmpty)
        {
          'domain_suffix': proxyDomains,
          'query_type': ['A', 'AAAA'],
          'server': 'fakeip',
        },
      if (mode == RouteMode.rule && proxyDomains.isNotEmpty)
        {'domain_suffix': proxyDomains, 'server': 'remote'},
      if (hasRuleSets) {'rule_set': 'geosite-cn', 'server': 'direct-dns'},
      if (mode != RouteMode.direct)
        {
          'query_type': ['A', 'AAAA'],
          'server': 'fakeip',
        },
    ];

    Map<String, dynamic> ruleSet(String tag) => {
      'type': 'local',
      'tag': tag,
      'format': 'binary',
      'path': '$ruleSetDir/$tag.srs',
    };

    final routeRules = <Map<String, dynamic>>[
      {'action': 'sniff'},
      {'protocol': 'dns', 'action': 'hijack-dns'},
      {'ip_is_private': true, 'outbound': 'direct'},
      {'domain_suffix': directDomains, 'outbound': 'direct'},
      if (mode == RouteMode.rule && proxyDomains.isNotEmpty)
        {'domain_suffix': proxyDomains, 'outbound': selectorTag},
      if (hasRuleSets)
        {
          'rule_set': ['geoip-cn', 'geosite-cn'],
          'outbound': 'direct',
        },
    ];

    return {
      'log': {'level': 'info', 'timestamp': true, 'output': ?logPath},
      'dns': {
        'servers': dnsServers,
        'rules': dnsRules,
        'final': mode == RouteMode.direct ? 'direct-dns' : 'remote',
        'strategy': ipv6 ? 'prefer_ipv4' : 'ipv4_only',
      },
      'inbounds': [
        if (inbound == InboundKind.windowsProxy)
          {
            'type': 'mixed',
            'tag': 'mixed-in',
            'listen': '127.0.0.1',
            'listen_port': mixedPort,
            // The app sets/restores the WinINET system proxy itself so
            // it can restore the user's previous values exactly, even
            // after a crash (see WindowsCore).
            'set_system_proxy': false,
          }
        else
          {
            'type': 'tun',
            'tag': 'tun-in',
            'address': ['172.19.0.1/30', if (ipv6) 'fdfe:dcba:9876::1/126'],
            'mtu': 9000,
            'auto_route': true,
            // strict_route installs WFP firewall rules on Windows so
            // traffic cannot leak around the tunnel; needs the same
            // elevation TUN creation already requires.
            'strict_route': true,
            'stack': 'mixed',
            if (inbound == InboundKind.androidTun) ...{
              if (includePackages.isNotEmpty)
                'include_package': includePackages,
              if (excludePackages.isNotEmpty)
                'exclude_package': excludePackages,
              'platform': {
                'http_proxy': {'enabled': false},
              },
            },
          },
      ],
      'outbounds': [
        {
          'type': 'selector',
          'tag': selectorTag,
          'outbounds': [autoTag, ...names],
          'default': autoTag,
        },
        {
          'type': 'urltest',
          'tag': autoTag,
          'outbounds': names,
          'url': 'https://www.gstatic.com/generate_204',
          'interval': '3m',
          'tolerance': 50,
        },
        ...nodes.map(nodeOutbound),
        {'type': 'direct', 'tag': 'direct'},
        {'type': 'block', 'tag': 'block'},
      ],
      'route': {
        'rules': routeRules,
        if (hasRuleSets)
          'rule_set': [ruleSet('geoip-cn'), ruleSet('geosite-cn')],
        'final': switch (mode) {
          RouteMode.direct => 'direct',
          _ => selectorTag,
        },
        'auto_detect_interface': true,
        'default_domain_resolver': 'direct-dns',
      },
      'experimental': {
        'clash_api': {
          'external_controller': '127.0.0.1:$clashPort',
          'secret': clashSecret,
        },
        'cache_file': {'enabled': true},
      },
    };
  }

  static String buildJson({
    required List<PortalNode> nodes,
    required RouteMode mode,
    required String clashSecret,
    String? ruleSetDir,
    String? logPath,
    List<String> includePackages = const [],
    List<String> excludePackages = const [],
    bool ipv6 = true,
    InboundKind inbound = InboundKind.androidTun,
    int mixedPort = SingBoxConfig.mixedPort,
    int clashPort = clashApiPort,
    RoutingRules? routing,
  }) => jsonEncode(
    build(
      nodes: nodes,
      mode: mode,
      clashSecret: clashSecret,
      ruleSetDir: ruleSetDir,
      logPath: logPath,
      includePackages: includePackages,
      excludePackages: excludePackages,
      ipv6: ipv6,
      inbound: inbound,
      mixedPort: mixedPort,
      clashPort: clashPort,
      routing: routing,
    ),
  );
}
