import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'apk_delta.dart';
import 'app_update_platform_files.dart';

/// 一个受信更新源：固定 HTTPS Origin + 可选的固定连接地址。
///
/// [resolvedIp] 服务于「域名尚未备案 / 无法解析，但服务器 IP 已就绪」的过渡期：
/// 只有 TCP 的连接目标被改成该 IP，TLS 的 SNI 与证书主机名校验仍然针对 Origin
/// 的域名。因此 HTTPS 强制、证书校验、路径前缀校验全部保持有效，不会退化成
/// 跳过证书校验或退回明文 HTTP。
class AppUpdateOrigin {
  const AppUpdateOrigin(this.base);

  final String base;

  Uri get uri {
    final Uri value = Uri.parse(base);
    if (value.scheme != 'https' || value.host.isEmpty || value.hasQuery) {
      throw const AppUpdateException('更新源必须是固定的 HTTPS Origin。');
    }
    return value;
  }

  @override
  String toString() => base;

  @override
  bool operator ==(Object other) =>
      other is AppUpdateOrigin && other.base == base;

  @override
  int get hashCode => base.hashCode;
}

/// Plai 受信更新源的配置。发行构建可用 dart-define 指向专用 staging 域名，
/// 但运行时不会接受服务端给出的任意下载 URL。
///
/// 2.2.8 起主源指向新服务器（liuyangyang.online，连接固定解析到
/// 43.142.93.106），旧域名作为只读回退源保留：两处发布的必须是同一份字节，
/// 新源不可达时仍能取到同一清单，不会因为单一源故障打断整个更新通道。
class AppUpdateConfig {
  const AppUpdateConfig({
    this.origin = const String.fromEnvironment(
      'PLAI_UPDATE_ORIGIN',
      defaultValue: 'https://43.142.93.106',
    ),
    // 2.3.1 起**只**使用新服务器的 IP 直连：旧服务器与旧域名已停用并从发布链路移除。
    this.fallbackOrigins = const <String>[],
    this.manifestPath = '/downloads/plai/latest.json',
    this.downloadPrefix = '/downloads/plai/',
  });

  /// 主源：新服务器的 **IP 直连**，不经过任何域名解析。
  ///
  /// 服务器对该 IP 持有 Let's Encrypt 的 IP 证书（SAN 为 IP Address:43.142.93.106，
  /// 由服务器的 x-run 定时任务自动续期），因此仍是完整的 HTTPS + 证书校验，
  /// 备案未完成、域名不可解析/被拦截时也能正常更新。
  final String origin;

  /// 主源不可达时按顺序尝试的回退源（同样是固定 HTTPS Origin）。
  ///
  /// 2.3.1 起默认为空：更新通道只有新服务器这一条，不再依赖旧服务器或任何域名。
  final List<String> fallbackOrigins;

  final String manifestPath;
  final String downloadPrefix;

  AppUpdateOrigin get primaryOrigin => AppUpdateOrigin(origin);

  /// 全部受信源，按优先级排列（主源在前）。
  List<AppUpdateOrigin> get origins => <AppUpdateOrigin>[
    primaryOrigin,
    for (final String base in fallbackOrigins)
      if (base.trim().isNotEmpty) AppUpdateOrigin(base.trim()),
  ];

  Uri get originUri => primaryOrigin.uri;
  Uri get manifestUri => manifestUriFor(primaryOrigin);

  Uri manifestUriFor(AppUpdateOrigin origin) =>
      origin.uri.replace(path: manifestPath);

  Uri urlForPath(String path, {AppUpdateOrigin? origin}) {
    final Uri base = (origin ?? primaryOrigin).uri;
    if (!_isSafeRelativePath(path) || !path.startsWith('releases/')) {
      throw const AppUpdateException('更新文件路径不安全。');
    }
    final Uri uri = base.replace(path: '$downloadPrefix$path');
    if (uri.scheme != 'https' ||
        uri.host != base.host ||
        uri.port != base.port) {
      throw const AppUpdateException('更新文件不属于受信更新源。');
    }
    return uri;
  }
}

/// 一次清单读取的结果：内容 + 实际命中的源（下载必须回到同一个源）。
class _ManifestSnapshot {
  const _ManifestSnapshot({required this.manifest, required this.origin});
  final Map<String, Object?> manifest;
  final AppUpdateOrigin origin;
}

/// 线上清单里「本版本」的更新说明与公告。
///
/// 用途：用户从**非应用内渠道**安装更新（手动装包 / 应用商店 / 传输工具）时没有
/// 交接记录，靠它补一次「已更新至 X」公告 —— 2.3.4 就是这样「装完首次打开没公告」。
class AppUpdateReleaseNote {
  const AppUpdateReleaseNote({
    required this.version,
    required this.notes,
    required this.announcement,
  });

  final String version;
  final String notes;
  final String announcement;

  bool get isEmpty => notes.isEmpty && announcement.isEmpty;
}

enum AppUpdatePlatform {
  android,
  ios,
  unsupported;

  static AppUpdatePlatform current() {
    if (Platform.isAndroid) return AppUpdatePlatform.android;
    if (Platform.isIOS) return AppUpdatePlatform.ios;
    return AppUpdatePlatform.unsupported;
  }

  String get manifestKey => switch (this) {
    AppUpdatePlatform.android => 'android',
    AppUpdatePlatform.ios => 'ios',
    AppUpdatePlatform.unsupported => '',
  };
}

class AppUpdateCandidate {
  const AppUpdateCandidate({
    required this.currentVersion,
    required this.version,
    required this.notes,
    required this.announcement,
    required this.platform,
    this.asset,
    this.storeUrl,
    this.downloadOrigin,
    this.delta,
  });

  final String currentVersion;
  final String version;
  final String notes;
  final String announcement;
  final AppUpdatePlatform platform;
  final AppUpdateAsset? asset;
  final Uri? storeUrl;
  final AppUpdateDelta? delta;

  /// 命中该清单的受信源。下载必须回到同一个源，避免清单与产物跨源混用。
  final AppUpdateOrigin? downloadOrigin;

  bool get requiresStore => storeUrl != null;

  bool get requiresManualInstall =>
      platform == AppUpdatePlatform.android && delta == null;
}

class AppUpdateAsset {
  const AppUpdateAsset({
    required this.name,
    required this.path,
    required this.size,
    required this.sha256,
  });

  final String name;
  final String path;
  final int size;
  final String sha256;
}

/// 补丁只服务一个精确基线，合成结果须通过目标完整 APK 校验。
class AppUpdateDelta {
  const AppUpdateDelta({
    required this.fromVersion,
    required this.fromSha256,
    required this.fromSize,
    required this.asset,
  });
  static const format = apkDeltaAlgorithm;
  final String fromVersion;
  final String fromSha256;
  final int fromSize;
  final AppUpdateAsset asset;
}

class AppUpdateDeltaChainStep {
  const AppUpdateDeltaChainStep({
    required this.fromVersion,
    required this.fromSha256,
    required this.fromSize,
    required this.toVersion,
    required this.targetAsset,
    required this.delta,
    required this.notes,
    required this.announcement,
  });

  final String fromVersion;
  final String fromSha256;
  final int fromSize;
  final String toVersion;
  final AppUpdateAsset targetAsset;
  final AppUpdateDelta delta;
  final String notes;
  final String announcement;
}

enum AppUpdatePhase { downloading, checkingBase, applying, verifying }

class AppUpdateProgress {
  const AppUpdateProgress(
    this.downloadedBytes,
    this.totalBytes, {
    this.phase = AppUpdatePhase.downloading,
    this.isDelta = false,
  });

  final int downloadedBytes;
  final int totalBytes;
  final AppUpdatePhase phase;
  final bool isDelta;

  double get fraction => totalBytes == 0 ? 0 : downloadedBytes / totalBytes;
}

enum AppUpdateCheckStatus { upToDate, updateAvailable, failed, unsupported }

/// 检查更新的**三态结果**。
///
/// 历史实现把 checkForUpdate 里的一切异常都 catch 成 null，调用方于是把
/// 「联网失败 / 清单非法 / 证书异常 / 版本读取失败」统统显示成「已是最新版本」
/// —— 这正是用户反馈的「无论是否验证到远端新版本都只显示已是最新」的根因。
/// 现在三种结果必须显式区分，失败时要把可读原因带回 UI。
class AppUpdateCheckResult {
  const AppUpdateCheckResult._({
    required this.status,
    this.currentVersion = '',
    this.candidate,
    this.message = '',
  });

  const AppUpdateCheckResult.upToDate(String currentVersion)
    : this._(
        status: AppUpdateCheckStatus.upToDate,
        currentVersion: currentVersion,
      );

  // 不能是 const 重定向构造：candidate.currentVersion 不是常量表达式。
  factory AppUpdateCheckResult.updateAvailable(AppUpdateCandidate candidate) =>
      AppUpdateCheckResult._(
        status: AppUpdateCheckStatus.updateAvailable,
        currentVersion: candidate.currentVersion,
        candidate: candidate,
      );

  const AppUpdateCheckResult.failed(String message)
    : this._(status: AppUpdateCheckStatus.failed, message: message);

  const AppUpdateCheckResult.unsupported()
    : this._(
        status: AppUpdateCheckStatus.unsupported,
        message: '当前平台不支持应用内更新。',
      );

  final AppUpdateCheckStatus status;
  final String currentVersion;
  final AppUpdateCandidate? candidate;

  /// 失败原因（用户可读）；仅在 status == failed 时有意义。
  final String message;

  bool get hasUpdate => status == AppUpdateCheckStatus.updateAvailable;
}

class AppUpdateException implements Exception {
  const AppUpdateException(this.message);
  final String message;

  @override
  String toString() => message;
}

/// 原生更新清单的读取、严格校验和带 Range 续传的完整包下载。
class AppUpdateService {
  AppUpdateService({
    http.Client? client,
    AppUpdateConfig? config,
    Future<String> Function()? versionLoader,
    AppUpdatePlatform? platform,
    Future<File?> Function()? baseApkLoader,
    Future<Directory> Function()? downloadDirectoryLoader,
    Duration manifestTimeout = _defaultManifestTimeout,
    Duration downloadConnectTimeout = _defaultConnectTimeout,
    Duration downloadIdleTimeout = _defaultIdleTimeout,
  }) : config = config ?? const AppUpdateConfig(),
       _client = client ?? http.Client(),
       _ownsClient = client == null,
       _versionLoader = versionLoader ?? _platformVersion,
       _platform = platform ?? AppUpdatePlatform.current(),
       _baseApkLoader = baseApkLoader ?? AppUpdatePlatformFiles.installedApk,
       _downloadDirectoryLoader =
           downloadDirectoryLoader ?? _platformDownloadDirectory,
       // 参数字面量（manifestTimeout）与私有字段名不同，用不了 initializing formal。
       // ignore: prefer_initializing_formals
       _manifestTimeout = manifestTimeout,
       _connectTimeout = downloadConnectTimeout,
       _idleTimeout = downloadIdleTimeout;

  static const int _maxArtifactBytes = 2 * 1024 * 1024 * 1024;
  static const int _maxManifestBytes = 256 * 1024;

  // 所有网络操作都必须有上限。历史 bug：清单请求没有超时，冷启动时移动网络 /
  // 证书握手尚未就绪就会**一直挂着** —— 启动检查既不弹提示也不报错，用户看到
  // 的就是「启动 3 秒后什么都没发生」。
  static const Duration _defaultManifestTimeout = Duration(seconds: 15);
  static const Duration _defaultConnectTimeout = Duration(seconds: 20);
  static const Duration _defaultIdleTimeout = Duration(seconds: 30);

  final http.Client _client;
  final bool _ownsClient;
  final AppUpdateConfig config;
  final Future<String> Function() _versionLoader;
  final AppUpdatePlatform _platform;
  final Future<File?> Function() _baseApkLoader;
  final Future<Directory> Function() _downloadDirectoryLoader;

  static Future<Directory> _platformDownloadDirectory() async => Directory(
    p.join(
      (await getApplicationSupportDirectory()).path,
      'updates',
      'partials',
    ),
  );

  /// 单次清单请求的总时限（连接 + 读完响应体）。
  final Duration _manifestTimeout;

  /// 下载安装包的连接时限。
  final Duration _connectTimeout;

  /// 下载过程中允许的最长「无数据」间隔。
  final Duration _idleTimeout;

  static Future<String> _platformVersion() async =>
      (await PackageInfo.fromPlatform()).version;

  Future<String> currentVersion() => _versionLoader();

  /// 本次启动是否发生在「覆盖安装」之后。
  ///
  /// Android 的 `firstInstallTime` 在覆盖安装时**不变**，`lastUpdateTime` 会更新；
  /// 全新安装两者几乎同一时刻。用它区分「升级」与「首次安装」，避免给新装用户
  /// 弹一条「已更新至当前版本」。
  Future<bool> seemsUpgraded() async {
    try {
      final PackageInfo info = await PackageInfo.fromPlatform();
      return isUpgradeTimestamps(info.installTime, info.updateTime);
    } catch (_) {
      // 拿不到时间戳时按「不是升级」处理：宁可少弹，也不要误导新用户。
      return false;
    }
  }

  /// 纯判定：安装时间与更新时间拉开 [threshold] 以上即视为覆盖安装。
  static bool isUpgradeTimestamps(
    DateTime? installTime,
    DateTime? updateTime, {
    Duration threshold = const Duration(seconds: 60),
  }) {
    if (installTime == null || updateTime == null) return false;
    return updateTime.difference(installTime) > threshold;
  }

  /// 检查远端是否发布了更高版本。
  ///
  /// 三态返回：已是最新 / 有新版本 / 失败（带可读原因）。**失败绝不能伪装成
  /// 已是最新** —— 主源不可达时会按 [AppUpdateConfig.fallbackOrigins] 依次重试，
  /// 全部失败才判为失败。
  Future<AppUpdateCheckResult> checkForUpdate() async {
    if (_platform == AppUpdatePlatform.unsupported) {
      return const AppUpdateCheckResult.unsupported();
    }
    final String current;
    try {
      current = await currentVersion();
    } catch (_) {
      return const AppUpdateCheckResult.failed('无法读取当前版本号，请稍后重试。');
    }
    try {
      final _ManifestSnapshot snapshot = await _readManifest();
      final Map<String, Object?> manifest = snapshot.manifest;
      final String latest = _requiredVersion(manifest['version']);
      final String notes = _optionalText(manifest['notes']);
      final String announcement = _optionalText(manifest['announcement']);
      if (_compareSemver(latest, current) <= 0) {
        return AppUpdateCheckResult.upToDate(current);
      }

      final Map<String, Object?> assets = _object(manifest['assets'], 'assets');
      final Map<String, Object?> platformAsset = _object(
        assets[_platform.manifestKey],
        _platform.manifestKey,
      );

      if (_platform == AppUpdatePlatform.ios) {
        final Uri storeUrl = _trustedStoreUrl(platformAsset['storeUrl']);
        return AppUpdateCheckResult.updateAvailable(
          AppUpdateCandidate(
            currentVersion: current,
            version: latest,
            notes: notes,
            announcement: announcement,
            platform: _platform,
            storeUrl: storeUrl,
            downloadOrigin: snapshot.origin,
          ),
        );
      }

      final asset = _parseAsset(platformAsset);
      final AppUpdateDeltaChainStep? chainStep = _parseNextDeltaChainStep(
        platformAsset['deltaChain'],
        current,
        latest,
        asset,
      );
      final AppUpdateDelta? directDelta = _parseDelta(
        platformAsset['delta'],
        asset,
        current,
        latest,
      );
      final String targetVersion = chainStep?.toVersion ?? latest;
      return AppUpdateCheckResult.updateAvailable(
        AppUpdateCandidate(
          currentVersion: current,
          version: targetVersion,
          notes: chainStep?.notes ?? notes,
          announcement: chainStep?.announcement ?? announcement,
          platform: _platform,
          asset: chainStep?.targetAsset ?? asset,
          delta: chainStep?.delta ?? directDelta,
          downloadOrigin: snapshot.origin,
        ),
      );
    } on AppUpdateException catch (error) {
      return AppUpdateCheckResult.failed(error.message);
    } catch (error) {
      return AppUpdateCheckResult.failed(_describeFailure(error));
    }
  }

  /// 读取线上清单里当前发布版本的说明与公告；任何失败都返回 null（调用方静默）。
  Future<AppUpdateReleaseNote?> readReleaseNote() async {
    try {
      final _ManifestSnapshot snapshot = await _readManifest();
      final Map<String, Object?> manifest = snapshot.manifest;
      return AppUpdateReleaseNote(
        version: _requiredVersion(manifest['version']),
        notes: _optionalText(manifest['notes']),
        announcement: _optionalText(manifest['announcement']),
      );
    } catch (_) {
      return null;
    }
  }

  Future<File> download(
    AppUpdateCandidate candidate, {
    void Function(AppUpdateProgress progress)? onProgress,
  }) async {
    final AppUpdateAsset asset =
        candidate.asset ?? (throw const AppUpdateException('当前平台没有可下载的更新包。'));
    final directory = await _downloadDirectoryLoader();
    await directory.create(recursive: true);
    final completed = File(p.join(directory.path, asset.name));
    final cached = await _cachedArtifact(candidate.version, asset, directory);
    if (cached != null) return cached;

    final delta = candidate.delta;
    if (_platform == AppUpdatePlatform.android &&
        delta != null &&
        delta.fromVersion == candidate.currentVersion) {
      File? merged;
      File? patch;
      try {
        onProgress?.call(
          const AppUpdateProgress(0, 0, phase: AppUpdatePhase.checkingBase),
        );
        final base = await _baseApkLoader();
        if (base == null ||
            !await _hasExpectedDigest(base, delta.fromSha256, delta.fromSize)) {
          throw const AppUpdateException('当前安装包与增量基线不匹配。');
        }
        patch = await _downloadArtifact(
          candidate,
          delta.asset,
          directory,
          onProgress: (progress) => onProgress?.call(
            AppUpdateProgress(
              progress.downloadedBytes,
              progress.totalBytes,
              isDelta: true,
            ),
          ),
        );
        merged = File(
          p.join(
            directory.path,
            '${candidate.version}-${asset.sha256}-${DateTime.now().microsecondsSinceEpoch}.merge',
          ),
        );
        onProgress?.call(
          const AppUpdateProgress(
            0,
            0,
            phase: AppUpdatePhase.applying,
            isDelta: true,
          ),
        );
        await _applyDeltaInWorker(
          base.path,
          patch.path,
          merged.path,
          asset.size,
        );
        onProgress?.call(
          const AppUpdateProgress(
            0,
            0,
            phase: AppUpdatePhase.verifying,
            isDelta: true,
          ),
        );
        if (!await _hasExpectedDigest(merged, asset.sha256, asset.size)) {
          throw const AppUpdateException('合成更新包校验失败');
        }
        final result = await merged.rename(completed.path);
        await _removeTemporary(patch);
        return result;
      } on AppUpdateException catch (error) {
        throw AppUpdateException('${error.message} 请重试或使用浏览器手动安装。');
      } catch (_) {
        throw const AppUpdateException('增量更新失败，请重试或使用浏览器手动安装。');
      } finally {
        await _removeTemporary(merged);
        await _removeTemporary(patch);
        await _removeTemporary(
          File(
            p.join(
              directory.path,
              '${candidate.version}-${delta.asset.sha256}.part',
            ),
          ),
        );
      }
    }
    throw const AppUpdateException(
      '当前版本缺少可用的增量更新链，请使用浏览器或 GitHub Release 手动安装。',
    );
  }

  Future<File> _downloadArtifact(
    AppUpdateCandidate candidate,
    AppUpdateAsset asset,
    Directory directory, {
    void Function(AppUpdateProgress progress)? onProgress,
  }) async {
    final Uri url = config.urlForPath(
      asset.path,
      origin: candidate.downloadOrigin,
    );
    final String stem = '${candidate.version}-${asset.sha256}';
    final File partial = File(p.join(directory.path, '$stem.part'));
    final File completed = File(p.join(directory.path, asset.name));

    final cached = await _cachedArtifact(candidate.version, asset, directory);
    if (cached != null) return cached;

    int offset = await partial.exists() ? await partial.length() : 0;
    if (offset > asset.size) {
      await partial.delete();
      offset = 0;
    }
    bool restarted = false;
    while (true) {
      final http.Request request = http.Request('GET', url)
        ..followRedirects = false
        ..headers['Accept'] = 'application/octet-stream';
      if (offset > 0) request.headers['Range'] = 'bytes=$offset-';
      final http.StreamedResponse response;
      try {
        response = await _client.send(request).timeout(_connectTimeout);
      } on TimeoutException {
        throw AppUpdateException('下载更新连接超时（${_connectTimeout.inSeconds} 秒）。');
      }
      if (response.isRedirect) {
        await response.stream.listen(null).cancel();
        throw const AppUpdateException('更新下载发生了不受信任的跳转。');
      }
      if (offset > 0 && response.statusCode == HttpStatus.ok && !restarted) {
        await response.stream.listen(null).cancel();
        await partial.delete();
        offset = 0;
        restarted = true;
        continue;
      }
      if (offset > 0) {
        if (response.statusCode != HttpStatus.partialContent ||
            !_resumesAt(
              response.headers['content-range'],
              offset,
              asset.size,
            )) {
          await response.stream.listen(null).cancel();
          throw const AppUpdateException('更新服务器未正确支持断点续传。');
        }
      } else if (response.statusCode != HttpStatus.ok) {
        await response.stream.listen(null).cancel();
        throw AppUpdateException('下载更新失败（HTTP ${response.statusCode}）。');
      }

      int downloaded = offset;
      final IOSink sink = partial.openWrite(
        mode: offset == 0 ? FileMode.write : FileMode.append,
      );
      try {
        await for (final List<int> chunk in response.stream.timeout(
          _idleTimeout,
        )) {
          downloaded += chunk.length;
          if (downloaded > asset.size || downloaded > _maxArtifactBytes) {
            throw const AppUpdateException('更新文件大小异常。');
          }
          sink.add(chunk);
          onProgress?.call(AppUpdateProgress(downloaded, asset.size));
        }
      } on TimeoutException {
        throw AppUpdateException('下载中断：${_idleTimeout.inSeconds} 秒没有收到数据。');
      } finally {
        await sink.close();
      }
      if (downloaded != asset.size ||
          !await _hasExpectedDigest(partial, asset.sha256, asset.size)) {
        if (await partial.exists()) await partial.delete();
        throw const AppUpdateException('更新文件校验失败，已删除不可信文件。');
      }
      if (await completed.exists()) await completed.delete();
      return partial.rename(completed.path);
    }
  }

  Future<File?> _cachedArtifact(
    String version,
    AppUpdateAsset asset,
    Directory directory,
  ) async {
    final completed = File(p.join(directory.path, asset.name));
    if (await completed.exists()) {
      if (await _hasExpectedDigest(completed, asset.sha256, asset.size)) {
        return completed;
      }
      await completed.delete();
    }
    final partial = File(
      p.join(directory.path, '$version-${asset.sha256}.part'),
    );
    // 进程可能在收齐字节后、校验/rename前退出，不能对完整part发bytes=size-而卡416。
    if (await partial.exists() && await partial.length() == asset.size) {
      if (await _hasExpectedDigest(partial, asset.sha256, asset.size)) {
        return partial.rename(completed.path);
      }
      await partial.delete();
    }
    return null;
  }

  /// 按优先级依次尝试全部受信源，返回命中的清单与其来源。
  Future<_ManifestSnapshot> _readManifest() async {
    Object? lastError;
    for (final AppUpdateOrigin origin in config.origins) {
      try {
        return _ManifestSnapshot(
          manifest: await _readManifestFrom(origin),
          origin: origin,
        );
      } catch (error) {
        lastError = error;
      }
    }
    if (lastError is AppUpdateException) throw lastError;
    throw AppUpdateException(_describeFailure(lastError));
  }

  Future<Map<String, Object?>> _readManifestFrom(AppUpdateOrigin origin) async {
    final http.Request request =
        http.Request('GET', config.manifestUriFor(origin))
          ..followRedirects = false
          ..headers['Accept'] = 'application/json';
    final http.StreamedResponse response = await _client
        .send(request)
        .timeout(_manifestTimeout);
    if (response.isRedirect || response.statusCode != HttpStatus.ok) {
      throw AppUpdateException('更新清单不可用（HTTP ${response.statusCode}）。');
    }
    final List<int> bytes = await response.stream
        .timeout(_idleTimeout)
        .fold<List<int>>(<int>[], (List<int> all, List<int> next) {
          if (all.length + next.length > _maxManifestBytes) {
            throw const AppUpdateException('更新清单过大。');
          }
          return all..addAll(next);
        });
    return _object(jsonDecode(utf8.decode(bytes)), 'manifest');
  }

  AppUpdateAsset _parseAsset(Map<String, Object?> value) {
    final String name = value['name'] as String? ?? '';
    final String path = value['path'] as String? ?? '';
    final int? size = value['size'] as int?;
    final String sha = value['sha256'] as String? ?? '';
    if (!_safeName.hasMatch(name) ||
        !_isSafeRelativePath(path) ||
        size == null ||
        size < 1 ||
        size > _maxArtifactBytes ||
        !RegExp(r'^[A-Fa-f0-9]{64}$').hasMatch(sha)) {
      throw const AppUpdateException('更新文件清单不合法。');
    }
    config.urlForPath(path); // 再做固定源与前缀校验。
    return AppUpdateAsset(
      name: name,
      path: path,
      size: size,
      sha256: sha.toLowerCase(),
    );
  }

  AppUpdateDelta? _parseDelta(
    Object? raw,
    AppUpdateAsset full,
    String current,
    String target,
  ) {
    if (raw == null) return null;
    try {
      final value = _object(raw, 'delta');
      if (value['format'] != AppUpdateDelta.format ||
          value['fromVersion'] != current) {
        return null;
      }
      final asset = _parseAsset(value);
      final fromHash = value['fromSha256'] as String? ?? '';
      final fromSize = value['fromSize'] as int?;
      if (full.size > apkDeltaMaxApkSize ||
          !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(fromHash) ||
          fromSize == null ||
          fromSize < 1 ||
          fromSize > _maxArtifactBytes ||
          !asset.name.endsWith('.patch') ||
          asset.path != 'releases/$target/${asset.name}' ||
          asset.size * 5 >= full.size * 4 ||
          full.size - asset.size < 1024 * 1024) {
        return null;
      }
      return AppUpdateDelta(
        fromVersion: current,
        fromSha256: fromHash.toLowerCase(),
        fromSize: fromSize,
        asset: asset,
      );
    } catch (_) {
      // 无法使用补丁时由界面引导用户手动安装。
      return null;
    }
  }

  AppUpdateDeltaChainStep? _parseNextDeltaChainStep(
    Object? raw,
    String current,
    String latest,
    AppUpdateAsset latestAsset,
  ) {
    if (raw is! List || raw.isEmpty || raw.length > 99) return null;
    try {
      final List<AppUpdateDeltaChainStep> steps = <AppUpdateDeltaChainStep>[];
      for (final Object? item in raw) {
        final Map<String, Object?> value = _object(item, 'deltaChain step');
        final String fromVersion = _requiredVersion(value['fromVersion']);
        final String toVersion = _requiredVersion(value['toVersion']);
        final String fromHash = value['fromSha256'] as String? ?? '';
        final int? fromSize = value['fromSize'] as int?;
        final AppUpdateAsset target = _parseAsset(
          _object(value['targetAsset'], 'deltaChain targetAsset'),
        );
        final AppUpdateAsset patch = _parseAsset(value);
        if (value['format'] != AppUpdateDelta.format ||
            _compareSemver(fromVersion, toVersion) >= 0 ||
            !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(fromHash) ||
            fromSize == null ||
            fromSize < 1 ||
            fromSize > _maxArtifactBytes ||
            target.size > apkDeltaMaxApkSize ||
            target.name != 'Plai-android-$toVersion.apk' ||
            target.path != 'releases/$toVersion/${target.name}' ||
            patch.name != 'Plai-android-$fromVersion-to-$toVersion.patch' ||
            patch.path != 'releases/$toVersion/${patch.name}' ||
            patch.size * 5 >= target.size * 4 ||
            target.size - patch.size < 1024 * 1024) {
          return null;
        }
        if (steps.isNotEmpty) {
          final AppUpdateDeltaChainStep previous = steps.last;
          if (previous.toVersion != fromVersion ||
              previous.targetAsset.sha256 != fromHash.toLowerCase() ||
              previous.targetAsset.size != fromSize) {
            return null;
          }
        }
        steps.add(
          AppUpdateDeltaChainStep(
            fromVersion: fromVersion,
            fromSha256: fromHash.toLowerCase(),
            fromSize: fromSize,
            toVersion: toVersion,
            targetAsset: target,
            delta: AppUpdateDelta(
              fromVersion: fromVersion,
              fromSha256: fromHash.toLowerCase(),
              fromSize: fromSize,
              asset: patch,
            ),
            notes: _optionalText(value['notes']),
            announcement: _optionalText(value['announcement']),
          ),
        );
      }
      final AppUpdateDeltaChainStep last = steps.last;
      if (last.toVersion != latest ||
          last.targetAsset.name != latestAsset.name ||
          last.targetAsset.path != latestAsset.path ||
          last.targetAsset.size != latestAsset.size ||
          last.targetAsset.sha256 != latestAsset.sha256) {
        return null;
      }
      for (final AppUpdateDeltaChainStep step in steps) {
        if (step.fromVersion == current) return step;
      }
    } catch (_) {
      // 损坏的链不参与安装，可继续匹配单跳补丁。
    }
    return null;
  }

  Uri _trustedStoreUrl(Object? raw) {
    if (raw is! String) throw const AppUpdateException('App Store 地址缺失。');
    final Uri url =
        Uri.tryParse(raw) ??
        (throw const AppUpdateException('App Store 地址不合法。'));
    if (url.scheme != 'https' || url.host != 'apps.apple.com') {
      throw const AppUpdateException('App Store 地址不受信任。');
    }
    return url;
  }

  Future<bool> _hasExpectedDigest(File file, String expected, int size) async {
    if (!await file.exists() || await file.length() != size) return false;
    final Digest digest = await sha256.bind(file.openRead()).single;
    return digest.toString().toLowerCase() == expected.toLowerCase();
  }

  bool _resumesAt(String? range, int offset, int total) {
    final RegExpMatch? match = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
        .firstMatch(range ?? '');
    return match != null &&
        int.parse(match.group(1)!) == offset &&
        int.parse(match.group(3)!) == total;
  }

  void dispose() {
    if (_ownsClient) _client.close();
  }
}

Future<void> _applyDeltaInWorker(
  String base,
  String patch,
  String output,
  int size,
) => Isolate.run(
  () => applyApkDelta(
    base: File(base),
    patch: File(patch),
    output: File(output),
    expectedSize: size,
  ),
);

Future<void> _removeTemporary(File? file) async {
  if (file == null) return;
  try {
    if (await file.exists()) await file.delete();
  } on FileSystemException {
    // 临时文件回收失败不影响已验证产物，也不触碰已安装 APK。
  }
}

final RegExp _safeName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,254}$');

bool _isSafeRelativePath(String value) {
  if (value.isEmpty ||
      value.startsWith('/') ||
      value.contains('\\') ||
      value.contains('?') ||
      value.contains('#')) {
    return false;
  }
  return value
      .split('/')
      .every(
        (String segment) =>
            segment.isNotEmpty && segment != '.' && segment != '..',
      );
}

/// 把底层网络/协议异常翻译成用户能理解的一句话。
String _describeFailure(Object? error) {
  if (error is SocketException) return '无法连接更新服务器，请检查网络后重试。';
  if (error is HandshakeException || error is TlsException) {
    return '与更新服务器的安全连接失败（证书校验未通过）。';
  }
  if (error is TimeoutException) return '更新服务器响应超时，请稍后重试。';
  if (error is HttpException || error is http.ClientException) {
    return '与更新服务器的连接中断，请稍后重试。';
  }
  return '检查更新失败，请稍后重试。';
}

Map<String, Object?> _object(Object? value, String field) {
  if (value is! Map) throw AppUpdateException('$field 必须是对象。');
  return value.map<String, Object?>((Object? key, Object? item) {
    if (key is! String) throw AppUpdateException('$field 含非法字段。');
    return MapEntry<String, Object?>(key, item);
  });
}

String _requiredVersion(Object? raw) {
  if (raw is! String || !_semver.hasMatch(raw)) {
    throw const AppUpdateException('更新版本号不合法。');
  }
  return raw;
}

String _optionalText(Object? raw) {
  if (raw == null) return '';
  if (raw is! String || raw.length > 12000) {
    throw const AppUpdateException('更新说明不合法。');
  }
  return raw;
}

final RegExp _semver = RegExp(
  r'^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$',
);

int _compareSemver(String left, String right) {
  final RegExpMatch a = _semver.firstMatch(left)!;
  final RegExpMatch b = _semver.firstMatch(right)!;
  for (int i = 1; i <= 3; i++) {
    final int comparison = int.parse(a.group(i)!)
        .compareTo(int.parse(b.group(i)!));
    if (comparison != 0) return comparison;
  }
  final String? aPre = a.group(4);
  final String? bPre = b.group(4);
  if (aPre == null && bPre == null) return 0;
  if (aPre == null) return 1;
  if (bPre == null) return -1;
  final List<String> aParts = aPre.split('.');
  final List<String> bParts = bPre.split('.');
  for (int i = 0; i < aParts.length || i < bParts.length; i++) {
    if (i == aParts.length) return -1;
    if (i == bParts.length) return 1;
    final bool aNumber = RegExp(r'^\d+$').hasMatch(aParts[i]);
    final bool bNumber = RegExp(r'^\d+$').hasMatch(bParts[i]);
    final int comparison = aNumber && bNumber
        ? int.parse(aParts[i]).compareTo(int.parse(bParts[i]))
        : aNumber
        ? -1
        : bNumber
        ? 1
        : aParts[i].compareTo(bParts[i]);
    if (comparison != 0) return comparison;
  }
  return 0;
}
