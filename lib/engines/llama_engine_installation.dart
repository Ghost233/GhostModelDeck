part of 'llama_engine.dart';

extension _LlamaEngineInstallation on LlamaEngine {
  Future<void> _redownloadImpl({File? verifiedArchive}) async {
    if (linkedInstallation != null) {
      throw const LlamaEngineException('关联引擎由外部维护');
    }
    if (hasLiveInstances || _redownloading) {
      throw const LlamaEngineException('请先停止该引擎的模型实例');
    }
    _redownloading = true;
    try {
      await installationDirectory.create(recursive: true);
      final root = await installationDirectory.resolveSymbolicLinks();
      if (await Directory('$root/${release.tag}').exists()) {
        await prepareRemoval();
      }
      await redownloadEngine(
        Directory('$root/${release.tag}'),
        () => install(verifiedArchive: verifiedArchive),
      );
    } catch (_) {
      await refreshInstallation();
      rethrow;
    } finally {
      _redownloading = false;
    }
  }

  Future<void> _installImpl({File? verifiedArchive}) => _serial(() async {
    if (linkedInstallation != null) {
      throw const LlamaEngineException('关联引擎由外部应用管理');
    }
    _publish(
      LlamaEngineState(
        installation: LlamaInstallationStatus.installing,
        version: observedVersion,
      ),
    );
    Directory? staging;
    final cancellation = DecisionCancellation();
    _installCancellation = cancellation;
    void checkCancelled() {
      if (_shuttingDown || cancellation.isCancelled) {
        throw const LlamaEngineException('引擎安装已取消');
      }
    }

    var received = 0;
    final progressClock = Stopwatch()..start();
    final downloadClock = Stopwatch();
    _installProgress(EngineInstallPhase.downloading, received);
    try {
      await installationDirectory.create(recursive: true);
      final root = await installationDirectory.resolveSymbolicLinks();
      staging = await Directory(root).createTemp('.install-');
      final archive = File('${staging.path}/release.tar.gz');
      if (verifiedArchive != null) {
        if (await verifiedArchive.length() != release.sizeBytes) {
          throw const LlamaEngineException('引擎 archive 尺寸不匹配');
        }
        await verifiedArchive.openRead().pipe(archive.openWrite());
        received = release.sizeBytes;
      } else {
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 30);
        _installClient = client;
        try {
          checkCancelled();
          downloadClock.start();
          final response = await (await client.getUrl(release.url))
              .close()
              .timeout(const Duration(seconds: 30));
          if (response.statusCode != 200) {
            throw LlamaEngineException('引擎下载 HTTP ${response.statusCode}');
          }
          final sink = archive.openWrite();
          try {
            await for (final bytes in response.timeout(
              const Duration(seconds: 30),
            )) {
              checkCancelled();
              received += bytes.length;
              if (received > release.sizeBytes) {
                throw const LlamaEngineException('引擎 archive 超出发布尺寸');
              }
              sink.add(bytes);
              if (received == bytes.length ||
                  progressClock.elapsedMilliseconds >= 100) {
                _installProgress(
                  EngineInstallPhase.downloading,
                  received,
                  bytesPerSecond:
                      received *
                      Duration.microsecondsPerSecond /
                      max(1, downloadClock.elapsedMicroseconds),
                );
                progressClock.reset();
              }
            }
            await sink.flush();
          } finally {
            await sink.close();
          }
        } finally {
          client.close(force: true);
          _installClient = null;
        }
      }
      checkCancelled();
      _installProgress(EngineInstallPhase.verifying, received);
      if (await archive.length() != release.sizeBytes) {
        throw const LlamaEngineException('引擎 archive 尺寸不匹配');
      }
      if ((await sha256.bind(archive.openRead()).first).toString() !=
          release.sha256) {
        throw const LlamaEngineException('引擎 archive 完整 SHA-256 不匹配');
      }
      final target = Directory('$root/${release.tag}');
      if (await target.exists()) {
        if (await _checkInstallation(target)) {
          await _refreshParameterRecognition();
          _publish(
            LlamaEngineState(
              installation: LlamaInstallationStatus.installed,
              version: observedVersion,
            ),
          );
          _installProgress(EngineInstallPhase.complete, received);
          return;
        }
        throw const LlamaEngineException('已有引擎安装校验失败，未覆盖原目录');
      }
      final listing = await io.run('/usr/bin/tar', [
        '-tzf',
        archive.path,
      ], timeout: const Duration(seconds: 30));
      final names = listing.stdout
          .split('\n')
          .where((value) => value.isNotEmpty)
          .toList();
      if (listing.exitCode != 0 ||
          names.isEmpty ||
          names.any(
            (name) =>
                !name.startsWith('${release.archiveRoot}/') ||
                name.startsWith('/') ||
                name.split('/').contains('..'),
          )) {
        throw const LlamaEngineException('引擎 archive 目录不匹配');
      }
      checkCancelled();
      _installProgress(EngineInstallPhase.unpacking, received);
      final unpack = Directory('${staging.path}/unpack');
      await unpack.create();
      final result = await io.run('/usr/bin/tar', [
        '-xzf',
        archive.path,
        '-C',
        unpack.path,
      ], timeout: const Duration(seconds: 30));
      if (result.exitCode != 0) throw const LlamaEngineException('引擎解包失败');
      final extracted = Directory('${unpack.path}/${release.archiveRoot}');
      final binary = File('${extracted.path}/llama-server');
      final inventory = await _inventory(extracted);
      final version = await _version(binary);
      checkCancelled();
      await File('${extracted.path}/installation.json').writeAsString(
        jsonEncode({
          'tag': release.tag,
          'artifactRoot': release.archiveRoot,
          'expectedBuild': release.buildNumber,
          'commit': release.commit,
          'source': release.url.toString(),
          'archiveSha256': release.sha256,
          'platform': release.targetPlatform,
          'version': version,
          'files': inventory,
        }),
        flush: true,
      );
      checkCancelled();
      await extracted.rename(target.path);
      _binarySha256 = null;
      executablePath = '${target.path}/llama-server';
      observedVersion = version;
      await _refreshParameterRecognition();
      _publish(
        LlamaEngineState(
          installation: LlamaInstallationStatus.installed,
          version: version,
        ),
      );
      _installProgress(EngineInstallPhase.complete, received);
    } catch (error) {
      final reason = cancellation.isCancelled || _shuttingDown
          ? '引擎安装已取消'
          : error is LlamaEngineException
          ? error.message
          : '引擎安装失败：${error.runtimeType}';
      _publish(
        LlamaEngineState(
          installation: LlamaInstallationStatus.failed,
          version: observedVersion,
          error: reason,
        ),
      );
      _installProgress(
        cancellation.isCancelled || _shuttingDown
            ? EngineInstallPhase.cancelled
            : EngineInstallPhase.failed,
        received,
        error: reason,
      );
      throw LlamaEngineException(reason);
    } finally {
      try {
        if (staging != null) await staging.delete(recursive: true);
      } catch (error) {
        _installProgress(
          EngineInstallPhase.failed,
          received,
          error: '安装临时目录清理失败：${error.runtimeType}',
        );
        rethrow;
      } finally {
        _installCancellation = null;
        _installClient = null;
      }
    }
  });

  Future<void> _readParametersImpl() => _serial(() async {
    final generation = _generation;
    if (executablePath == null) return;
    if (linkedInstallation != null) {
      final current = await inspectLinkedLlama(
        File(linkedInstallation!.path),
        io,
      );
      if (_shuttingDown || _detached || generation != _generation) return;
      if (current.family != family) {
        throw const LlamaEngineException('关联引擎类型已变化，请重新关联');
      }
      linkedInstallation = current;
      executablePath = current.path;
      observedVersion = current.version;
      _parameterRecognition = EngineParameterRecognition.fromHelp(
        current.helpOutput ?? '',
        family: family,
        version: current.version,
        executablePath: current.path,
        previous: _parameterRecognition,
      );
    } else {
      await _refreshParameterRecognition();
    }
  });

  Future<void> _refreshParameterRecognition() async {
    final executable = executablePath!;
    final observed = observedVersion;
    final version = observed ?? '未知版本';
    final fingerprint = _binarySha256;
    final generation = _generation;
    final previous = _parameterRecognition;
    bool current() =>
        !_shuttingDown &&
        !_recycling &&
        !_detached &&
        !_changes.isClosed &&
        generation == _generation &&
        executablePath == executable &&
        observedVersion == observed &&
        _binarySha256 == fingerprint;
    EngineCommandResult? result;
    try {
      result = await io.run(executable, [
        '--help',
      ], timeout: const Duration(seconds: 10));
    } catch (_) {
      // The command I/O owns timeout/kill/drain; optional help is not an install gate.
    }
    if (!current()) return;
    if (result != null && result.exitCode == 0) {
      _parameterRecognition = EngineParameterRecognition.fromHelp(
        '${result.stdout}\n${result.stderr}',
        version: version,
        executablePath: executable,
        contentFingerprint: fingerprint,
        previous: previous,
      );
    } else if (previous.hasObservedHelp &&
        previous.executablePath == executable &&
        previous.contentFingerprint == fingerprint) {
      _parameterRecognition = previous.withReadFailure(
        version: version,
        notice: '本次帮助读取失败，沿用同一路径上次读取的识别规则；参数仍交由引擎判断。',
      );
    } else {
      _parameterRecognition = EngineParameterRecognition.builtIn(
        version: version,
        executablePath: executable,
        contentFingerprint: fingerprint,
        notice: '当前版本帮助读取失败，继续使用内置识别规则。',
      );
    }
  }

  Future<void> _refreshInstallationImpl() => _serial(() async {
    if (_detached) {
      executablePath = null;
      observedVersion = null;
      _publish(const LlamaEngineState());
      return;
    }
    try {
      if (linkedInstallation != null) {
        if (!await _checkLinked()) {
          throw const LlamaEngineException('关联引擎内容或版本变化，请重新关联');
        }
        _publish(
          LlamaEngineState(
            installation: LlamaInstallationStatus.installed,
            version: observedVersion,
          ),
        );
        return;
      }
      final root = await installationDirectory.resolveSymbolicLinks();
      final target = Directory('$root/${release.tag}');
      if (!await target.exists()) {
        _invalidateInstallationEvidence('受管安装已消失，请重新安装并启动模型');
        _publish(const LlamaEngineState());
        return;
      }
      if (!await _checkInstallation(target)) {
        throw const LlamaEngineException('引擎安装内容校验失败');
      }
      _publish(
        LlamaEngineState(
          installation: LlamaInstallationStatus.installed,
          version: observedVersion,
        ),
      );
    } on FileSystemException {
      _invalidateInstallationEvidence('引擎安装无法读取，请检查文件并重新启动模型');
      _publish(const LlamaEngineState());
    } catch (error) {
      _invalidateInstallationEvidence('$error');
      _publish(
        LlamaEngineState(
          installation: LlamaInstallationStatus.failed,
          error: '$error',
        ),
      );
    }
  });

  void _invalidateInstallationEvidence(String reason) {
    _discardUnverifiedParameters();
    executablePath = null;
    observedVersion = null;
    _binarySha256 = null;
  }

  bool _discardUnverifiedParameters() {
    if (!_shuttingDown && !_changes.isClosed) {
      _parameterRecognition = EngineParameterRecognition.builtIn(
        notice: '引擎身份核验未通过，当前帮助规则不可用；保留内置规则与原配置。',
      );
    }
    return false;
  }

  Future<bool> _checkInstallation(Directory target) async {
    final executable = File('${target.path}/llama-server');
    if (!await executable.exists()) return _discardUnverifiedParameters();
    executablePath = executable.path;
    observedVersion = '未知版本';
    _binarySha256 = null;
    try {
      final metadata = jsonDecode(
        await File('${target.path}/installation.json').readAsString(),
      );
      if (metadata is Map && metadata['version'] is String) {
        observedVersion = metadata['version'];
      }
    } catch (_) {
      // A missing/stale receipt does not decide whether the executable can run.
    }
    return true;
  }

  Future<bool> _checkLinked() async {
    final current = linkedInstallation!;
    if (!await File(current.path).exists()) {
      return _discardUnverifiedParameters();
    }
    final parent = File(current.path).parent;
    await for (final dependency in parent.list(followLinks: false)) {
      if (!dependency.path.endsWith('.dylib') &&
          !dependency.path.endsWith('.metallib')) {
        continue;
      }
      final path = await dependency.resolveSymbolicLinks();
      if (!path.startsWith('${parent.path}/') || !await File(path).exists()) {
        return _discardUnverifiedParameters();
      }
    }
    executablePath = current.path;
    observedVersion = current.version;
    _binarySha256 = null;
    return true;
  }

  Future<void> _detachLinkedImpl({Future<void> Function()? persistRemoval}) =>
      _serial(() async {
        if (linkedInstallation == null) {
          throw const LlamaEngineException('仅可解除外部引擎关联');
        }
        if (hasLiveInstances) throw const LlamaEngineException('请先停止该引擎的模型实例');
        await persistRemoval?.call();
        _detached = true;
        executablePath = null;
        observedVersion = null;
        _publish(const LlamaEngineState());
      });
  Future<LlamaRemovalPlan> _prepareRemovalImpl() => _serial(() async {
    if (linkedInstallation != null) {
      throw const LlamaEngineException('外部引擎只能解除关联');
    }
    if (hasLiveInstances) throw const LlamaEngineException('请先停止该引擎的模型实例');
    final parent = await installationDirectory.resolveSymbolicLinks();
    final target = Directory('$parent/${release.tag}');
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        await target.resolveSymbolicLinks() != target.path ||
        !await _checkInstallation(target)) {
      throw const LlamaEngineException('受管安装内容无法确认，未删除任何文件');
    }
    final inventory = jsonEncode(await _inventory(target));
    final marker = jsonDecode(
      await File('${target.path}/installation.json').readAsString(),
    );
    if (marker is! Map ||
        marker['files'] is! Map ||
        (jsonDecode(inventory) as Map).keys.any(
          (name) => !(marker['files'] as Map).containsKey(name),
        )) {
      throw const LlamaEngineException('受管目录包含未登记文件，保留原目录');
    }
    final markerSha256 =
        (await sha256
                .bind(File('${target.path}/installation.json').openRead())
                .first)
            .toString();
    final files = <String>[];
    var size = 0;
    await for (final entity in target.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) {
        files.add(entity.path);
        size += await entity.length();
      } else if (entity is Link) {
        files.add(entity.path);
        size += utf8.encode(await entity.target()).length;
      } else if (entity is! Directory) {
        throw const LlamaEngineException('受管安装包含未知文件类型');
      }
    }
    files.sort();
    return LlamaRemovalPlan._(
      this,
      target.path,
      inventory,
      markerSha256,
      files,
      size,
    );
  });
  Future<void> _removeInstallationImpl(
    LlamaRemovalPlan plan, {
    required bool confirmed,
  }) => _serial(() async {
    if (!confirmed) return;
    if (!identical(plan._owner, this) || linkedInstallation != null) {
      throw const LlamaEngineException('删除计划不属于该受管引擎');
    }
    if (hasLiveInstances) throw const LlamaEngineException('请先停止该引擎的模型实例');
    final parent = await installationDirectory.resolveSymbolicLinks();
    final target = Directory('$parent/${release.tag}');
    if (plan.rootPath != target.path ||
        await target.resolveSymbolicLinks() != target.path ||
        await FileSystemEntity.type(target.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        jsonEncode(await _inventory(target)) != plan._inventory ||
        (await sha256
                    .bind(File('${target.path}/installation.json').openRead())
                    .first)
                .toString() !=
            plan._markerSha256) {
      throw const LlamaEngineException('受管安装在确认期间变化，请重新检查');
    }
    final directories =
        await target
              .list(recursive: true, followLinks: false)
              .where((entity) => entity is Directory)
              .toList()
          ..sort((a, b) => b.path.length.compareTo(a.path.length));
    final files =
        plan.files
            .where((path) => path != '${target.path}/installation.json')
            .toList()
          ..add('${target.path}/installation.json');
    try {
      for (final path in files) {
        final type = await FileSystemEntity.type(path, followLinks: false);
        if (type == FileSystemEntityType.link) {
          await Link(path).delete();
        } else if (type == FileSystemEntityType.file) {
          await File(path).delete();
        } else {
          throw const LlamaEngineException('受管文件类型在删除期间变化');
        }
      }
      for (final directory in directories) {
        await directory.delete();
      }
      await target.delete();
      executablePath = null;
      observedVersion = null;
      _publish(const LlamaEngineState());
    } catch (error) {
      executablePath = null;
      observedVersion = null;
      _publish(
        const LlamaEngineState(
          installation: LlamaInstallationStatus.failed,
          error: '引擎删除未完成，请检查剩余安装文件',
        ),
      );
      rethrow;
    }
  });

  Future<Map<String, Object>> _inventory(Directory directory) async {
    final root = await directory.resolveSymbolicLinks();
    final entities =
        await directory.list(recursive: true, followLinks: false).toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    final result = <String, Object>{};
    for (final entity in entities) {
      final name = entity.path.substring(directory.path.length + 1);
      if (name == 'installation.json') continue;
      if (entity is Link) {
        final destination = await entity.resolveSymbolicLinks();
        if (!destination.startsWith('$root/')) {
          throw const LlamaEngineException('引擎链接超出安装目录');
        }
        result[name] = {'link': await entity.target()};
      } else if (entity is File) {
        result[name] = {
          'size': (await entity.stat()).size,
          'modified': (await entity.stat()).modified.microsecondsSinceEpoch,
        };
      } else if (entity is! Directory) {
        throw const LlamaEngineException('引擎包含不支持的文件类型');
      }
    }
    if (!result.containsKey('llama-server')) {
      throw const LlamaEngineException('引擎缺少 llama-server');
    }
    return result;
  }

  Future<String> _version(File binary) async {
    if (release.installationVersionTimeout <= Duration.zero) {
      throw const LlamaEngineException('安装版本命令预算必须为正时长');
    }
    if (await FileSystemEntity.type(binary.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const LlamaEngineException('引擎 executable 类型不符');
    }
    EngineCommandResult result;
    try {
      result = await io.run(binary.path, [
        '--version',
      ], timeout: release.installationVersionTimeout);
    } catch (_) {
      return '未知版本';
    }
    final version = '${result.stdout}\n${result.stderr}'.trim();
    if (result.exitCode != 0 || version.isEmpty) return '未知版本';
    return version;
  }
}
