/// Data models mirroring the portal client API (see portal-3xui app.py
/// /api/client/*). Node credentials arrive at runtime from the portal;
/// nothing node-specific is compiled into the app.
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
        for (final e in ((j['params'] as Map?) ?? const {}).entries)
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
    up: (j['up'] as num?)?.toInt() ?? 0,
    down: (j['down'] as num?)?.toInt() ?? 0,
    used: (j['used'] as num?)?.toInt() ?? 0,
    total: (j['total'] as num?)?.toInt() ?? 0,
    expiryTimeMs: (j['expiry_time'] as num?)?.toInt() ?? 0,
    enable: j['enable'] == true,
    limitIp: (j['limit_ip'] as num?)?.toInt() ?? 0,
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
    type: (j['type'] ?? '') as String,
    level: (j['level'] ?? 'warn') as String,
    message: (j['message'] ?? '') as String,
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

  /// Lowest app version still allowed to run; '' = no forced update.
  final String minVersion;

  /// Plain-language "what's new" shown in the update dialog.
  final String releaseNotes;
  const ClientUpdate({
    required this.version,
    required this.downloadPath,
    this.sha256 = '',
    this.size = 0,
    this.minVersion = '',
    this.releaseNotes = '',
  });

  factory ClientUpdate.fromJson(Map<String, dynamic> j) => ClientUpdate(
    version: (j['version'] ?? '') as String,
    downloadPath: (j['download_path'] ?? '') as String,
    sha256: ((j['sha256'] ?? '') as String).toLowerCase(),
    size: (j['size'] as num?)?.toInt() ?? 0,
    minVersion: (j['min_version'] ?? '') as String,
    releaseNotes: (j['release_notes'] ?? '') as String,
  );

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

/// Server-delivered display config (/api/client/me client_config):
/// support contact, announcement and hint texts that can change
/// without shipping a new build. Every field has a built-in fallback
/// so older servers (or a missing block) still work.
/// Server-delivered routing domain suffix lists (/api/client/me
/// client_config.routing). Every domain is defensively sanitized so
/// malformed server data can never break sing-box config generation,
/// and [mandatoryDirectDomains] ('02yun.top') is always kept in
/// [directDomains] and never allowed in [proxyDomains].
class RoutingRules {
  static const List<String> mandatoryDirectDomains = ['02yun.top'];
  static const int maxDomainsPerList = 200;

  static final RegExp _domainRe = RegExp(
    r'^(?=.{1,253}$)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$',
  );
  static final RegExp _tldRe = RegExp(r'^(?:[a-z]{2,63}|xn--[a-z0-9-]{1,59})$');

  final List<String> directDomains;
  final List<String> proxyDomains;
  final int rulesVersion;

  const RoutingRules._({
    required this.directDomains,
    required this.proxyDomains,
    required this.rulesVersion,
  });

  factory RoutingRules.defaults() => const RoutingRules._(
    directDomains: mandatoryDirectDomains,
    proxyDomains: [],
    rulesVersion: 0,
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

  factory RoutingRules.sanitized({
    Iterable<dynamic> directDomains = const [],
    Iterable<dynamic> proxyDomains = const [],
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
    // delivered domains.
    if (rawDirect is! List || rawProxy is! List) {
      return null;
    }
    return RoutingRules.sanitized(
      directDomains: rawDirect,
      proxyDomains: rawProxy,
      rulesVersion: (rawVer as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
    'direct_domains': directDomains,
    'proxy_domains': proxyDomains,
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

  /// True when [incoming] represents a newer or modified server rule set.
  ///
  /// Versions are monotonic: a lower incoming version is stale (an
  /// out-of-order response) and never applied — a server rollback
  /// must bump the version. At equal version (including both 0,
  /// when the server does not version its lists) a domain change
  /// still applies.
  bool shouldApplyUpdate(RoutingRules incoming) {
    if (incoming.rulesVersion < rulesVersion) return false;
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
    final rawTips = (j['tips'] as Map?) ?? const {};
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
    final ann = (j['announcement'] as Map?) ?? const {};
    final usage = (j['usage'] as Map?) ?? const {};
    final latest = (j['latest_client'] as Map?) ?? const {};
    final android = (latest['android'] as Map?) ?? const {};
    final windows = (latest['windows'] as Map?) ?? const {};
    final user = (j['user'] as Map?) ?? const {};
    final rawWarnings = (j['warnings'] as List?) ?? const [];
    final warnings = rawWarnings
        .whereType<Map>()
        .map((w) => AccountWarning.fromJson(w.cast<String, dynamic>()))
        .where((w) => w.message.isNotEmpty)
        .toList();
    final clientConfig = ClientConfig.fromJson(
      ((j['client_config'] as Map?) ?? const {}).cast<String, dynamic>(),
    );
    return MeInfo(
      username: (user['username'] ?? '') as String,
      isAdmin: user['is_admin'] == true,
      siteName: (j['site_name'] ?? '02 云') as String,
      announcement: ((ann['text'] ?? '') as String).isNotEmpty
          ? (ann['text'] ?? '') as String
          : clientConfig.announcement,
      announcementUpdatedAt: (ann['updated_at'] as num?)?.toInt() ?? 0,
      traffic: TrafficInfo.fromJson(
        ((j['traffic'] as Map?) ?? const {}).cast<String, dynamic>(),
      ),
      warnings: warnings,
      usageToday: (usage['today'] as num?)?.toInt() ?? 0,
      usageYesterday: (usage['yesterday'] as num?)?.toInt() ?? 0,
      usageLast7: (usage['last7_total'] as num?)?.toInt() ?? 0,
      latestAndroidVersion: android['version'] as String?,
      latestWindowsVersion: windows['version'] as String?,
      latestAndroid: ClientUpdate.fromJson(android.cast<String, dynamic>()),
      latestWindows: ClientUpdate.fromJson(windows.cast<String, dynamic>()),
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
  List<int> parse(String v) => v
      .split(RegExp(r'[^0-9]+'))
      .where((e) => e.isNotEmpty)
      .map(int.parse)
      .toList();
  final pa = parse(a), pb = parse(b);
  for (var i = 0; i < pa.length || i < pb.length; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}
