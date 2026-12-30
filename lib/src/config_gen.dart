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
///   app DNS cannot leak around the tunnel. HTTPS/SVCB queries are
///   rejected so apps fall back to A/AAAA instead of stalling on
///   record types the proxy path handles poorly.
/// - Direct DNS has a backup server (direct-dns-backup): node
///   outbounds alternate their domain_resolver between the two direct
///   DoH servers so one dead resolver IP cannot take down every
///   domain-hosted node, and direct-domain DNS rules evaluate the
///   primary then fall back to the backup (sing-box 1.14
///   evaluate/respond). default_domain_resolver stays direct-dns.
/// - Rule mode: private + geoip-cn/geosite-cn -> direct, rest -> proxy.
///   Global: everything -> proxy. Direct: everything -> direct.
///   Server-delivered direct domains only apply in rule mode; global
///   and direct modes keep just the mandatory 02yun.top so a bad
///   delivered list can never break global mode diagnostics.
/// - QUIC (UDP 443) that would go through the proxy is rejected in
///   rule/global modes so Chrome/Play fall back to TCP quickly
///   instead of nesting QUIC inside Hysteria2; direct/CN/private
///   QUIC is untouched.
/// - FakeIP ranges are explicitly routed to the proxy before the
///   ip_is_private rule: fc00::/18 is inside ULA space and would
///   otherwise be sent direct to a nonexistent address.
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

  /// Only an explicit insecure flag from the portal disables TLS
  /// certificate verification. SNI differing from the host is normal
  /// (Reality camouflage, CDN-fronted nodes) and must never silently
  /// turn verification off.
  static bool _needsInsecure(PortalNode n) => _truthy(n.params['insecure']);

  /// [domainResolver] — DNS server tag used to resolve this node's
  /// hostname. build() alternates nodes between the two direct DoH
  /// servers so a single dead resolver cannot break every node.
  static Map<String, dynamic> nodeOutbound(
    PortalNode n, {
    String? domainResolver,
  }) {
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
        'domain_resolver': ?domainResolver,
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
      'domain_resolver': ?domainResolver,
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
    // Drop nodes that would make sing-box refuse the whole config
    // (duplicate/reserved tag, empty host, bad port, unknown
    // protocol) instead of letting one bad delivered node kill the
    // tunnel for every node.
    const reservedTags = {selectorTag, autoTag, 'direct', 'block'};
    final seenNames = <String>{};
    final validNodes = nodes.where((n) {
      if (n.name.isEmpty || reservedTags.contains(n.name)) return false;
      if (n.host.isEmpty || n.port < 1 || n.port > 65535) return false;
      if (n.protocol != 'hysteria2' && n.protocol != 'vless') return false;
      return seenNames.add(n.name);
    }).toList();
    if (validNodes.isEmpty) {
      throw ArgumentError('no nodes');
    }
    final effectiveRouting = routing ?? RoutingRules.defaults();
    // Delivered direct domains only apply in rule mode. Global mode
    // must stay a reliable diagnostic ("everything via proxy except
    // our own website"), and direct mode sends everything direct
    // anyway, so both keep only the mandatory domain.
    final directDomains = mode == RouteMode.rule
        ? effectiveRouting.directDomains
        : RoutingRules.mandatoryDirectDomains;
    final proxyDomains = effectiveRouting.proxyDomains;
    final names = validNodes.map((n) => n.name).toList();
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
      // Backup direct resolver (AliDNS secondary IP). Node outbounds
      // alternate domain_resolver between the two, and the direct
      // DNS rules below fall back to this server when the primary
      // errors, times out, or returns a non-NOERROR response, so a
      // single unreachable resolver IP cannot break node resolution
      // and direct-domain DNS at the same time.
      {'type': 'https', 'tag': 'direct-dns-backup', 'server': '223.6.6.6'},
      if (mode != RouteMode.direct)
        {
          'type': 'fakeip',
          'tag': 'fakeip',
          'inet4_range': '198.18.0.0/15',
          if (ipv6) 'inet6_range': 'fc00::/18',
        },
    ];

    // Direct-domain DNS with backup: evaluate the primary (3s cap),
    // respond with it on NOERROR, otherwise route to the backup.
    // In direct mode the matcher is dropped so every query gets the
    // fallback (dns final is direct-dns there).
    final directDnsMatcher = mode == RouteMode.direct
        ? const <String, dynamic>{}
        : {'domain_suffix': directDomains};
    final dnsRules = <Map<String, dynamic>>[
      // HTTPS/SVCB records only help browsers find QUIC/HTTP3
      // endpoints we reject or cannot use well through the proxy;
      // refusing them makes apps fall back to A/AAAA immediately
      // instead of stalling on queries the node path drops.
      {
        'query_type': ['HTTPS', 'SVCB'],
        'action': 'reject',
      },
      // Own domain (+ server-delivered direct domains in rule mode):
      // real answers via direct DNS, never fakeip, so the route rule
      // below can match the domain and go direct.
      {
        ...directDnsMatcher,
        'action': 'evaluate',
        'server': 'direct-dns',
        'tag': 'direct-primary',
        'timeout': '3s',
      },
      {
        ...directDnsMatcher,
        'match_response': 'direct-primary',
        'response_rcode': 'NOERROR',
        'action': 'respond',
      },
      {...directDnsMatcher, 'server': 'direct-dns-backup'},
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

    // FakeIP ranges must reach the proxy, never ip_is_private direct:
    // fc00::/18 sits inside ULA space, so without this explicit rule
    // an AAAA fakeip connection could be dialed direct to a
    // nonexistent fc00:: address and hang.
    final fakeIpCidrs = ['198.18.0.0/15', if (ipv6) 'fc00::/18'];
    final routeRules = <Map<String, dynamic>>[
      {'action': 'sniff'},
      {'protocol': 'dns', 'action': 'hijack-dns'},
      // Port-53 fallback for DNS traffic sniffing failed to classify
      // (and plain UDP/TCP DNS to arbitrary resolvers): hijack it
      // into the DNS rules above instead of letting it leak direct.
      {'port': 53, 'action': 'hijack-dns'},
      if (mode != RouteMode.direct) ...[
        // QUIC to a fakeip destination would go through the proxy;
        // reject it before the fakeip rule so browsers/Play fall
        // back to TCP immediately instead of nesting QUIC inside
        // Hysteria2. no_drop keeps the reject from degrading to a
        // silent drop under many QUIC attempts.
        {
          'ip_cidr': fakeIpCidrs,
          'network': 'udp',
          'port': 443,
          'action': 'reject',
          'no_drop': true,
        },
        {'ip_cidr': fakeIpCidrs, 'outbound': selectorTag},
      ],
      {'ip_is_private': true, 'outbound': 'direct'},
      {'domain_suffix': directDomains, 'outbound': 'direct'},
      if (mode == RouteMode.rule && proxyDomains.isNotEmpty)
        {'domain_suffix': proxyDomains, 'outbound': selectorTag},
      if (hasRuleSets)
        {
          'rule_set': ['geoip-cn', 'geosite-cn'],
          'outbound': 'direct',
        },
      // Remaining UDP 443 would go through the proxy (final):
      // reject for fast TCP fallback. Direct/CN/private QUIC above
      // is untouched.
      if (mode != RouteMode.direct)
        {'network': 'udp', 'port': 443, 'action': 'reject', 'no_drop': true},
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
          // Switching nodes must kill existing (possibly stuck)
          // connections, or users conclude switching "did nothing".
          'interrupt_exist_connections': true,
        },
        {
          'type': 'urltest',
          'tag': autoTag,
          'outbounds': names,
          'url': 'https://www.gstatic.com/generate_204',
          'interval': '3m',
          'tolerance': 50,
          'interrupt_exist_connections': true,
        },
        // Alternate node hostname resolution between the two direct
        // DoH servers: if one resolver IP is unreachable, the nodes
        // on the other resolver still connect and urltest picks a
        // working one.
        for (var i = 0; i < validNodes.length; i++)
          nodeOutbound(
            validNodes[i],
            domainResolver: i.isEven ? 'direct-dns' : 'direct-dns-backup',
          ),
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
        // store_fakeip keeps fakeip mappings across reconnects and
        // rule hot-reloads, so apps holding an old fakeip address
        // still resolve back to a domain instead of dialing a bare
        // fake IP that goes nowhere.
        'cache_file': {'enabled': true, 'store_fakeip': true},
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
