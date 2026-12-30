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

  factory PortalNode.fromJson(Map<String, dynamic> j) => PortalNode(
    name: (j['name'] ?? '') as String,
    protocol: (j['protocol'] ?? '') as String,
    host: (j['host'] ?? '') as String,
    port: (j['port'] as num?)?.toInt() ?? 443,
    credential: (j['credential'] ?? '') as String,
    params: ((j['params'] as Map?) ?? const {}).map(
      (k, v) => MapEntry(k.toString(), v.toString()),
    ),
  );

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
class ClientConfig {
  final String supportQq;
  final String announcement;
  final String websiteUrl;
  final Map<String, String> tips;
  const ClientConfig({
    this.supportQq = '3309259623',
    this.announcement = '',
    this.websiteUrl = 'https://02yun.top',
    this.tips = const {},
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
