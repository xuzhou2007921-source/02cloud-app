import 'dart:convert';

import 'models.dart';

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
/// - Clash API on 127.0.0.1 for selector switching, latency (urltest
///   history) and traffic totals — the cross-platform control plane.
class SingBoxConfig {
  static const selectorTag = 'proxy';
  static const autoTag = 'auto';
  static const clashApiPort = 19090;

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
  /// (extracted from app assets on first run). When null, remote rule-sets
  /// are used and downloaded through the proxy.
  /// [perAppMode]/[perAppPackages] — Android per-app proxy (include list);
  /// empty = all apps.
  static Map<String, dynamic> build({
    required List<PortalNode> nodes,
    required RouteMode mode,
    required String clashSecret,
    String? ruleSetDir,
    List<String> includePackages = const [],
    List<String> excludePackages = const [],
    bool ipv6 = true,
  }) {
    if (nodes.isEmpty) {
      throw ArgumentError('no nodes');
    }
    final names = nodes.map((n) => n.name).toList();

    final dnsServers = <Map<String, dynamic>>[
      {
        'type': 'https',
        'tag': 'remote',
        'server': '8.8.8.8',
        'detour': selectorTag,
      },
      {'type': 'udp', 'tag': 'direct-dns', 'server': '223.5.5.5'},
      if (mode != RouteMode.direct)
        {
          'type': 'fakeip',
          'tag': 'fakeip',
          'inet4_range': '198.18.0.0/15',
          if (ipv6) 'inet6_range': 'fc00::/18',
        },
    ];

    final dnsRules = <Map<String, dynamic>>[
      if (mode == RouteMode.rule)
        {'rule_set': 'geosite-cn', 'server': 'direct-dns'},
      if (mode != RouteMode.direct)
        {
          'query_type': ['A', 'AAAA'],
          'server': 'fakeip',
        },
    ];

    Map<String, dynamic> ruleSet(String tag) => ruleSetDir != null
        ? {
            'type': 'local',
            'tag': tag,
            'format': 'binary',
            'path': '$ruleSetDir/$tag.srs',
          }
        : {
            'type': 'remote',
            'tag': tag,
            'format': 'binary',
            'url':
                'https://raw.githubusercontent.com/SagerNet/sing-${tag.split('-').first}/rule-set/$tag.srs',
            'download_detour': selectorTag,
            'update_interval': '7d',
          };

    final routeRules = <Map<String, dynamic>>[
      {'action': 'sniff'},
      {'protocol': 'dns', 'action': 'hijack-dns'},
      {'ip_is_private': true, 'outbound': 'direct'},
      if (mode == RouteMode.rule)
        {
          'rule_set': ['geoip-cn', 'geosite-cn'],
          'outbound': 'direct',
        },
    ];

    return {
      'log': {'level': 'info', 'timestamp': true},
      'dns': {
        'servers': dnsServers,
        'rules': dnsRules,
        'final': mode == RouteMode.direct ? 'direct-dns' : 'remote',
        'strategy': ipv6 ? 'prefer_ipv4' : 'ipv4_only',
      },
      'inbounds': [
        {
          'type': 'tun',
          'tag': 'tun-in',
          'address': ['172.19.0.1/30', if (ipv6) 'fdfe:dcba:9876::1/126'],
          'mtu': 9000,
          'auto_route': true,
          'strict_route': true,
          'stack': 'mixed',
          if (includePackages.isNotEmpty) 'include_package': includePackages,
          if (excludePackages.isNotEmpty) 'exclude_package': excludePackages,
          'platform': {
            'http_proxy': {'enabled': false},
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
        if (mode == RouteMode.rule)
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
          'external_controller': '127.0.0.1:$clashApiPort',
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
    List<String> includePackages = const [],
    List<String> excludePackages = const [],
    bool ipv6 = true,
  }) => jsonEncode(
    build(
      nodes: nodes,
      mode: mode,
      clashSecret: clashSecret,
      ruleSetDir: ruleSetDir,
      includePackages: includePackages,
      excludePackages: excludePackages,
      ipv6: ipv6,
    ),
  );
}
