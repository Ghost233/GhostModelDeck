import 'dart:io';

import '../platform/startlux_runtime.dart';
import 'engine_install_progress.dart';
import 'engine_runtime.dart';
import 'managed_engine_release.dart';

/// An isolated, inactive package. The catalog switches ownership only after
/// the runtime has passed its normal installation inspection.
Future<Directory> stageRuntimeRelease({
  required Directory root,
  required RuntimeReleaseChannel channel,
  required ManagedEngineRelease release,
  required DecisionCancellation cancellation,
  required void Function(EngineInstallProgress) progress,
  File? verifiedArchive,
}) async {
  if (!channel.accepts(release)) {
    throw const FormatException('引擎发行包与渠道不匹配');
  }
  void checkCancelled() {
    if (cancellation.isCancelled) {
      throw StateError('已取消引擎安装');
    }
  }

  await root.create(recursive: true);
  if (await root.resolveSymbolicLinks() != root.path) {
    throw const FormatException('引擎安装目录不可使用符号链接');
  }
  final temporary = await root.createTemp('${release.tag}-');
  final archive = File('${temporary.path}/download');
  try {
    if (verifiedArchive == null) {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 20);
      final removeListener = cancellation.listen(
        () => client.close(force: true),
      );
      try {
        checkCancelled();
        final request = await client.getUrl(release.url);
        request.headers.set(HttpHeaders.userAgentHeader, 'GhostModelDeck');
        final response = await request.close().timeout(
          const Duration(seconds: 30),
        );
        if (response.statusCode != HttpStatus.ok) {
          throw HttpException('引擎下载 HTTP ${response.statusCode}');
        }
        if (response.contentLength >= 0 &&
            response.contentLength != release.sizeBytes) {
          throw const FormatException('引擎下载尺寸不符');
        }
        final file = await archive.open(mode: FileMode.writeOnly);
        var total = 0;
        final watch = Stopwatch()..start();
        var lastUpdate = 0;
        try {
          await for (final bytes in response.timeout(
            const Duration(seconds: 30),
          )) {
            checkCancelled();
            total += bytes.length;
            if (total > release.sizeBytes) {
              throw const FormatException('引擎下载超出发行尺寸');
            }
            await file.writeFrom(bytes);
            if (watch.elapsedMilliseconds - lastUpdate >= 250 ||
                total == release.sizeBytes) {
              lastUpdate = watch.elapsedMilliseconds;
              progress(
                EngineInstallProgress(
                  EngineInstallPhase.downloading,
                  received: total,
                  total: release.sizeBytes,
                  bytesPerSecond: lastUpdate > 0
                      ? total * 1000 / lastUpdate
                      : 0,
                ),
              );
            }
          }
        } finally {
          await file.close();
        }
      } finally {
        removeListener();
        client.close(force: true);
      }
    } else {
      if (await verifiedArchive.length() != release.sizeBytes) {
        throw const FormatException('引擎归档尺寸不符');
      }
      await verifiedArchive.copy(archive.path);
    }
    checkCancelled();
    progress(
      EngineInstallProgress(
        EngineInstallPhase.verifying,
        received: release.sizeBytes,
        total: release.sizeBytes,
      ),
    );
    if (await archive.length() != release.sizeBytes ||
        await engineArchiveDigest(archive.absolute.path) != release.sha256) {
      throw const FormatException('引擎发行包尺寸或 SHA-256 不匹配');
    }
    checkCancelled();
    progress(
      EngineInstallProgress(
        EngineInstallPhase.unpacking,
        received: release.sizeBytes,
        total: release.sizeBytes,
      ),
    );
    final destination = Directory('${temporary.path}/runtime');
    if (release.url.path.endsWith('.tar.gz')) {
      final unpacked = Directory('${temporary.path}/unpack');
      await extractStartluxRuntimeArchive(archive, unpacked, cancellation);
      final name = release.url.pathSegments.last.replaceFirst('.tar.gz', '');
      final package = Directory('${unpacked.path}/$name');
      if (await FileSystemEntity.type(package.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const FormatException('引擎发行包目录不匹配');
      }
      if (channel == RuntimeReleaseChannel.ghostAneEmbed) {
        for (final required in [
          'ghost-ane-embed',
          'ghost-ane-coreai-convert',
          'coreai-converter/convert.py',
          'coreai-converter/bin/python3.12',
        ]) {
          if (!await File('${package.path}/$required').exists()) {
            throw FormatException('Core AI 发行包缺少 $required');
          }
        }
      }
      await package.rename(destination.path);
      await unpacked.delete(recursive: true);
      await archive.delete();
    } else {
      await destination.create();
      final binary = await archive.rename(
        '${destination.path}/ghost-ane-embed',
      );
      final result = await Process.run('/bin/chmod', ['755', binary.path]);
      if (result.exitCode != 0) throw const FormatException('引擎执行权限设置失败');
    }
    checkCancelled();
    return destination;
  } catch (_) {
    await temporary.delete(recursive: true);
    rethrow;
  }
}
