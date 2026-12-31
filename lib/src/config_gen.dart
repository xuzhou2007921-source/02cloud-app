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
///   rejected only where the answer would be proxied (manual proxy
///   list, proxied groups, proxied catch-all) so apps fall back to
///   A/AAAA there, while direct/CN/local names keep their HTTPS
///   records and QUIC discovery (309). Local hostnames
///   (localhost, *.local/*.lan/*.home/*.internal, single-label names,
///   reverse zones) resolve through the system local resolver and
///   route direct — never hijacked to AliDNS/Google/fakeip (309).
///   reverse_mapping is on so a connection to a real IP that was
///   resolved through the hijacked DNS still matches domain rules
///   (309). Known public DoT/DoH endpoints are rejected in
///   rule/global modes so app-private DNS cannot bypass fakeip
///   classification or leak around a direct default (309).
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

  /// 309: suffixes that only ever name LAN/local hosts. They must
  /// resolve via the system local resolver (router/mDNS/hosts) and
  /// route direct; sending them to AliDNS/Google leaks the LAN
  /// hostname and usually returns NXDOMAIN, and fakeip would make
  /// the LAN device unreachable. None of these is a public TLD.
  static const localDomainSuffixes = [
    'local',
    'lan',
    'home',
    'home.arpa',
    'internal',
    'intranet',
    'corp',
    'in-addr.arpa',
    'ip6.arpa',
  ];

  /// 309: well-known public DoH hostnames. An app resolving through
  /// these inside TLS bypasses the hijacked DNS entirely: later
  /// connections carry real IPs with no domain to classify, and
  /// with a direct default the queries leak straight out. Rejected
  /// in rule/global modes so apps fall back to system DNS (which
  /// we hijack); direct mode leaves them alone.
  static const dohDomainSuffixes = [
    'dns.google',
    'cloudflare-dns.com',
    'dns.alidns.com',
    'doh.pub',
    'dns.quad9.net',
    'dns.nextdns.io',
    'doh.dns.sb',
    'dns.adguard-dns.com',
  ];

  /// 309: well-known public resolver IPs (DoH on 443, DoT on 853).
  /// Same bypass as [dohDomainSuffixes] but addressed by IP, so
  /// domain rules never see it. Our own DNS servers dial these
  /// from the core (detour/direct), not through inbound route
  /// rules, so rejecting inbound traffic to them is safe.
  static const dohResolverCidrs = [
    '8.8.8.8/32',
    '8.8.4.4/32',
    '1.1.1.1/32',
    '1.0.0.1/32',
    '9.9.9.9/32',
    '149.112.112.112/32',
    '223.5.5.5/32',
    '223.6.6.6/32',
    '119.29.29.29/32',
    '2001:4860:4860::8888/128',
    '2001:4860:4860::8844/128',
    '2606:4700:4700::1111/128',
    '2606:4700:4700::1001/128',
    '2620:fe::fe/128',
    '2620:fe::9/128',
  ];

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

  /// 309: parameter aliases different panels/share links use for
  /// the same thing. Normalized to the canonical key on the left
  /// so nodeOutbound only ever reads one spelling.
  static const _paramAliases = {
    'allowInsecure': 'insecure',
    'allow_insecure': 'insecure',
    'fingerprint': 'fp',
    'obfs_password': 'obfs-password',
    'obfsMinPacketSize': 'obfs-min-packet-size',
    'obfs_min_packet_size': 'obfs-min-packet-size',
    'min_packet_size': 'obfs-min-packet-size',
    'obfsMaxPacketSize': 'obfs-max-packet-size',
    'obfs_max_packet_size': 'obfs-max-packet-size',
    'max_packet_size': 'obfs-max-packet-size',
    'pin-sha256': 'pinSHA256',
    'pcs': 'pinSHA256',
    'service_name': 'serviceName',
    'packet_encoding': 'packetEncoding',
    'hop_interval': 'hop-interval',
    'mport': 'ports',
  };

  /// Parses a bandwidth parameter ("100", "100 Mbps", "100mbps")
  /// into whole Mbps, or null when it carries no usable number.
  /// 309: bandwidth is only ever what the node itself declares —
  /// never a hard-coded guess (a wrong brutal-CC rate throttles
  /// or floods the link; absent means BBR).
  static int? _parseMbps(String raw) {
    final m = RegExp(
      r'^\s*(\d+(?:\.\d+)?)\s*(?:mbps|mbit/s|m)?\s*$',
      caseSensitive: false,
    ).firstMatch(raw);
    if (m == null) return null;
    final v = double.tryParse(m.group(1)!);
    if (v == null || v <= 0 || v > 100000) return null;
    return v.round();
  }

  /// Validates a certificate pin (base64 SHA-256 of the public
  /// key, 32 bytes) and returns canonical standard base64.
  static String? _normalizePin(String raw) {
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
      return base64Encode(bytes);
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
  ///
  /// 309: parameters are never silently ignored. Anything the
  /// client cannot honor either drops the node (transport/security
  /// it cannot speak — emitting a plain outbound would silently
  /// never connect) or lands in [warnings] with the parameter
  /// name, so the caller can log it. Supported-but-previously-
  /// ignored parameters (gecko obfs, ws/grpc/httpupgrade/http/
  /// quic transports, alpn, cert pin, port hopping, declared
  /// bandwidth, security=none) are now really emitted.
  static ({PortalNode? node, String? reason, List<String> warnings})
  _validateNode(PortalNode n, {Set<String> extraReservedTags = const {}}) {
    final warnings = <String>[];
    ({PortalNode? node, String? reason, List<String> warnings}) drop(
      String reason,
    ) => (node: null, reason: reason, warnings: warnings);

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

    // Canonicalize aliases first; an explicit canonical key wins
    // over an alias carrying a different value.
    final params = <String, String>{};
    for (final e in n.params.entries) {
      final key = _paramAliases[e.key] ?? e.key;
      if (key == e.key || !params.containsKey(key)) params[key] = e.value;
    }
    // SNI reaches tls.server_name on both protocols; a malformed one
    // is a broken node, not something to pass through.
    final sni = params['sni']?.trim() ?? '';
    if (sni.isNotEmpty) {
      final normalizedSni = _normalizeHost(sni);
      if (normalizedSni == null) return drop('invalid sni');
      params['sni'] = normalizedSni;
    }
    // ALPN tokens reach tls.alpn on both protocols.
    final alpn = params['alpn']?.trim() ?? '';
    if (alpn.isNotEmpty) {
      final tokens = alpn
          .split(',')
          .map((t) => t.trim().toLowerCase())
          .where((t) => t.isNotEmpty)
          .toList();
      if (tokens.isEmpty ||
          tokens.any((t) => !RegExp(r'^[a-z0-9][a-z0-9./_-]*$').hasMatch(t))) {
        return drop('invalid alpn');
      }
      params['alpn'] = tokens.join(',');
    }
    // Certificate pin: honored, not ignored (309). A malformed pin
    // is a broken node — ignoring it would silently weaken the
    // verification the delivery asked for.
    final pin = params['pinSHA256']?.trim() ?? '';
    if (pin.isNotEmpty) {
      final normalizedPin = _normalizePin(pin);
      if (normalizedPin == null) return drop('invalid cert pin');
      params['pinSHA256'] = normalizedPin;
    }

    var credential = n.credential;
    final known = <String>{'sni', 'insecure', 'alpn', 'pinSHA256'};
    if (protocol == 'hysteria2') {
      known.addAll({
        'obfs',
        'obfs-password',
        'obfs-min-packet-size',
        'obfs-max-packet-size',
        'security',
        'ports',
        'hop-interval',
        'up',
        'down',
        'up_mbps',
        'down_mbps',
        'upmbps',
        'downmbps',
        'upMbps',
        'downMbps',
      });
      final security = params['security']?.trim().toLowerCase() ?? '';
      if (security.isNotEmpty && security != 'tls') {
        return drop('unsupported security');
      }
      if (security.isNotEmpty) params['security'] = security;
      final obfs = params['obfs']?.trim().toLowerCase() ?? '';
      if (obfs.isNotEmpty) {
        // sing-box 1.14 knows salamander and gecko; anything else
        // makes it refuse the whole config. 309: gecko used to be
        // dropped here as "unknown" even though the core speaks
        // it. Obfs is useless without its password, so that
        // pairing is required too.
        if (obfs != 'salamander' && obfs != 'gecko') {
          return drop('unknown obfs type');
        }
        if ((params['obfs-password'] ?? '').isEmpty) {
          return drop('obfs without password');
        }
        params['obfs'] = obfs;
        // Gecko packet-size bounds (sing-box defaults 512/1200).
        int? packetSize(String key) {
          final raw = params[key]?.trim() ?? '';
          if (raw.isEmpty) return null;
          final v = int.tryParse(raw);
          return (v != null && v > 0 && v <= 65535) ? v : -1;
        }

        final minSize = packetSize('obfs-min-packet-size');
        final maxSize = packetSize('obfs-max-packet-size');
        if (minSize == -1 || maxSize == -1) {
          return drop('invalid obfs packet size');
        }
        if (obfs == 'gecko') {
          if (minSize != null && maxSize != null && minSize > maxSize) {
            return drop('invalid obfs packet size');
          }
          if (minSize != null) {
            params['obfs-min-packet-size'] = '$minSize';
          }
          if (maxSize != null) {
            params['obfs-max-packet-size'] = '$maxSize';
          }
        } else if (minSize != null || maxSize != null) {
          warnings.add('obfs packet size ignored for salamander');
          params.remove('obfs-min-packet-size');
          params.remove('obfs-max-packet-size');
        }
      } else if ((params['obfs-password'] ?? '').isNotEmpty) {
        warnings.add('obfs-password without obfs type ignored');
      }
      // Declared bandwidth only (309): up/down in Mbps from the
      // node itself. Absent = no up_mbps/down_mbps at all (BBR),
      // never a hard-coded rate. Unparseable = warning + BBR,
      // because guessing a rate is worse than none.
      for (final (keys, canonical) in [
        (['up_mbps', 'upmbps', 'upMbps', 'up'], 'up_mbps'),
        (['down_mbps', 'downmbps', 'downMbps', 'down'], 'down_mbps'),
      ]) {
        String? raw;
        for (final k in keys) {
          final v = params[k]?.trim() ?? '';
          if (v.isNotEmpty) {
            raw = v;
            break;
          }
        }
        for (final k in keys) {
          if (k != canonical) params.remove(k);
        }
        if (raw == null) {
          params.remove(canonical);
          continue;
        }
        final mbps = _parseMbps(raw);
        if (mbps == null) {
          warnings.add('unparseable $canonical ignored');
          params.remove(canonical);
        } else {
          params[canonical] = '$mbps';
        }
      }
      // Port hopping ranges ("2080:3000" or comma-separated).
      final ports = params['ports']?.trim() ?? '';
      if (ports.isNotEmpty) {
        final ranges = <String>[];
        for (final part in ports.split(',')) {
          final range = part.trim();
          final m = RegExp(r'^(\d{1,5})(?::(\d{1,5}))?$').firstMatch(range);
          if (m == null) return drop('invalid port hopping range');
          final lo = int.parse(m.group(1)!);
          final hi = m.group(2) == null ? lo : int.parse(m.group(2)!);
          if (lo < 1 || hi > 65535 || lo > hi) {
            return drop('invalid port hopping range');
          }
          // sing-box server_ports entries must be ranges,
          // even a single port ("4000:4000"); a bare port
          // fails core startup (caught by sing-box check).
          ranges.add('$lo:$hi');
        }
        params['ports'] = ranges.join(',');
      }
      final hop = params['hop-interval']?.trim() ?? '';
      if (hop.isNotEmpty) {
        // Accept "30", "30s", "1m" style; normalize bare seconds.
        final m = RegExp(r'^(\d+)(s|m|h)?$').firstMatch(hop);
        if (m == null) return drop('invalid hop interval');
        params['hop-interval'] = '${m.group(1)}${m.group(2) ?? 's'}';
        if (ports.isEmpty) {
          warnings.add('hop-interval without port hopping ignored');
        }
      }
    } else {
      known.addAll({
        'flow',
        'fp',
        'pbk',
        'sid',
        'spx',
        'security',
        'type',
        'encryption',
        'headerType',
        'host',
        'path',
        'serviceName',
        'mode',
        'packetEncoding',
      });
      // sing-box parses the VLESS uuid strictly; a non-UUID value
      // fails the whole config, not just this node.
      credential = n.credential.trim();
      if (!_uuidRe.hasMatch(credential)) return drop('invalid uuid');
      // VLESS encryption (ML-KEM etc.) is not spoken by sing-box;
      // emitting a plain outbound would silently never connect.
      final encryption = params['encryption']?.trim().toLowerCase() ?? '';
      if (encryption.isNotEmpty && encryption != 'none') {
        return drop('unsupported vless encryption');
      }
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
      final security = params['security']?.trim().toLowerCase() ?? '';
      if (security.isNotEmpty &&
          security != 'tls' &&
          security != 'reality' &&
          security != 'none') {
        return drop('unsupported security');
      }
      if (security.isNotEmpty) params['security'] = security;
      final pbk = params['pbk']?.trim() ?? '';
      if (pbk.isEmpty) {
        // Delivered as Reality but with no public key: emitting a
        // plain-TLS outbound would silently never connect.
        if (security == 'reality') return drop('reality without public key');
      } else {
        if (security == 'none') return drop('inconsistent security');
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
      // Reality spiderX only shapes camouflage crawling; sing-box
      // has no equivalent. Say so instead of silently dropping it.
      if ((params['spx']?.trim() ?? '').isNotEmpty) {
        warnings.add('spx (reality spiderX) not supported, ignored');
      }
      // Transport (309): ws/grpc/httpupgrade/http/quic are really
      // emitted; xhttp/splithttp/kcp/domainsocket cannot be spoken
      // by sing-box, so the node drops with a reason instead of
      // silently dialing plain TCP at a WS/gRPC server.
      var type = params['type']?.trim().toLowerCase() ?? '';
      if (type == 'raw') type = 'tcp';
      final headerType = params['headerType']?.trim().toLowerCase() ?? '';
      if (headerType.isNotEmpty && headerType != 'none') {
        if (headerType == 'http' && (type.isEmpty || type == 'tcp')) {
          type = 'http';
        } else {
          return drop('unsupported header type');
        }
      }
      const transports = {'tcp', 'ws', 'grpc', 'httpupgrade', 'http', 'quic'};
      if (type.isNotEmpty && !transports.contains(type)) {
        return drop('unsupported transport');
      }
      if (type.isNotEmpty) params['type'] = type;
      if (flow.isNotEmpty && type.isNotEmpty && type != 'tcp') {
        return drop('vision flow needs tcp transport');
      }
      if (flow.isNotEmpty && security == 'none') {
        return drop('vision flow needs tls/reality');
      }
      // Transport host/path/serviceName, validated so a malformed
      // delivery drops alone instead of breaking the config.
      final transportHost = params['host']?.trim() ?? '';
      if (transportHost.isNotEmpty) {
        final hosts = transportHost
            .split(',')
            .map((h) => h.trim())
            .where((h) => h.isNotEmpty)
            .toList();
        if (hosts.isEmpty || hosts.any((h) => _normalizeHost(h) == null)) {
          return drop('invalid transport host');
        }
        params['host'] = hosts.map((h) => _normalizeHost(h)!).join(',');
      }
      final path = params['path']?.trim() ?? '';
      if (path.isNotEmpty) {
        if (!path.startsWith('/') ||
            path.contains(RegExp(r'[\s\x00-\x1f\x7f]'))) {
          return drop('invalid transport path');
        }
        params['path'] = path;
      }
      final serviceName = params['serviceName']?.trim() ?? '';
      if (serviceName.contains(RegExp(r'[\s\x00-\x1f\x7f]'))) {
        return drop('invalid grpc service name');
      }
      final mode = params['mode']?.trim().toLowerCase() ?? '';
      if (mode.isNotEmpty && mode != 'gun') {
        warnings.add('grpc mode "$mode" not supported, using standard');
      }
      final packetEncoding =
          params['packetEncoding']?.trim().toLowerCase() ?? '';
      if (packetEncoding.isNotEmpty) {
        if (packetEncoding != 'xudp' &&
            packetEncoding != 'packetaddr' &&
            packetEncoding != 'none') {
          return drop('unknown packet encoding');
        }
        params['packetEncoding'] = packetEncoding;
      }
    }
    // 309: anything left over is named in a warning, never
    // silently ignored. Key names only — never values.
    for (final key in params.keys) {
      if (!known.contains(key) && (params[key]?.trim() ?? '').isNotEmpty) {
        warnings.add('unsupported parameter "$key" ignored');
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
      warnings: warnings,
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

  static void _logNodeWarning(
    String name,
    String warning,
    void Function(String nodeName, String warning)? onNodeWarning,
  ) {
    final safeName = name.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ');
    debugPrint('[02cloud] node "$safeName": $warning');
    onNodeWarning?.call(name, warning);
  }

  /// The nodes from [nodes] that would actually reach the config
  /// (valid + first of each name), without logging. 309: selection
  /// UI/state must judge "can the user pick this node" by this
  /// list, not the raw delivery — a dropped node used to stay
  /// selectable, then selector restore failed against the core.
  static List<PortalNode> usableNodes(
    List<PortalNode> nodes, {
    RoutingRules? routing,
  }) {
    final groups = (routing ?? RoutingRules.defaults()).groups;
    final groupTags = {
      for (final g in groups)
        if (!g.isDefaultGroup) g.name,
    };
    final seen = <String>{};
    final out = <PortalNode>[];
    for (final delivered in nodes) {
      final node = _validateNode(delivered, extraReservedTags: groupTags).node;
      if (node == null || !seen.add(node.name)) continue;
      out.add(node);
    }
    return out;
  }

  /// [domainResolver] — DNS server tag used to resolve this node's
  /// hostname. build() alternates nodes between the two direct DoH
  /// servers so a single dead resolver cannot break every node.
  static Map<String, dynamic> nodeOutbound(
    PortalNode n, {
    String? domainResolver,
  }) {
    final p = n.params;
    List<String>? alpn() {
      final raw = p['alpn']?.trim() ?? '';
      if (raw.isEmpty) return null;
      return raw.split(',').map((t) => t.trim()).toList();
    }

    if (n.protocol == 'hysteria2') {
      final tls = <String, dynamic>{
        'enabled': true,
        'server_name': (p['sni']?.isNotEmpty ?? false) ? p['sni'] : n.host,
        if (_needsInsecure(n)) 'insecure': true,
        if (alpn() != null) 'alpn': alpn(),
        if ((p['pinSHA256']?.isNotEmpty ?? false))
          'certificate_public_key_sha256': [p['pinSHA256']],
      };
      final ports = p['ports']?.trim() ?? '';
      final hop = p['hop-interval']?.trim() ?? '';
      return {
        'type': 'hysteria2',
        'tag': n.name,
        'server': n.host,
        'server_port': n.port,
        if (ports.isNotEmpty) 'server_ports': ports.split(','),
        if (ports.isNotEmpty && hop.isNotEmpty) 'hop_interval': hop,
        // 309: declared bandwidth only; absent = BBR, no guess.
        if (p['up_mbps'] != null) 'up_mbps': int.parse(p['up_mbps']!),
        if (p['down_mbps'] != null) 'down_mbps': int.parse(p['down_mbps']!),
        'password': n.credential,
        if ((p['obfs']?.isNotEmpty ?? false))
          'obfs': {
            'type': p['obfs'],
            'password': p['obfs-password'] ?? '',
            if (p['obfs'] == 'gecko' &&
                (p['obfs-min-packet-size']?.isNotEmpty ?? false))
              'min_packet_size': int.parse(p['obfs-min-packet-size']!),
            if (p['obfs'] == 'gecko' &&
                (p['obfs-max-packet-size']?.isNotEmpty ?? false))
              'max_packet_size': int.parse(p['obfs-max-packet-size']!),
          },
        'tls': tls,
        'domain_resolver': ?domainResolver,
      };
    }
    // vless (+ Reality / TLS / plain, + v2ray transport)
    final security = p['security']?.trim().toLowerCase() ?? '';
    final useTls = security != 'none';
    final tls = <String, dynamic>{
      'enabled': true,
      if ((p['sni']?.isNotEmpty ?? false)) 'server_name': p['sni'],
      if (_needsInsecure(n)) 'insecure': true,
      if (alpn() != null) 'alpn': alpn(),
      if ((p['pinSHA256']?.isNotEmpty ?? false))
        'certificate_public_key_sha256': [p['pinSHA256']],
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
    // 309: real transport emission. ws path may carry xray-style
    // ?ed=N early data; sing-box wants it as max_early_data with
    // the Sec-WebSocket-Protocol header name for xray compat.
    Map<String, dynamic>? transport() {
      final type = p['type']?.trim().toLowerCase() ?? '';
      if (type.isEmpty || type == 'tcp') return null;
      final host = p['host']?.trim() ?? '';
      var path = p['path']?.trim() ?? '';
      switch (type) {
        case 'ws':
          int? earlyData;
          final q = path.indexOf('?');
          if (q >= 0) {
            final query = Uri.splitQueryString(path.substring(q + 1));
            earlyData = int.tryParse(query['ed'] ?? '');
            path = path.substring(0, q);
          }
          return {
            'type': 'ws',
            if (path.isNotEmpty) 'path': path,
            if (host.isNotEmpty) 'headers': {'Host': host.split(',').first},
            if (earlyData != null && earlyData > 0) ...{
              'max_early_data': earlyData,
              'early_data_header_name': 'Sec-WebSocket-Protocol',
            },
          };
        case 'grpc':
          final serviceName = p['serviceName']?.trim() ?? '';
          return {
            'type': 'grpc',
            if (serviceName.isNotEmpty) 'service_name': serviceName,
          };
        case 'httpupgrade':
          return {
            'type': 'httpupgrade',
            if (host.isNotEmpty) 'host': host.split(',').first,
            if (path.isNotEmpty) 'path': path,
          };
        case 'http':
          return {
            'type': 'http',
            if (host.isNotEmpty) 'host': host.split(','),
            if (path.isNotEmpty) 'path': path,
          };
        case 'quic':
          return {'type': 'quic'};
        default:
          return null;
      }
    }

    final packetEncoding = p['packetEncoding']?.trim().toLowerCase() ?? '';
    return {
      'type': 'vless',
      'tag': n.name,
      'server': n.host,
      'server_port': n.port,
      'uuid': n.credential,
      if ((p['flow']?.isNotEmpty ?? false)) 'flow': p['flow'],
      if (packetEncoding != 'none')
        'packet_encoding': packetEncoding.isEmpty ? 'xudp' : packetEncoding,
      if (useTls) 'tls': tls,
      if (transport() != null) 'transport': transport(),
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
  /// [onNodeWarning] — 309: called for every parameter that was
  /// present but could not be honored (also logged); parameters
  /// are never silently ignored.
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
    void Function(String nodeName, String warning)? onNodeWarning,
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
      for (final warning in checked.warnings) {
        _logNodeWarning(delivered.name, warning, onNodeWarning);
      }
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
    // 309: the manual proxy list counts too — with every group
    // direct, manual-proxy DNS used to detour through the direct
    // 默认分流 selector, leaking the query straight to Google DoH
    // and returning real IPs for domains the user explicitly
    // asked to proxy. Manual proxy traffic itself likewise goes
    // via auto (fastest node) when 默认分流 is direct, instead of
    // following 默认分流 into direct/fakeip-dial failure.
    final manualProxyActive = mode == RouteMode.rule && proxyDomains.isNotEmpty;
    final manualProxyOutbound = defaultDirect ? autoTag : selectorTag;
    var remoteDetour = selectorTag;
    if (defaultDirect) {
      remoteDetour = autoTag;
      for (final group in groups) {
        if (!group.isDefaultGroup &&
            selectionFor(group) != StrategyGroup.directSelection) {
          remoteDetour = group.tag;
          break;
        }
      }
      if (remoteDetour == autoTag && !manualProxyActive) {
        // Truly everything direct: remote DNS is unreachable via
        // the catch-all direct trio; keep the detour on the
        // selector so no background node traffic is created.
        remoteDetour = selectorTag;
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
            // 309: HTTPS/SVCB only rejected where proxied (see
            // dnsRules); a direct group keeps QUIC discovery.
            {
              'domain_suffix': group.domains,
              'query_type': ['HTTPS', 'SVCB'],
              'action': 'reject',
            },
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
      // 309: system local resolver for LAN/local hostnames only
      // (see localDomainSuffixes rules below). On Android this is
      // the platform LocalDnsTransport bound to the underlying
      // network; on Windows the system resolver/hosts. The
      // neighbor_domain entries let single-label and .lan/.home
      // names be answered from the neighbor table (ARP/NDP)
      // instead of the upstream.
      {
        'type': 'local',
        'tag': 'local-dns',
        'neighbor_domain': ['.', '.lan', '.home', '.home.arpa', '.internal'],
      },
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
      // 309: local hostnames first, before any reject/fakeip/
      // direct-DoH rule: localhost, *.local/*.lan/*.home/
      // *.internal, reverse zones and single-label names belong
      // to the LAN/system resolver. Hijacking them to AliDNS/
      // Google leaks LAN names and breaks NAS/printer access.
      {
        'domain': ['localhost'],
        'server': 'local-dns',
      },
      {'domain_suffix': localDomainSuffixes, 'server': 'local-dns'},
      {
        'domain_regex': [r'^[^.]+$'],
        'server': 'local-dns',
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
      if (manualProxyActive)
        {
          'domain_suffix': proxyDomains,
          'query_type': ['HTTPS', 'SVCB'],
          'action': 'reject',
        },
      if (manualProxyActive)
        {
          'domain_suffix': proxyDomains,
          'query_type': ['A', 'AAAA'],
          'server': 'fakeip',
        },
      if (manualProxyActive)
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
      ] else if (mode != RouteMode.direct) ...[
        // 309: HTTPS/SVCB reject scoped to the proxied catch-all;
        // direct mode and direct groups/domains above keep them.
        {
          'query_type': ['HTTPS', 'SVCB'],
          'action': 'reject',
        },
        {
          'query_type': ['A', 'AAAA'],
          'server': 'fakeip',
        },
      ],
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
      // 309: LAN discovery stays on the LAN: mDNS/LLMNR and
      // multicast/broadcast destinations route direct, never into
      // a node (they cannot work through one and would leak LAN
      // service names).
      {
        'port': [5353, 5355],
        'outbound': 'direct',
      },
      {
        'ip_cidr': ['224.0.0.0/4', 'ff00::/8', '255.255.255.255/32'],
        'outbound': 'direct',
      },
      // 309: local hostnames route direct (matching the local-dns
      // rules above), before private/manual/group classification.
      {
        'domain': ['localhost'],
        'outbound': 'direct',
      },
      {'domain_suffix': localDomainSuffixes, 'outbound': 'direct'},
      {
        'domain_regex': [r'^[^.]+$'],
        'outbound': 'direct',
      },
      // 309: app-private DNS (DoT 853, known DoH domains/IPs)
      // bypasses the hijacked DNS: real IPs come back with no
      // domain to classify, and under a direct default the
      // queries leak straight out. Reject in rule/global modes
      // so apps fall back to system DNS; direct mode is the
      // user's explicit everything-direct choice, left alone.
      if (mode != RouteMode.direct) ...[
        {'port': 853, 'action': 'reject', 'no_drop': true},
        {
          'domain_suffix': dohDomainSuffixes,
          'action': 'reject',
          'no_drop': true,
        },
        {
          'ip_cidr': dohResolverCidrs,
          'port': [443, 853],
          'action': 'reject',
          'no_drop': true,
        },
      ],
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
        // 309: with 默认分流 direct, a fakeip destination belongs
        // to a proxied group/manual list (or is stale from a
        // previous session): it must go to a node that can map it
        // back to a domain, never dialed direct.
        {'ip_cidr': fakeIpCidrs, 'outbound': manualProxyOutbound},
      ],
      {'ip_is_private': true, 'outbound': 'direct'},
      {'domain_suffix': directDomains, 'outbound': 'direct'},
      // 309: manual proxy QUIC rejected like proxied-group QUIC
      // (it used to slip through this rule into the node, or
      // direct under a direct 默认分流）, and the manual list
      // itself goes via auto when 默认分流 is direct.
      if (manualProxyActive)
        {
          'domain_suffix': proxyDomains,
          'network': 'udp',
          'port': 443,
          'action': 'reject',
          'no_drop': true,
        },
      if (manualProxyActive)
        {'domain_suffix': proxyDomains, 'outbound': manualProxyOutbound},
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
    // 309: selector-cache consistency. The core's cache file
    // restores the last Clash-API selection over the config
    // default at startup, while DNS/QUIC rules in this config are
    // computed from the app's saved selections — a selection
    // changed while disconnected (or a dropped node falling back
    // to a group default) used to run with mismatched rules until
    // the app re-applied selections, and forever if that failed.
    // Keying the cache store by mode + effective selections means
    // a changed selection starts from a fresh store where the
    // config default (the saved selection) wins from the first
    // packet; unchanged selections keep the same store, so
    // store_fakeip mappings survive ordinary reconnects and rule
    // hot-reloads. FNV-1a over the selection string; not a secret.
    final cacheKeySource = [
      mode.name,
      for (final group in groups) '${group.name}=${selectionFor(group)}',
    ].join('|');
    var cacheHash = 0x811c9dc5;
    for (final unit in cacheKeySource.codeUnits) {
      cacheHash ^= unit;
      cacheHash = (cacheHash * 0x01000193) & 0xffffffff;
    }
    final cacheId = 'sel-${cacheHash.toRadixString(16).padLeft(8, '0')}';

    // 309: direct mode must not background-test nodes. The urltest
    // group tests once at PostStart and on interface updates even
    // if never dialed, so in direct mode auto points at direct
    // (testing direct once, then a 24h interval) instead of the
    // nodes. The disconnected latency probe is exempt: there the
    // user explicitly asked to test nodes.
    final directModeNoNodeTest =
        mode == RouteMode.direct && inbound != InboundKind.latencyProbe;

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
        // 309: remember IP -> domain from hijacked DNS answers so
        // connections to real IPs (direct/CN/group-direct answers,
        // no SNI, UDP) still match domain classification instead
        // of falling through to the final selector.
        'reverse_mapping': inbound != InboundKind.latencyProbe,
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
          'outbounds': directModeNoNodeTest ? ['direct'] : names,
          'url': 'https://www.gstatic.com/generate_204',
          // 309: 10m made auto-switching react up to ten minutes
          // late to a degraded node. 3m (sing-box default) with
          // 50ms tolerance reacts in minutes without flapping
          // between near-equal nodes; switching still does not
          // interrupt existing connections, so downloads survive
          // a switch. Direct mode: effectively never (see above).
          'interval': directModeNoNodeTest ? '24h' : '3m',
          'idle_timeout': directModeNoNodeTest ? '24h' : '30m',
          'tolerance': 50,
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
          'cache_id': cacheId,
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
    void Function(String nodeName, String warning)? onNodeWarning,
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
      onNodeWarning: onNodeWarning,
      probeAuth: probeAuth,
    ),
  );
}
