import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;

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
enum InboundKind {
  /// Temporary no-TUN core for disconnected latency probe (307).
  latencyProbe,
  androidTun,
  windowsTun,
  windowsProxy,
}

/// Generates a sing-box configuration JSON from portal nodes.
///
/// Pure function (no I/O) so it is unit-testable and shared verbatim by
/// Android (libbox) and Windows (sing-box subprocess) builds.
///
/// Layout:
/// - TUN inbound (platform layer supplies the fd on Android via
///   VpnService; on Windows sing-box creates the wintun adapter itself).
/// - Outbounds: one selector per strategy group （默认分流 keeps the
///   historical tag "proxy", other groups use their name as tag;
///   members auto + each node + direct, default = the user's saved
///   choice for that group or the group's own default), a single
///   shared urltest "auto", one outbound per node, direct, block.
///   Selectors exist in every mode so a choice can be switched live
///   at any time; classification rules only apply in rule mode.
/// - DNS: remote DoH through proxy, direct resolver for CN/direct,
///   fakeip for A/AAAA in rule/global modes; hijack-dns route action so
///   app DNS cannot leak around the tunnel. HTTPS/SVCB queries are
///   rejected so apps fall back to A/AAAA instead of stalling on
///   record types the proxy path handles poorly.
/// - Direct DNS has a backup server (direct-dns-backup): node
///   outbounds alternate their domain_resolver between the two direct
///   DoH servers so one dead resolver IP cannot take down every
///   domain-hosted node, and direct-domain plus geosite-cn DNS rules
///   evaluate the primary then fall back to the backup (sing-box
///   1.14 evaluate/respond). default_domain_resolver stays direct-dns.
/// - Every delivered node is validated before it reaches the config:
///   a node whose parameters sing-box would reject (bad flow/uTLS
///   fingerprint/Reality key/short id/obfs type, empty credential,
///   malformed host, ...) is dropped on its own — with a log line
///   naming the node and the reason, never the credential — instead
///   of making sing-box refuse the whole config and every node with
///   it. Only when no valid node remains does build() throw.
/// - Rule mode: private + 02yun.top direct first, then the manual
///   direct/proxy domain lists, then strategy-group classification
///   (domain_suffix / ip_cidr per group, in delivered group order —
///   人工智能 before 谷歌服务 so gemini.google.com lands in 人工智能）,
///   then geoip-cn/geosite-cn direct, final = 默认分流 selector.
///   Global: everything -> 默认分流. Direct: everything -> direct.
///   Server-delivered direct domains and group classification only
///   apply in rule mode; global and direct modes keep just the
///   mandatory 02yun.top so a bad delivered list can never break
///   global mode diagnostics.
/// - Group DNS follows the group's effective selection in rule
///   mode: a group pointing at 直连 resolves via direct DNS (real
///   answers, so domestic CDN localization for 大陆抖音/苹果服务
///   keeps working and its QUIC stays untouched); a group pointing
///   at a node resolves A/AAAA to fakeip like the manual proxy list,
///   so classification matches the preserved domain even without
///   SNI sniffing. QUIC to a proxied group is rejected before its
///   classification rule, same intent as the final QUIC reject.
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

  /// uTLS fingerprints sing-box accepts (docs/configuration/shared/tls).
  /// The legacy chrome_* values were removed in sing-box 1.10 and fall
  /// back to chrome there, so they are accepted and normalized to
  /// 'chrome' instead of dropping the node.
  static const _utlsFingerprints = {
    'chrome',
    'firefox',
    'edge',
    'safari',
    '360',
    'qq',
    'ios',
    'android',
    'random',
    'randomized',
  };
  static const _legacyUtlsFingerprints = {
    'chrome_psk',
    'chrome_psk_shuffle',
    'chrome_padding_psk_shuffle',
    'chrome_pq',
    'chrome_pq_psk',
  };

  static final _uuidRe = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );
  static final _hexRe = RegExp(r'^[0-9a-fA-F]*$');
  static final _hostnameRe = RegExp(r'^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*\.?$');

  static bool _isValidIpv6(String s) {
    if (!s.contains(':') || s.contains('%')) return false;
    final halves = s.split('::');
    if (halves.length > 2) return false;
    // Counts 16-bit groups in one side; an embedded IPv4 tail counts
    // as two groups. Returns -1 when malformed.
    int groups(String part) {
      if (part.isEmpty) return 0;
      final pieces = part.split(':');
      var count = 0;
      for (var i = 0; i < pieces.length; i++) {
        final piece = pieces[i];
        if (piece.contains('.')) {
          if (i != pieces.length - 1) return -1;
          final octets = piece.split('.');
          if (octets.length != 4) return -1;
          for (final octet in octets) {
            final value = int.tryParse(octet);
            if (value == null || value < 0 || value > 255) return -1;
          }
          count += 2;
        } else {
          if (piece.isEmpty ||
              piece.length > 4 ||
              int.tryParse(piece, radix: 16) == null) {
            return -1;
          }
          count += 1;
        }
      }
      return count;
    }

    if (halves.length == 1) return groups(s) == 8;
    final head = groups(halves[0]);
    final tail = groups(halves[1]);
    // '::' must stand for at least one all-zero group.
    return head >= 0 && tail >= 0 && head + tail < 8;
  }

  /// Trims [raw] and returns it when it is a bare host sing-box can
  /// dial: a hostname, an IPv4 literal, or an IPv6 literal (brackets
  /// stripped). Anything carrying a scheme, a port, a path, userinfo
  /// or whitespace returns null — delivered that way the node could
  /// never connect, and some forms make sing-box reject the config.
  static String? _normalizeHost(String raw) {
    final host = raw.trim();
    if (host.isEmpty ||
        host.contains(RegExp(r'\s')) ||
        host.contains('/') ||
        host.contains(r'\') ||
        host.contains('@') ||
        host.contains('?') ||
        host.contains('#') ||
        host.contains('*')) {
      return null;
    }
    if (host.startsWith('[')) {
      final end = host.indexOf(']');
      // Only a bare [ipv6] is accepted; '[ipv6]:port' carries a port.
      if (end < 0 || end != host.length - 1) return null;
      final inside = host.substring(1, end);
      return _isValidIpv6(inside) ? inside : null;
    }
    if (host.contains('[') || host.contains(']')) return null;
    final colons = ':'.allMatches(host).length;
    if (colons == 1) return null; // host:port — port travels separately
    if (colons >= 2) return _isValidIpv6(host) ? host : null;
    return _hostnameRe.hasMatch(host) ? host : null;
  }

  /// Decodes a Reality public key (base64url or standard base64,
  /// padded or not) and returns the canonical unpadded base64url
  /// form sing-box expects, or null unless it decodes to exactly
  /// 32 bytes (an X25519 public key).
  static String? _normalizeRealityPublicKey(String raw) {
    final value = raw.trim();
    if (!RegExp(r'^[A-Za-z0-9+/_-]+={0,2}$').hasMatch(value)) return null;
    final unpadded = value
        .replaceAll('-', '+')
        .replaceAll('_', '/')
        .replaceAll('=', '');
    if (unpadded.length % 4 == 1) return null;
    final padded = unpadded.padRight(((unpadded.length + 3) ~/ 4) * 4, '=');
    try {
      final bytes = base64Decode(padded);
      if (bytes.length != 32) return null;
      return base64UrlEncode(bytes).replaceAll('=', '');
    } on FormatException {
      return null;
    }
  }

  /// Validates one delivered node against everything [nodeOutbound]
  /// would emit. Returns the node to use — protocol/host/params
  /// normalized (trimmed, lower-cased where sing-box is
  /// case-sensitive) so a merely untidy delivery still connects —
  /// or a short reason code when the node must be dropped. Reasons
  /// never contain the credential or other parameter values.
  static ({PortalNode? node, String? reason}) _validateNode(
    PortalNode n, {
    Set<String> extraReservedTags = const {},
  }) {
    ({PortalNode? node, String? reason}) drop(String reason) =>
        (node: null, reason: reason);

    // Group selector tags are reserved too: a node named like a
    // group （人工智能…) would duplicate the selector's tag and
    // make sing-box refuse the whole config.
    const reservedTags = {selectorTag, autoTag, 'direct', 'block'};
    if (n.name.trim().isEmpty) return drop('empty name');
    if (reservedTags.contains(n.name) || extraReservedTags.contains(n.name)) {
      return drop('reserved name');
    }
    final protocol = n.protocol.trim().toLowerCase();
    if (protocol != 'hysteria2' && protocol != 'vless') {
      return drop('unknown protocol');
    }
    final host = _normalizeHost(n.host);
    if (host == null) return drop('invalid host');
    if (n.port < 1 || n.port > 65535) return drop('invalid port');
    if (n.credential.trim().isEmpty) return drop('empty credential');

    final params = Map<String, String>.of(n.params);
    // SNI reaches tls.server_name on both protocols; a malformed one
    // is a broken node, not something to pass through.
    final sni = params['sni']?.trim() ?? '';
    if (sni.isNotEmpty) {
      final normalizedSni = _normalizeHost(sni);
      if (normalizedSni == null) return drop('invalid sni');
      params['sni'] = normalizedSni;
    }

    var credential = n.credential;
    if (protocol == 'hysteria2') {
      final obfs = params['obfs']?.trim().toLowerCase() ?? '';
      if (obfs.isNotEmpty) {
        // salamander is the only obfs type sing-box knows; anything
        // else makes it refuse the whole config. It is useless
        // without its password, so that pairing is required too.
        if (obfs != 'salamander') return drop('unknown obfs type');
        if ((params['obfs-password'] ?? '').isEmpty) {
          return drop('obfs without password');
        }
        params['obfs'] = obfs;
      }
    } else {
      // sing-box parses the VLESS uuid strictly; a non-UUID value
      // fails the whole config, not just this node.
      credential = n.credential.trim();
      if (!_uuidRe.hasMatch(credential)) return drop('invalid uuid');
      final flow = params['flow']?.trim() ?? '';
      if (flow.isNotEmpty && flow != 'xtls-rprx-vision') {
        return drop('unknown flow');
      }
      if (flow.isNotEmpty) params['flow'] = flow;
      final fp = params['fp']?.trim().toLowerCase() ?? '';
      if (fp.isNotEmpty) {
        if (_legacyUtlsFingerprints.contains(fp)) {
          params['fp'] = 'chrome';
        } else if (_utlsFingerprints.contains(fp)) {
          params['fp'] = fp;
        } else {
          return drop('unknown utls fingerprint');
        }
      }
      final pbk = params['pbk']?.trim() ?? '';
      final security = params['security']?.trim().toLowerCase() ?? '';
      if (pbk.isEmpty) {
        // Delivered as Reality but with no public key: emitting a
        // plain-TLS outbound would silently never connect.
        if (security == 'reality') return drop('reality without public key');
      } else {
        final normalizedPbk = _normalizeRealityPublicKey(pbk);
        if (normalizedPbk == null) {
          return drop('invalid reality public key');
        }
        params['pbk'] = normalizedPbk;
        final sid = params['sid']?.trim() ?? '';
        // Reality short_id is hex for at most 8 bytes; odd-length
        // hex cannot decode at all.
        if (sid.length > 16 || sid.length.isOdd || !_hexRe.hasMatch(sid)) {
          return drop('invalid reality short id');
        }
        if (sid.isNotEmpty) params['sid'] = sid;
      }
    }

    return (
      node: PortalNode(
        name: n.name,
        protocol: protocol,
        host: host,
        port: n.port,
        credential: credential,
        params: params,
      ),
      reason: null,
    );
  }

  static void _logDroppedNode(
    String name,
    String reason,
    void Function(String nodeName, String reason)? onNodeDropped,
  ) {
    // Name and reason only — never the credential or parameter
    // values. Control characters are flattened so a crafted node
    // name cannot forge extra log lines.
    final safeName = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
    debugPrint('[02cloud] dropped invalid node "$safeName": $reason');
    onNodeDropped?.call(name, reason);
  }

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
  /// [routing] — server-delivered manual lists + strategy groups;
  /// null uses [RoutingRules.defaults] (built-in groups).
  /// [groupSelections] — the user's saved choice per group name
  /// ('auto' | 'direct' | node name). A choice naming a node that
  /// is not in the valid node list falls back to the group's own
  /// default instead of pointing the selector at a missing outbound.
  /// [onNodeDropped] — called with the node name and a short reason
  /// for every delivered node dropped as invalid (also logged via
  /// debugPrint); lets the caller surface "a node was unusable"
  /// without this pure generator knowing about UI.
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
    Map<String, String> groupSelections = const {},
    void Function(String nodeName, String reason)? onNodeDropped,
    ({String username, String password})? probeAuth,
  }) {
    final effectiveRouting = routing ?? RoutingRules.defaults();
    final groups = effectiveRouting.groups;
    final groupTags = {
      for (final g in groups)
        if (!g.isDefaultGroup) g.name,
    };
    // Validate node by node and drop only the bad ones (duplicate/
    // reserved tag, malformed host, bad port, unknown protocol,
    // parameters sing-box would reject, ...) instead of letting one
    // bad delivered node make sing-box refuse the whole config and
    // kill the tunnel for every node. A later good node reusing a
    // dropped node's name is still kept.
    final seenNames = <String>{};
    final validNodes = <PortalNode>[];
    for (final delivered in nodes) {
      final checked = _validateNode(delivered, extraReservedTags: groupTags);
      final node = checked.node;
      if (node == null) {
        _logDroppedNode(delivered.name, checked.reason!, onNodeDropped);
        continue;
      }
      if (!seenNames.add(node.name)) {
        _logDroppedNode(node.name, 'duplicate name', onNodeDropped);
        continue;
      }
      validNodes.add(node);
    }
    if (validNodes.isEmpty) {
      throw ArgumentError('no nodes');
    }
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

    // The selection a group actually runs with: the user's saved
    // choice when it still names a real member (auto / direct / a
    // surviving node), otherwise the group's own default.
    String selectionFor(StrategyGroup group) {
      final chosen = groupSelections[group.name];
      if (chosen == StrategyGroup.autoSelection ||
          chosen == StrategyGroup.directSelection ||
          (chosen != null && names.contains(chosen))) {
        return chosen!;
      }
      return group.defaultSelection;
    }

    // 308: 默认分流 pointing at 直连 — unclassified traffic goes
    // direct, so its DNS must be real direct answers (not fakeip
    // into the selector) and its QUIC must not be rejected.
    final defaultDirect =
        mode != RouteMode.direct &&
        selectionFor(effectiveRouting.defaultGroup) ==
            StrategyGroup.directSelection;
    // Remote DNS detour: a selector that actually goes through a
    // node. When 默认分流 is direct but another group is proxied,
    // detouring remote DNS via 默认分流 would send it direct.
    var remoteDetour = selectorTag;
    if (defaultDirect) {
      for (final group in groups) {
        if (!group.isDefaultGroup &&
            selectionFor(group) != StrategyGroup.directSelection) {
          remoteDetour = group.tag;
          break;
        }
      }
    }

    // Group DNS rules (rule mode only, in delivered group order so
    // an overlapping suffix resolves by the first matching group —
    // gemini.google.com via 人工智能， not 谷歌服务）. A group pointing
    // at 直连 gets the direct-DNS evaluate/respond/backup trio (real
    // answers, domestic CDN localization, QUIC untouched); a group
    // pointing at a node gets fakeip for A/AAAA plus remote for the
    // rest, exactly like the manual proxy list, so route
    // classification matches the preserved domain.
    final groupDnsRules = <Map<String, dynamic>>[];
    if (mode == RouteMode.rule) {
      for (var i = 0; i < groups.length; i++) {
        final group = groups[i];
        if (group.isDefaultGroup || group.domains.isEmpty) continue;
        if (selectionFor(group) == StrategyGroup.directSelection) {
          final tag = 'group-direct-$i-primary';
          groupDnsRules.addAll([
            {
              'domain_suffix': group.domains,
              'action': 'evaluate',
              'server': 'direct-dns',
              'tag': tag,
              'timeout': '3s',
            },
            {
              'domain_suffix': group.domains,
              'match_response': tag,
              'response_rcode': 'NOERROR',
              'action': 'respond',
            },
            {'domain_suffix': group.domains, 'server': 'direct-dns-backup'},
          ]);
        } else {
          groupDnsRules.addAll([
            {
              'domain_suffix': group.domains,
              'query_type': ['A', 'AAAA'],
              'server': 'fakeip',
            },
            {'domain_suffix': group.domains, 'server': 'remote'},
          ]);
        }
      }
    }

    // Group classification route rules (rule mode only, delivered
    // group order). QUIC to a group that would go through a node is
    // rejected just before its classification rule so browsers fall
    // back to TCP instead of nesting QUIC inside the node — the
    // same intent as the trailing generic QUIC reject, which the
    // classification rule would otherwise shadow. A group pointing
    // at 直连 keeps its QUIC, like CN/private traffic.
    final groupRouteRules = <Map<String, dynamic>>[];
    if (mode == RouteMode.rule) {
      for (final group in groups) {
        if (group.isDefaultGroup) continue;
        final proxied = selectionFor(group) != StrategyGroup.directSelection;
        if (proxied && group.domains.isNotEmpty) {
          groupRouteRules.add({
            'domain_suffix': group.domains,
            'network': 'udp',
            'port': 443,
            'action': 'reject',
            'no_drop': true,
          });
        }
        if (proxied && group.cidrs.isNotEmpty) {
          groupRouteRules.add({
            'ip_cidr': group.cidrs,
            'network': 'udp',
            'port': 443,
            'action': 'reject',
            'no_drop': true,
          });
        }
        if (group.domains.isNotEmpty) {
          groupRouteRules.add({
            'domain_suffix': group.domains,
            'outbound': group.tag,
          });
        }
        if (group.cidrs.isNotEmpty) {
          groupRouteRules.add({'ip_cidr': group.cidrs, 'outbound': group.tag});
        }
      }
    }

    final dnsServers = <Map<String, dynamic>>[
      {
        'type': 'https',
        'tag': 'remote',
        'server': '8.8.8.8',
        'detour': remoteDetour,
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
      // Strategy-group DNS after the manual lists (manual choices
      // win) and before geosite-cn (a group pointing at a node must
      // not be resolved as CN-direct just because its domain is in
      // geosite-cn, and vice versa).
      ...groupDnsRules,
      // geosite-cn gets the same evaluate/respond/backup fallback
      // as the direct domains above: with only the primary here, a
      // dead 223.5.5.5 would leave every CN domain unresolvable in
      // rule mode even though the backup resolver is healthy.
      if (hasRuleSets) ...[
        {
          'rule_set': 'geosite-cn',
          'action': 'evaluate',
          'server': 'direct-dns',
          'tag': 'geosite-cn-primary',
          'timeout': '3s',
        },
        {
          'rule_set': 'geosite-cn',
          'match_response': 'geosite-cn-primary',
          'response_rcode': 'NOERROR',
          'action': 'respond',
        },
        {'rule_set': 'geosite-cn', 'server': 'direct-dns-backup'},
      ],
      // Catch-all: fakeip when unclassified traffic goes through
      // the 默认分流 selector; real direct answers (with backup)
      // when 默认分流 is 直连 (308).
      if (defaultDirect) ...[
        {
          'action': 'evaluate',
          'server': 'direct-dns',
          'tag': 'default-direct-primary',
          'timeout': '3s',
        },
        {
          'match_response': 'default-direct-primary',
          'response_rcode': 'NOERROR',
          'action': 'respond',
        },
        {'server': 'direct-dns-backup'},
      ] else if (mode != RouteMode.direct)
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
      // Strategy-group classification after the manual lists and
      // before CN direct: a group the user pointed at a node must
      // win over geoip/geosite-cn, and a group pointing at 直连
      // must win over the final 默认分流 selector.
      ...groupRouteRules,
      if (hasRuleSets)
        {
          'rule_set': ['geoip-cn', 'geosite-cn'],
          'outbound': 'direct',
        },
      // Remaining UDP 443 would go through the proxy (final):
      // reject for fast TCP fallback. Direct/CN/private QUIC above
      // is untouched, and when 默认分流 is 直连 the remaining QUIC
      // is direct too, so it is kept (308).
      if (mode != RouteMode.direct && !defaultDirect)
        {'network': 'udp', 'port': 443, 'action': 'reject', 'no_drop': true},
    ];

    // One selector per group, all sharing the single urltest
    // "auto". 默认分流 keeps the historical 'proxy' tag and stays
    // first (health/latency code reads it); the other groups
    // follow the urltest in delivered order.
    Map<String, dynamic> groupSelector(StrategyGroup group) => {
      'type': 'selector',
      'tag': group.tag,
      'outbounds': [autoTag, ...names, 'direct'],
      'default': selectionFor(group),
      // Switching must kill existing (possibly stuck) connections,
      // or users conclude switching "did nothing".
      'interrupt_exist_connections': true,
    };

    return {
      'log': {'level': 'warn', 'timestamp': true, 'output': ?logPath},
      'dns': {
        'servers': dnsServers,
        'rules': dnsRules,
        'final': mode == RouteMode.direct ? 'direct-dns' : 'remote',
        'strategy': ipv6 ? 'prefer_ipv4' : 'ipv4_only',
      },
      'inbounds': [
        if (inbound == InboundKind.windowsProxy ||
            inbound == InboundKind.latencyProbe)
          {
            'type': 'mixed',
            'tag': 'mixed-in',
            'listen': '127.0.0.1',
            'listen_port': mixedPort,
            // 308: the temporary probe proxy requires random
            // credentials so other apps cannot borrow it.
            if (inbound == InboundKind.latencyProbe && probeAuth != null)
              'users': [
                {
                  'username': probeAuth.username,
                  'password': probeAuth.password,
                },
              ],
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
        groupSelector(effectiveRouting.defaultGroup),
        {
          'type': 'urltest',
          'tag': autoTag,
          'outbounds': names,
          'url': 'https://www.gstatic.com/generate_204',
          'interval': '10m',
          'tolerance': 120,
          // 307: switching must not kill in-flight downloads.
          'interrupt_exist_connections': false,
        },
        for (final group in groups)
          if (!group.isDefaultGroup) groupSelector(group),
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
        'auto_detect_interface': inbound != InboundKind.latencyProbe,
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
        'cache_file': {
          'enabled': inbound != InboundKind.latencyProbe,
          'store_fakeip': true,
        },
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
    Map<String, String> groupSelections = const {},
    void Function(String nodeName, String reason)? onNodeDropped,
    ({String username, String password})? probeAuth,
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
      groupSelections: groupSelections,
      onNodeDropped: onNodeDropped,
      probeAuth: probeAuth,
    ),
  );
}
