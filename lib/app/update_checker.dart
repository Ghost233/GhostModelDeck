import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:pub_semver/pub_semver.dart';

import '../platform/github_release_http.dart';

/// 更新检查结果（Q8A 三态 + 失败）。
///
/// 所有错误都映射为 [UpdateCheckFailure]，本模块不向外抛异常。
sealed class UpdateCheckResult {
  const UpdateCheckResult();
}

/// 仓库尚未发布任何正式版（GitHub 返回 404）。
final class UpdateNoReleaseYet extends UpdateCheckResult {
  const UpdateNoReleaseYet();
}

/// 最新发布版本不高于当前版本。
final class UpdateUpToDate extends UpdateCheckResult {
  const UpdateUpToDate({
    required this.currentVersion,
    required this.latestVersion,
  });

  final String currentVersion;
  final String latestVersion;
}

/// 存在更高版本的正式发布。
final class UpdateAvailable extends UpdateCheckResult {
  const UpdateAvailable({
    required this.version,
    required this.downloadUrl,
    required this.sizeBytes,
    required this.sha256,
  });

  /// 规范化后的 semver 文本（不含 v 前缀）。
  final String version;
  final Uri downloadUrl;

  /// DMG 字节数；优先取 manifest，其次 GitHub asset 元数据，可能为空。
  final int? sizeBytes;

  /// 64 位小写十六进制 sha256；manifest 与 sidecar 都缺失时为 null，
  /// 此时 UI 必须禁止下载（无法校验完整性）。
  final String? sha256;
}

/// 检查失败（网络、HTTP 错误、数据格式错误等）。
final class UpdateCheckFailure extends UpdateCheckResult {
  const UpdateCheckFailure(this.reason, [this.cause]);

  final String reason;
  final Object? cause;
}

/// GhostModelDeck 软件更新查询服务（匿名 GitHub REST，无令牌）。
///
/// 纯 Dart、无 UI 依赖，供设置页与 #28 的 SDK 桥复用。
/// 流程：`releases/latest` → 比较 tag 与当前版本 → 取 DMG 的
/// sha256/size（优先 manifest.json，缺失时回退 `<dmg>.sha256` 或
/// SHA256SUMS sidecar）。
class UpdateChecker {
  UpdateChecker({
    required this.currentVersion,
    this.owner = 'Ghost233',
    this.repo = 'GhostModelDeck',
    Uri? baseUri,
    HttpClient Function()? clientFactory,
    GithubReleaseHttpClient? httpClient,
    this.timeout = const Duration(seconds: 15),
  }) : baseUri = baseUri ?? Uri.https('api.github.com', ''),
       _http =
           httpClient ??
           GithubReleaseHttpClient(
             clientFactory: clientFactory,
             connectTimeout: timeout,
             readTimeout: timeout,
           );

  /// 当前版本（来自 package_info_plus 的 Info.plist，非硬编码）。
  final String currentVersion;
  final String owner;
  final String repo;
  final Uri baseUri;
  final Duration timeout;
  final GithubReleaseHttpClient _http;

  static const String manifestAssetName = 'manifest.json';
  static const String checksumSumsAssetName = 'SHA256SUMS';

  Future<UpdateCheckResult> check() async {
    try {
      final release = await _http.get(
        _endpoint('/repos/$owner/$repo/releases/latest'),
        accept: 'application/vnd.github+json',
        userAgent: 'GhostModelDeck/$currentVersion',
      );
      if (release.statusCode == HttpStatus.notFound) {
        return const UpdateNoReleaseYet();
      }
      if (release.rateLimited) {
        return UpdateCheckFailure(
          GithubReleaseHttpClient.rateLimitMessage(
            release.statusCode,
            release.retryAfterSeconds,
          ),
        );
      }
      if (release.statusCode != HttpStatus.ok) {
        return UpdateCheckFailure('GitHub 请求失败（HTTP ${release.statusCode}）');
      }
      final releaseJson = jsonDecode(release.bodyText);
      if (releaseJson is! Map<String, Object?>) {
        return const UpdateCheckFailure('发布信息格式无效');
      }
      final tag = releaseJson['tag_name'];
      if (tag is! String) {
        return const UpdateCheckFailure('发布信息缺少 tag_name');
      }
      final latest = _parseVersion(tag);
      if (latest == null) {
        return UpdateCheckFailure('无法解析最新版本号：$tag');
      }
      final current = _parseVersion(currentVersion);
      if (current == null) {
        return UpdateCheckFailure('无法解析当前版本号：$currentVersion');
      }
      // SemVer §10：比较时忽略构建元数据，否则 0.1.0+2 会被误判为更新。
      if (_withoutBuild(latest) <= _withoutBuild(current)) {
        return UpdateUpToDate(
          currentVersion: currentVersion,
          latestVersion: latest.toString(),
        );
      }
      final assets = _parseAssets(releaseJson['assets']);
      final dmg = _findDmgAsset(assets);
      if (dmg == null) {
        return const UpdateCheckFailure('最新发布中找不到 DMG 安装包');
      }
      if (!_isAllowedAssetUri(dmg.downloadUrl)) {
        return const UpdateCheckFailure('安装包下载地址必须使用 HTTPS');
      }
      final integrity = await _resolveIntegrity(assets, dmg);
      return UpdateAvailable(
        version: latest.toString(),
        downloadUrl: dmg.downloadUrl,
        sizeBytes: integrity.size ?? dmg.size,
        sha256: integrity.sha256,
      );
    } on _InvalidManifestException {
      return const UpdateCheckFailure('manifest.json 格式无效');
    } on _InvalidChecksumException catch (e) {
      return UpdateCheckFailure(e.message);
    } on TimeoutException catch (e) {
      return UpdateCheckFailure('请求超时', e);
    } on SocketException catch (e) {
      return UpdateCheckFailure('网络连接失败', e);
    } on HttpException catch (e) {
      return UpdateCheckFailure('网络请求失败', e);
    } on FormatException catch (e) {
      return UpdateCheckFailure('返回内容不是有效 JSON', e);
    } catch (e) {
      return UpdateCheckFailure('检查更新失败', e);
    }
  }

  bool _isAllowedAssetUri(Uri uri) =>
      uri.scheme == 'https' ||
      (uri.scheme == 'http' &&
          GithubReleaseHttpClient.isLoopbackHost(uri.host) &&
          baseUri.scheme == 'http' &&
          GithubReleaseHttpClient.isLoopbackHost(baseUri.host));

  Uri _endpoint(String path) {
    final base = baseUri.path.endsWith('/')
        ? baseUri.path.substring(0, baseUri.path.length - 1)
        : baseUri.path;
    return baseUri.replace(path: '$base$path');
  }

  /// DMG 的 sha256/size：优先 manifest.json；manifest 缺失或取不到时
  /// 回退 `<dmg>.sha256` / SHA256SUMS sidecar（MacLauncher 先例）。
  /// sidecar 也拿不到时不视为检查失败，仅 sha256 留空交由 UI 禁止下载。
  Future<({String? sha256, int? size})> _resolveIntegrity(
    List<_ReleaseAsset> assets,
    _ReleaseAsset dmg,
  ) async {
    final manifest = _findAsset(assets, manifestAssetName);
    if (manifest != null && _isAllowedAssetUri(manifest.downloadUrl)) {
      GithubReleaseResponse? response;
      try {
        response = await _http.get(
          manifest.downloadUrl,
          accept: 'application/json',
          userAgent: 'GhostModelDeck/$currentVersion',
        );
      } on IOException {
        response = null;
      } on TimeoutException {
        response = null;
      } on FormatException {
        response = null;
      }
      if (response != null && response.statusCode == HttpStatus.ok) {
        final parsed = _parseManifest(response.bodyText, dmg.name);
        if (parsed != null) return parsed;
      }
    }
    final sidecar =
        _findAsset(assets, '${dmg.name}.sha256') ??
        _findAsset(assets, checksumSumsAssetName);
    if (sidecar != null && _isAllowedAssetUri(sidecar.downloadUrl)) {
      GithubReleaseResponse? response;
      try {
        response = await _http.get(
          sidecar.downloadUrl,
          accept: 'text/plain',
          userAgent: 'GhostModelDeck/$currentVersion',
        );
      } on IOException {
        response = null;
      } on TimeoutException {
        response = null;
      } on FormatException {
        response = null;
      }
      if (response != null && response.statusCode == HttpStatus.ok) {
        final isSums = sidecar.name == checksumSumsAssetName;
        final sha256 = _extractSha256(
          response.bodyText,
          dmg.name,
          isSumsFile: isSums,
        );
        if (isSums && sha256 == null) {
          throw _InvalidChecksumException('SHA256SUMS 中缺少 ${dmg.name} 的校验摘要');
        }
        if (sha256 != null) return (sha256: sha256, size: null);
      }
    }
    return (sha256: null, size: null);
  }

  /// 解析 manifest.json 并返回 DMG 条目；manifest 不含该 DMG 时返回
  /// null（走 sidecar），格式错误抛 [_InvalidManifestException]。
  static ({String? sha256, int? size})? _parseManifest(
    String body,
    String dmgName,
  ) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      throw const _InvalidManifestException();
    }
    if (decoded is! Map<String, Object?>) {
      throw const _InvalidManifestException();
    }
    final rawAssets = decoded['assets'];
    if (rawAssets is! List) throw const _InvalidManifestException();
    for (final raw in rawAssets) {
      if (raw is! Map<String, Object?>) {
        throw const _InvalidManifestException();
      }
      if (raw['name'] != dmgName) continue;
      final sha256 = raw['sha256'];
      final size = raw['size'];
      return (
        sha256: sha256 is String && _isHexDigest(sha256)
            ? sha256.toLowerCase()
            : null,
        size: size is int ? size : null,
      );
    }
    return null;
  }

  /// 从 sidecar 文本提取摘要：严格匹配目标 DMG 文件名，或当为单列 `<dmg>.sha256`
  /// 时接受仅含单个 64 位十六进制摘要的文本；`SHA256SUMS` 缺失目标文件时不误配其他摘要。
  static String? _extractSha256(
    String text,
    String dmgName, {
    bool isSumsFile = false,
  }) {
    final linePattern = RegExp(r'^\s*([0-9a-fA-F]{64})\s+\*?(.+?)\s*$');
    for (final line in const LineSplitter().convert(text)) {
      final match = linePattern.firstMatch(line);
      if (match == null) continue;
      final file = match.group(2)!;
      if (file == dmgName || file == './$dmgName') {
        return match.group(1)!.toLowerCase();
      }
    }
    if (!isSumsFile) {
      final bare = RegExp(r'^\s*([0-9a-fA-F]{64})\s*$').firstMatch(text);
      if (bare != null) return bare.group(1)!.toLowerCase();
    }
    return null;
  }

  static bool _isHexDigest(String text) =>
      RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(text);

  static Version? _parseVersion(String raw) {
    var text = raw.trim();
    if (text.startsWith('v') || text.startsWith('V')) {
      text = text.substring(1);
    }
    try {
      return Version.parse(text);
    } on FormatException {
      return null;
    }
  }

  static Version _withoutBuild(Version version) {
    final pre = version.preRelease;
    return Version(
      version.major,
      version.minor,
      version.patch,
      pre: pre.isEmpty ? null : pre.join('.'),
    );
  }

  static List<_ReleaseAsset> _parseAssets(Object? raw) {
    if (raw is! List) return const [];
    final assets = <_ReleaseAsset>[];
    for (final item in raw) {
      if (item is! Map<String, Object?>) continue;
      final name = item['name'];
      final url = item['browser_download_url'];
      final state = item['state'];
      if (state != null && state != 'uploaded') continue;
      if (name is! String || url is! String) continue;
      final uri = Uri.tryParse(url);
      if (uri == null) continue;
      final size = item['size'];
      assets.add(
        _ReleaseAsset(
          name: name,
          downloadUrl: uri,
          size: size is int ? size : null,
        ),
      );
    }
    return assets;
  }

  static _ReleaseAsset? _findAsset(List<_ReleaseAsset> assets, String name) {
    for (final asset in assets) {
      if (asset.name == name) return asset;
    }
    return null;
  }

  static _ReleaseAsset? _findDmgAsset(List<_ReleaseAsset> assets) {
    for (final asset in assets) {
      if (asset.name.endsWith('.dmg')) return asset;
    }
    return null;
  }
}

class _ReleaseAsset {
  const _ReleaseAsset({
    required this.name,
    required this.downloadUrl,
    required this.size,
  });

  final String name;
  final Uri downloadUrl;
  final int? size;
}

class _InvalidManifestException implements Exception {
  const _InvalidManifestException();
}

class _InvalidChecksumException implements Exception {
  const _InvalidChecksumException(this.message);
  final String message;
}
