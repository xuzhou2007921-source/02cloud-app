// Data models mirroring the portal client API (see portal-3xui app.py
// /api/client/*). Node credentials arrive at runtime from the portal;
// nothing node-specific is compiled into the app.

// 308 tolerant parsing helpers: a field with the wrong type from
// the server must degrade to a default, never throw a TypeError
// that takes down the whole model (and startup with it).
String _str(Object? v, [String fallback = '']) => v is String ? v : fallback;
int _int(Object? v, [int fallback = 0]) => switch (v) {
  num n => n.toInt(),
  String s => int.tryParse(s.trim()) ?? fallback,
  _ => fallback,
};
Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.cast<String, dynamic>() : const {};
List<dynamic> _list(Object? v) => v is List ? v : const [];

class PortalNode {
  final String name;
  final String protocol; // hysteria2 | vless
  final String host;
  final int port;
  final String credential;
  final Map<String, String> params;

  const PortalNode({
    required this.name,
    required this.protocol,
    required this.host,
    required this.port,
    required this.credential,
    required this.params,
  });

  factory PortalNode.fromJson(Map<String, dynamic> j) {
    String str(Object? v) => v == null ? '' : v.toString();
    final rawPort = j['port'];
    return PortalNode(
      name: str(j['name']),
      protocol: str(j['protocol']),
      host: str(j['host']),
      port: rawPort is num
          ? rawPort.toInt()
          : int.tryParse(str(rawPort)) ?? 443,
      credential: str(j['credential']),
      // Null param values are dropped, never stringified: downstream
      // config generation treats any non-empty value as real, so a
      // delivered `"obfs": null` must not become the string "null".
      params: {
        for (final e in _map(j['params']).entries)
          if (e.value != null) e.key.toString(): e.value.toString(),
      },
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'protocol': protocol,
    'host': host,
    'port': port,
    'credential': credential,
    'params': params,
  };

  String get protocolLabel => protocol == 'hysteria2' ? 'Hysteria2' : 'VLESS';
}

class TrafficInfo {
  final int up;
  final int down;
  final int used;
  final int total; // 0 = unlimited
  final int expiryTimeMs; // 0 = never
  final bool enable;
  final int limitIp;

  const TrafficInfo({
    required this.up,
    required this.down,
    required this.used,
    required this.total,
    required this.expiryTimeMs,
    required this.enable,
    required this.limitIp,
  });

  factory TrafficInfo.fromJson(Map<String, dynamic> j) => TrafficInfo(
    up: _int(j['up']),
    down: _int(j['down']),
    used: _int(j['used']),
    total: _int(j['total']),
    expiryTimeMs: _int(j['expiry_time']),
    enable: j['enable'] == true,
    limitIp: _int(j['limit_ip']),
  );

  int get remaining => total <= 0 ? -1 : (total - used).clamp(0, total);
  double? get usedRatio => total <= 0 ? null : (used / total).clamp(0.0, 1.0);
  DateTime? get expiry => expiryTimeMs <= 0
      ? null
      : DateTime.fromMillisecondsSinceEpoch(expiryTimeMs);
  bool get isExpired {
    final e = expiry;
    return e != null && DateTime.now().isAfter(e);
  }

  int? get daysLeft {
    final e = expiry;
    if (e == null) return null;
    final diff = e.difference(DateTime.now());
    if (diff.isNegative) return 0;
    return diff.inDays;
  }
}

class AccountWarning {
  final String type;
  final String level; // warn | danger | critical
  final String message;

  const AccountWarning({
    required this.type,
    required this.level,
    required this.message,
  });

  factory AccountWarning.fromJson(Map<String, dynamic> j) => AccountWarning(
    type: _str(j['type']),
    level: _str(j['level'], 'warn'),
    message: _str(j['message']),
  );
}

/// One platform's latest official-client build, as reported by
/// /api/client/me (latest_client). [downloadPath] is a path on
/// 02yun.top only; [sha256]/[size] let the app verify the download
/// before installing. Older servers may omit sha256/size (empty/0) —
/// the app then refuses in-app install and points at the website.
class ClientUpdate {
  final String version;
  final String downloadPath;
  final String sha256;
  final int size;

  /// Build number of this release (the `+N` in pubspec), when the
  /// server reports it. Same-version re-releases bump only the
  /// build, so update detection compares it when [version] ties.
  /// Null on older servers that do not send `build_code` — detection
  /// then falls back to comparing [version] alone.
  final int? buildCode;

  /// Lowest app version still allowed to run; '' = no forced update.
  final String minVersion;

  /// Plain-language "what's new" shown in the update dialog.
  final String releaseNotes;
  const ClientUpdate({
    required this.version,
    required this.downloadPath,
    this.sha256 = '',
    this.size = 0,
    this.buildCode,
    this.minVersion = '',
    this.releaseNotes = '',
  });

  static int? _parseBuildCode(Object? raw) {
    final value = switch (raw) {
      num n => n.toInt(),
      String s => int.tryParse(s.trim()),
      _ => null,
    };
    return value != null && value > 0 ? value : null;
  }

  factory ClientUpdate.fromJson(Map<String, dynamic> j) => ClientUpdate(
    version: _str(j['version']),
    downloadPath: _str(j['download_path']),
    sha256: _str(j['sha256']).toLowerCase(),
    size: _int(j['size']),
    buildCode: _parseBuildCode(j['build_code']),
    minVersion: _str(j['min_version']),
    releaseNotes: _str(j['release_notes']),
  );

  /// True when this release is newer than the running app: a higher
  /// [version], or the same version with a higher build number.
  /// Without a server-reported [buildCode] only [version] counts,
  /// so an older server can never trigger a same-version prompt.
  bool isNewerThan(String currentVersion, int currentBuild) {
    final byVersion = compareVersions(version, currentVersion);
    if (byVersion != 0) return byVersion > 0;
    final code = buildCode;
    return code != null && code > currentBuild;
  }

  /// Identity used for the user's 暂不更新 choice. Includes the
  /// build so dismissing one same-version re-release does not
  /// silence the next one; plain version when no build is reported
  /// (matching what older app versions stored).
  String get dismissKey => buildCode == null ? version : '$version+$buildCode';

  /// True when [current] is below the server-set minimum version and
  /// the user must update before continuing.
  bool isForcedFor(String current) =>
      minVersion.isNotEmpty && compareVersions(current, minVersion) < 0;

  bool get canInstallInApp =>
      version.isNotEmpty &&
      downloadPath.startsWith('/downloads/') &&
      !downloadPath.contains('..') &&
      sha256.length == 64;
}

/// One strategy group （策略组）: a named category of sites (domain
/// suffixes and/or IP ranges) the user can point at 自动测速， a
/// specific node, or 直连， independently of other categories.
///
/// Delivered by the server in client_config.routing.groups; when the
/// server does not deliver groups (older server, parse failure) the
/// built-in [RoutingRules.builtinGroups] apply instead, so the
/// feature works either way and the UI renders whatever list is in
/// effect — group names are never hard-coded in the UI.
///
/// [defaultSelection] is what the group uses until the user picks
/// something: 'auto' （自动测速） or 'direct' （直连）. A user selection
/// is 'auto', 'direct', or a node name.
class StrategyGroup {
  /// The catch-all group: everything not classified elsewhere.
  /// Its sing-box selector keeps the historical tag 'proxy' (see
  /// SingBoxConfig.selectorTag) so health checks, latency probing
  /// and the existing node picker keep working unchanged; every
  /// other group's selector tag is its [name].
  static const String defaultGroupName = '默认分流';
  static const String autoSelection = 'auto';
  static const String directSelection = 'direct';

  final String name;
  final String defaultSelection;
  final List<String> domains;
  final List<String> cidrs;

  const StrategyGroup({
    required this.name,
    required this.defaultSelection,
    this.domains = const [],
    this.cidrs = const [],
  });

  bool get isDefaultGroup => name == defaultGroupName;

  /// sing-box outbound tag of this group's selector.
  String get tag => isDefaultGroup ? 'proxy' : name;

  Map<String, dynamic> toJson() => {
    'name': name,
    'default': defaultSelection,
    'domains': domains,
    'cidrs': cidrs,
  };

  /// Content equality for change detection. Domain/CIDR order
  /// inside a group does not affect routing, so it is ignored;
  /// group order in the list does matter (first matching group
  /// wins) and is compared by the caller.
  bool sameAs(StrategyGroup other) {
    bool sameSet(List<String> a, List<String> b) =>
        a.length == b.length && a.toSet().containsAll(b);
    return name == other.name &&
        defaultSelection == other.defaultSelection &&
        sameSet(domains, other.domains) &&
        sameSet(cidrs, other.cidrs);
  }
}

/// Server-delivered routing config (/api/client/me
/// client_config.routing): manual direct/proxy domain suffix lists
/// plus strategy [groups]. Every domain/CIDR is defensively
/// sanitized so malformed server data can never break sing-box
/// config generation, [mandatoryDirectDomains] ('02yun.top') is
/// always kept in [directDomains] and never allowed in
/// [proxyDomains] or any group, and a malformed group is dropped
/// on its own without taking the rest down.
class RoutingRules {
  static const List<String> mandatoryDirectDomains = ['02yun.top'];
  // Group limits mirror the website validator
  // (validate_routing_groups: 20 groups, 500 domains, 500 CIDRs,
  // 64-char names) so a list the website accepts is never silently
  // truncated here. Reserved names stay dropped client-side even
  // though the website does not check them yet: 'proxy'/'direct'/
  // 'auto'/'block' would collide with sing-box outbound tags.
  static const int maxDomainsPerList = 200;
  static const int maxGroups = 20;
  static const int maxDomainsPerGroup = 500;
  static const int maxCidrsPerGroup = 500;

  /// Selector/outbound tags a group name must never collide with.
  static const Set<String> _reservedGroupNames = {
    'auto',
    'direct',
    'block',
    'proxy',
  };

  /// Built-in groups used when the server delivers none. Order is
  /// classification priority: 人工智能 before 谷歌服务 so overlapping
  /// suffixes (gemini.google.com) land in 人工智能. 大陆抖音 and
  /// 苹果服务 default to 直连， the rest to 自动测速.
  static const List<StrategyGroup> builtinGroups = [
    StrategyGroup(
      name: StrategyGroup.defaultGroupName,
      defaultSelection: StrategyGroup.autoSelection,
    ),
    StrategyGroup(
      name: '人工智能',
      defaultSelection: StrategyGroup.autoSelection,
      domains: [
        'openai.com',
        'chatgpt.com',
        'oaistatic.com',
        'oaiusercontent.com',
        'claude.ai',
        'anthropic.com',
        'gemini.google.com',
        'perplexity.ai',
        'x.ai',
        'grok.com',
        'huggingface.co',
        'replicate.com',
        'midjourney.com',
        'stability.ai',
        'character.ai',
        'poe.com',
        'cursor.com',
        'copilot.microsoft.com',
      ],
    ),
    StrategyGroup(
      name: '谷歌服务',
      defaultSelection: StrategyGroup.autoSelection,
      domains: [
        'google.com',
        'googleapis.com',
        'gstatic.com',
        'googleusercontent.com',
        'youtube.com',
        'youtu.be',
        'ytimg.com',
        'googlevideo.com',
        'gmail.com',
        'googlemail.com',
        'ggpht.com',
        'google-analytics.com',
        'googletagmanager.com',
        'android.com',
      ],
    ),
    StrategyGroup(
      name: '电报消息',
      defaultSelection: StrategyGroup.autoSelection,
      domains: [
        'telegram.org',
        't.me',
        'telegram.me',
        'telegra.ph',
        'telegram.dog',
        'tdesktop.com',
      ],
      // Telegram's published IP ranges: the apps connect to these
      // directly, often without a domain to classify by.
      cidrs: [
        '91.108.4.0/22',
        '91.108.8.0/22',
        '91.108.12.0/22',
        '91.108.16.0/22',
        '91.108.20.0/22',
        '91.108.56.0/22',
        '91.108.58.0/23',
        '149.154.160.0/20',
        '185.76.151.0/24',
        '2001:67c:4e8:0:0:0:0:0/48',
        '2001:b28:f23c:0:0:0:0:0/47',
        '2001:b28:f23d:0:0:0:0:0/48',
        '2001:b28:f23e:0:0:0:0:0/47',
        '2001:b28:f23f:0:0:0:0:0/48',
      ],
    ),
    StrategyGroup(
      name: '海外抖音',
      defaultSelection: StrategyGroup.autoSelection,
      domains: [
        'tiktok.com',
        'tiktokv.com',
        'tiktokcdn.com',
        'tiktokcdn-us.com',
        'musical.ly',
        'muscdn.com',
        'byteoversea.com',
        'ibytedtos.com',
        'ibyteimg.com',
        'capcut.com',
      ],
    ),
    StrategyGroup(
      name: '大陆抖音',
      defaultSelection: StrategyGroup.directSelection,
      domains: [
        'douyin.com',
        'douyinpic.com',
        'douyinvod.com',
        'douyinstatic.com',
        'douyincdn.com',
        'douyinpay.com',
        'iesdouyin.com',
        'amemv.com',
        'snssdk.com',
        // 309: 抖音 App 实际用的字节系域名（图片/视频 CDN、接口、
        // 今日头条/西瓜/火山同系），只列 douyin.* 时 App 流量会漏到
        // 默认分流走节点，国内 CDN 就近解析也失效。
        'byteimg.com',
        'pstatp.com',
        'bytedance.com',
        'bytedanceapi.com',
        'bytecdn.cn',
        'zjcdn.com',
        'toutiao.com',
        'ixigua.com',
        'huoshan.com',
      ],
    ),
    StrategyGroup(
      name: '苹果服务',
      defaultSelection: StrategyGroup.directSelection,
      domains: [
        'apple.com',
        'icloud.com',
        'icloud-content.com',
        'apple-cloudkit.com',
        'mzstatic.com',
        'apple-dns.net',
        'itunes.com',
        'aaplimg.com',
        'cdn-apple.com',
      ],
    ),
  ];

  static final RegExp _domainRe = RegExp(
    r'^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$',
  );
  static final RegExp _tldRe = RegExp(r'^(?:[a-z]{2,63}|xn--[a-z0-9-]{1,59})$');

  final List<String> directDomains;
  final List<String> proxyDomains;
  final List<StrategyGroup> groups;
  final int rulesVersion;

  const RoutingRules._({
    required this.directDomains,
    required this.proxyDomains,
    required this.groups,
    required this.rulesVersion,
  });

  factory RoutingRules.defaults() => const RoutingRules._(
    directDomains: mandatoryDirectDomains,
    proxyDomains: [],
    groups: builtinGroups,
    rulesVersion: 0,
  );

  StrategyGroup get defaultGroup => groups.firstWhere(
    (g) => g.isDefaultGroup,
    orElse: () => builtinGroups.first,
  );

  static bool isValidDomain(String raw) {
    final d = raw.trim().toLowerCase();
    if (d.isEmpty || d.length > 253) return false;
    if (d.contains('://') ||
        d.contains('/') ||
        d.contains(':') ||
        d.contains('*') ||
        d.contains(' ')) {
      return false;
    }
    if (!_domainRe.hasMatch(d)) return false;
    final tld = d.split('.').last;
    return _tldRe.hasMatch(tld);
  }

  static List<String> _sanitizeList(
    Iterable<dynamic> raw, {
    int max = maxDomainsPerList,
  }) {
    final seen = <String>{};
    final out = <String>[];
    for (final item in raw) {
      if (item is! String) continue;
      final d = item.trim().toLowerCase();
      if (!isValidDomain(d)) continue;
      if (seen.add(d)) {
        out.add(d);
        if (out.length >= max) break;
      }
    }
    return out;
  }

  /// Validate one CIDR and return it normalized to its network
  /// address (host bits masked off), or null when malformed.
  /// Accepts IPv4 and IPv6 prefixes; a bare address without `/N`
  /// is not a range and is rejected.
  static String? normalizeCidr(String raw) {
    final s = raw.trim().toLowerCase();
    final slash = s.lastIndexOf('/');
    if (slash <= 0 || slash == s.length - 1) return null;
    final addr = s.substring(0, slash);
    final prefixText = s.substring(slash + 1);
    if (!RegExp(r'^[0-9]+$').hasMatch(prefixText)) return null;
    final prefix = int.tryParse(prefixText);
    if (prefix == null) return null;
    if (!addr.contains(':')) {
      if (prefix > 32) return null;
      final octets = _parseIpv4(addr);
      if (octets == null) return null;
      var value = 0;
      for (final o in octets) {
        value = (value << 8) | o;
      }
      final masked = prefix == 0
          ? 0
          : value & (0xFFFFFFFF << (32 - prefix)) & 0xFFFFFFFF;
      final parts = [
        (masked >> 24) & 0xFF,
        (masked >> 16) & 0xFF,
        (masked >> 8) & 0xFF,
        masked & 0xFF,
      ];
      return '${parts.join('.')}/$prefix';
    }
    if (prefix > 128) return null;
    final groups = _parseIpv6(addr);
    if (groups == null) return null;
    var value = BigInt.zero;
    for (final g in groups) {
      value = (value << 16) | BigInt.from(g);
    }
    final hostBits = 128 - prefix;
    final masked = hostBits == 0 ? value : (value >> hostBits) << hostBits;
    final parts = [
      for (var i = 7; i >= 0; i--)
        ((masked >> (16 * i)) & BigInt.from(0xFFFF)).toInt(),
    ];
    return '${parts.map((g) => g.toRadixString(16)).join(':')}/$prefix';
  }

  static bool isValidCidr(String raw) => normalizeCidr(raw) != null;

  static List<int>? _parseIpv4(String s) {
    final pieces = s.split('.');
    if (pieces.length != 4) return null;
    final out = <int>[];
    for (final piece in pieces) {
      // No leading zeros: sing-box (Go netip) rejects them, so a
      // range written that way could never be used as delivered.
      if (!RegExp(r'^(0|[1-9][0-9]*)$').hasMatch(piece)) return null;
      final value = int.tryParse(piece);
      if (value == null || value > 255) return null;
      out.add(value);
    }
    return out;
  }

  /// Parse an IPv6 literal into its 8 groups, or null when
  /// malformed. Handles `::` compression and an embedded IPv4 tail.
  static List<int>? _parseIpv6(String s) {
    if (s.contains('%') || s.contains('[') || s.contains(']')) return null;
    final halves = s.split('::');
    if (halves.length > 2) return null;
    List<int>? side(String part) {
      if (part.isEmpty) return const [];
      final pieces = part.split(':');
      final out = <int>[];
      for (var i = 0; i < pieces.length; i++) {
        final piece = pieces[i];
        if (piece.contains('.')) {
          if (i != pieces.length - 1) return null;
          final octets = _parseIpv4(piece);
          if (octets == null) return null;
          out.add((octets[0] << 8) | octets[1]);
          out.add((octets[2] << 8) | octets[3]);
        } else {
          if (piece.isEmpty ||
              piece.length > 4 ||
              !RegExp(r'^[0-9a-f]+$').hasMatch(piece)) {
            return null;
          }
          out.add(int.parse(piece, radix: 16));
        }
      }
      return out;
    }

    final head = side(halves[0]);
    if (head == null) return null;
    if (halves.length == 1) return head.length == 8 ? head : null;
    final tail = side(halves[1]);
    if (tail == null) return null;
    // '::' must stand for at least one all-zero group.
    if (head.length + tail.length >= 8) return null;
    return [
      ...head,
      ...List<int>.filled(8 - head.length - tail.length, 0),
      ...tail,
    ];
  }

  static List<String> _sanitizeCidrs(Iterable<dynamic> raw) {
    final seen = <String>{};
    final out = <String>[];
    for (final item in raw) {
      if (item is! String) continue;
      final cidr = normalizeCidr(item);
      if (cidr == null) continue;
      if (seen.add(cidr)) {
        out.add(cidr);
        if (out.length >= maxCidrsPerGroup) break;
      }
    }
    return out;
  }

  /// Validate delivered groups one by one: a bad group (empty or
  /// duplicate or reserved name, a default that is not auto/direct,
  /// nothing left to classify after filtering) is dropped on its
  /// own; the rest still apply. No usable groups at all — missing,
  /// not a list, or every group bad — falls back to [builtinGroups].
  /// The catch-all 默认分流 group is always present (inserted when
  /// the server omits it) and never carries domains/CIDRs.
  static List<StrategyGroup> _sanitizeGroups(List<StrategyGroup>? raw) {
    if (raw == null || raw.isEmpty) return builtinGroups;
    final seen = <String>{};
    final out = <StrategyGroup>[];
    for (final group in raw) {
      final name = group.name.trim();
      if (name.isEmpty || name.length > 64) continue;
      if (name.contains(RegExp(r'[\x00-\x1f\x7f]'))) continue;
      if (_reservedGroupNames.contains(name)) continue;
      if (seen.contains(name)) continue;
      final fallback = group.defaultSelection.trim().toLowerCase();
      if (fallback != StrategyGroup.autoSelection &&
          fallback != StrategyGroup.directSelection) {
        continue;
      }
      if (name == StrategyGroup.defaultGroupName) {
        seen.add(name);
        out.add(StrategyGroup(name: name, defaultSelection: fallback));
        continue;
      }
      final domains = _sanitizeList(
        group.domains,
        max: maxDomainsPerGroup,
      ).where((d) => !mandatoryDirectDomains.contains(d)).toList();
      final cidrs = _sanitizeCidrs(group.cidrs);
      if (domains.isEmpty && cidrs.isEmpty) continue;
      seen.add(name);
      out.add(
        StrategyGroup(
          name: name,
          defaultSelection: fallback,
          domains: List<String>.unmodifiable(domains),
          cidrs: List<String>.unmodifiable(cidrs),
        ),
      );
      if (out.length >= maxGroups) break;
    }
    if (out.isEmpty) return builtinGroups;
    if (!out.any((g) => g.isDefaultGroup)) {
      out.insert(0, builtinGroups.first);
    }
    return List<StrategyGroup>.unmodifiable(out);
  }

  /// Parse the raw `groups` value from the server. Returns null
  /// when it is not a list at all; entries that are not objects or
  /// whose fields have the wrong shape are skipped here and any
  /// remaining problems are filtered by [_sanitizeGroups].
  static List<StrategyGroup>? _parseGroups(Object? raw) {
    if (raw is! List) return null;
    final out = <StrategyGroup>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final j = entry.cast<String, dynamic>();
      final name = j['name'];
      final fallback = j['default'];
      final domains = j['domains'];
      final cidrs = j['cidrs'];
      if (name is! String || fallback is! String) continue;
      if (domains != null && domains is! List) continue;
      if (cidrs != null && cidrs is! List) continue;
      List<String> strings(Object? value) => [
        for (final e in _list(value))
          if (e is String) e,
      ];
      out.add(
        StrategyGroup(
          name: name,
          defaultSelection: fallback,
          domains: strings(domains),
          cidrs: strings(cidrs),
        ),
      );
    }
    return out;
  }

  factory RoutingRules.sanitized({
    Iterable<dynamic> directDomains = const [],
    Iterable<dynamic> proxyDomains = const [],
    List<StrategyGroup>? groups,
    int rulesVersion = 0,
  }) {
    final direct = _sanitizeList(directDomains);
    for (final must in mandatoryDirectDomains.reversed) {
      if (!direct.contains(must)) {
        direct.insert(0, must);
      }
    }
    final cappedDirect = direct.length > maxDomainsPerList
        ? direct.sublist(0, maxDomainsPerList)
        : direct;
    final directSet = cappedDirect.toSet();
    final proxy = _sanitizeList(proxyDomains)
        .where((d) => !directSet.contains(d))
        .toList(growable: false);

    return RoutingRules._(
      directDomains: List<String>.unmodifiable(cappedDirect),
      proxyDomains: List<String>.unmodifiable(proxy),
      groups: _sanitizeGroups(groups),
      rulesVersion: rulesVersion < 0 ? 0 : rulesVersion,
    );
  }

  static RoutingRules? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final j = raw.cast<String, dynamic>();
    final rawDirect = j['direct_domains'];
    final rawProxy = j['proxy_domains'];
    final rawVer = j['rules_version'];
    // Both lists must be present. A missing field means "not
    // delivered" (keep the cached rules), never "clear that list" —
    // otherwise a partial/older server response silently wipes the
    // delivered domains. Groups are the opposite: optional, and
    // absent/invalid simply means the built-in groups apply.
    if (rawDirect is! List || rawProxy is! List) {
      return null;
    }
    return RoutingRules.sanitized(
      directDomains: rawDirect,
      proxyDomains: rawProxy,
      groups: _parseGroups(j['groups']),
      rulesVersion: _int(rawVer),
    );
  }

  Map<String, dynamic> toJson() => {
    'direct_domains': directDomains,
    'proxy_domains': proxyDomains,
    'groups': [for (final g in groups) g.toJson()],
    'rules_version': rulesVersion,
  };

  bool sameDomainsAs(RoutingRules other) {
    // Order inside a domain_suffix list does not affect routing, so
    // a server-side reorder alone is not a change worth reconnecting
    // for.
    bool sameSet(List<String> a, List<String> b) =>
        a.length == b.length && a.toSet().containsAll(b);
    return sameSet(directDomains, other.directDomains) &&
        sameSet(proxyDomains, other.proxyDomains);
  }

  /// Group content equality, order included: group order is
  /// classification priority (人工智能 before 谷歌服务 for
  /// overlapping suffixes), so a reorder is a real change.
  bool sameGroupsAs(RoutingRules other) {
    if (groups.length != other.groups.length) return false;
    for (var i = 0; i < groups.length; i++) {
      if (!groups[i].sameAs(other.groups[i])) return false;
    }
    return true;
  }

  /// True when [incoming] represents a newer or modified server rule set.
  ///
  /// Monotonic-version guard first: a lower incoming version is
  /// stale (an out-of-order response) and nothing in it applies —
  /// groups included — or an old response would overwrite newer
  /// rules. A server rollback must bump the version.
  ///
  /// At equal version groups are judged by content: the server
  /// started delivering `groups` without bumping rules_version, so
  /// a same-version response that only adds or changes groups must
  /// still apply (and hot-reload a live tunnel). Equal version
  /// (including both 0) with a domain change also applies.
  bool shouldApplyUpdate(RoutingRules incoming) {
    // A lower version is always stale — groups included. Without
    // this first, an out-of-order old response whose groups differ
    // would overwrite newer rules (Grok v3.0.0 review).
    if (incoming.rulesVersion < rulesVersion) return false;
    if (!sameGroupsAs(incoming)) return true;
    if (incoming.rulesVersion > rulesVersion) return true;
    return !sameDomainsAs(incoming);
  }
}

class RoutingUpdateOutcome {
  final RoutingRules activeRules;
  final bool changed;
  final bool reconnected;
  final bool rolledBack;
  final String? notice;

  const RoutingUpdateOutcome({
    required this.activeRules,
    required this.changed,
    this.reconnected = false,
    this.rolledBack = false,
    this.notice,
  });
}

/// Applies an incoming [RoutingRules] update with local caching and
/// automatic rollback if reconnecting a live tunnel fails.
Future<RoutingUpdateOutcome> applyRoutingUpdate({
  required RoutingRules current,
  required RoutingRules? incoming,
  required bool isConnected,
  required Future<void> Function(RoutingRules rules) saveCache,
  required Future<void> Function(RoutingRules rules) reconnectWith,
  bool hasExistingCache = true,
}) async {
  if (incoming == null) {
    return RoutingUpdateOutcome(activeRules: current, changed: false);
  }
  if (!current.shouldApplyUpdate(incoming)) {
    if (!hasExistingCache) {
      await saveCache(incoming);
    }
    return RoutingUpdateOutcome(activeRules: current, changed: false);
  }
  await saveCache(incoming);
  if (!isConnected) {
    return RoutingUpdateOutcome(activeRules: incoming, changed: true);
  }
  try {
    await reconnectWith(incoming);
    return RoutingUpdateOutcome(
      activeRules: incoming,
      changed: true,
      reconnected: true,
      notice: '分流规则已更新到 v${incoming.rulesVersion} 并生效',
    );
  } catch (_) {
    await saveCache(current);
    try {
      await reconnectWith(current);
    } catch (_) {}
    return RoutingUpdateOutcome(
      activeRules: current,
      changed: false,
      rolledBack: true,
      notice: '新分流规则应用失败，已自动恢复旧规则',
    );
  }
}

class ClientConfig {
  final String supportQq;
  final String announcement;
  final String websiteUrl;
  final Map<String, String> tips;
  final RoutingRules? routing;
  const ClientConfig({
    this.supportQq = '3309259623',
    this.announcement = '',
    this.websiteUrl = 'https://02yun.top',
    this.tips = const {},
    this.routing,
  });

  factory ClientConfig.fromJson(Map<String, dynamic> j) {
    final rawTips = _map(j['tips']);
    String pick(String key, String fallback) {
      final v = j[key];
      return v is String && v.isNotEmpty ? v : fallback;
    }

    return ClientConfig(
      supportQq: pick('support_qq', '3309259623'),
      announcement: pick('announcement', ''),
      websiteUrl: pick('website_url', 'https://02yun.top'),
      tips: {
        for (final e in rawTips.entries)
          if (e.value is String) e.key.toString(): e.value as String,
      },
      routing: RoutingRules.tryFromJson(j['routing']),
    );
  }

  String get contactHint => tips['contact_hint'] ?? '遇到问题可联系管理员 QQ：$supportQq';
  String get updateFallbackHint =>
      tips['update_fallback_hint'] ?? '如自动更新失败，请打开 02yun.top 登录后手动下载最新安装包';
}

class MeInfo {
  final String username;
  final bool isAdmin;
  final String siteName;
  final String announcement;
  final int announcementUpdatedAt;
  final TrafficInfo traffic;
  final int usageToday;
  final int usageYesterday;
  final int usageLast7;
  final List<AccountWarning> warnings;
  final String? latestAndroidVersion;
  final String? latestWindowsVersion;
  final ClientUpdate? latestAndroid;
  final ClientUpdate? latestWindows;
  final ClientConfig clientConfig;

  const MeInfo({
    required this.username,
    required this.isAdmin,
    required this.siteName,
    required this.announcement,
    required this.announcementUpdatedAt,
    required this.traffic,
    this.warnings = const [],
    required this.usageToday,
    required this.usageYesterday,
    required this.usageLast7,
    required this.latestAndroidVersion,
    this.latestWindowsVersion,
    this.latestAndroid,
    this.latestWindows,
    this.clientConfig = const ClientConfig(),
  });

  ClientUpdate? updateFor({required bool isWindows}) =>
      isWindows ? latestWindows : latestAndroid;

  String? latestVersion({required bool isWindows}) =>
      isWindows ? latestWindowsVersion : latestAndroidVersion;

  factory MeInfo.fromJson(Map<String, dynamic> j) {
    final ann = _map(j['announcement']);
    final usage = _map(j['usage']);
    final latest = _map(j['latest_client']);
    final android = _map(latest['android']);
    final windows = _map(latest['windows']);
    final user = _map(j['user']);
    final warnings = _list(j['warnings'])
        .whereType<Map>()
        .map((w) => AccountWarning.fromJson(w.cast<String, dynamic>()))
        .where((w) => w.message.isNotEmpty)
        .toList();
    final clientConfig = ClientConfig.fromJson(_map(j['client_config']));
    final annText = _str(ann['text']);
    return MeInfo(
      username: _str(user['username']),
      isAdmin: user['is_admin'] == true,
      siteName: _str(j['site_name'], '02 云'),
      announcement: annText.isNotEmpty ? annText : clientConfig.announcement,
      announcementUpdatedAt: _int(ann['updated_at']),
      traffic: TrafficInfo.fromJson(_map(j['traffic'])),
      warnings: warnings,
      usageToday: _int(usage['today']),
      usageYesterday: _int(usage['yesterday']),
      usageLast7: _int(usage['last7_total']),
      latestAndroidVersion: android['version'] is String
          ? android['version'] as String
          : null,
      latestWindowsVersion: windows['version'] is String
          ? windows['version'] as String
          : null,
      latestAndroid: ClientUpdate.fromJson(android),
      latestWindows: ClientUpdate.fromJson(windows),
      clientConfig: clientConfig,
    );
  }
}

enum RouteMode { rule, global, direct }

extension RouteModeLabel on RouteMode {
  String get label => switch (this) {
    RouteMode.rule => '规则',
    RouteMode.global => '全局',
    RouteMode.direct => '直连',
  };
  String get key => name;
  static RouteMode fromKey(String? k) => RouteMode.values.firstWhere(
    (m) => m.name == k,
    orElse: () => RouteMode.rule,
  );
}

String fmtBytes(num n) {
  if (!n.isFinite || n < 0) return '0 B';
  var v = n.toDouble();
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  if (i == 0) return '${v.toInt()} B';
  return '${v.toStringAsFixed(v >= 100 ? 0 : 1)} ${units[i]}';
}

/// Compare dotted versions: negative if a is older, 0 if equal,
/// positive if a is newer.
int compareVersions(String a, String b) {
  // 308: compare numeric segments as digit strings (strip leading
  // zeros, then length, then lexicographic) so a huge segment
  // from a malformed server version cannot overflow int.parse.
  List<String> parse(String v) => v
      .split(RegExp(r'[^0-9]+'))
      .where((e) => e.isNotEmpty)
      .map((e) => e.replaceFirst(RegExp(r'^0+'), ''))
      .toList();
  final pa = parse(a), pb = parse(b);
  for (var i = 0; i < pa.length || i < pb.length; i++) {
    final x = i < pa.length ? pa[i] : '';
    final y = i < pb.length ? pb[i] : '';
    if (x.length != y.length) return x.length.compareTo(y.length);
    final c = x.compareTo(y);
    if (c != 0) return c;
  }
  return 0;
}
