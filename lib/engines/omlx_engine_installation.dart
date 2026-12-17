part of 'omlx_engine.dart';

const _statFields = '%u:%g:%Mp%Lp:%HT';

extension _OmlxEngineInstallation on OmlxEngine {
  Future<ProcessResult> _run(
    String executable,
    List<String> arguments, {
    Duration timeout = const Duration(seconds: 120),
    String? input,
    String? cwd,
    Map<String, String> env = const {},
  }) async {
    final result = await io.run(
      executable,
      arguments,
      timeout: timeout,
      workingDirectory: cwd,
      environment: {'LC_ALL': 'C', ...env},
      input: input,
    );
    if (result.exitCode != 0) throw const OmlxException('oMLX 原生验证失败');
    return result;
  }

  Future<bool> _isEmptyDirectory(Directory directory) async {
    try {
      return await directory.list(followLinks: false).isEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, Object?>> _plist(String input) async {
    final result = await _run('/usr/bin/plutil', [
      '-convert',
      'json',
      '-o',
      '-',
      '-',
    ], input: input);
    final value = jsonDecode(result.stdout.toString());
    if (value is! Map<String, dynamic>) {
      throw const OmlxException('oMLX 原生属性格式无效');
    }
    return Map<String, Object?>.from(value);
  }

  Future<int> _uid() async {
    final result = await _run('/usr/bin/id', [
      '-u',
    ], timeout: const Duration(seconds: 10));
    final uid = int.tryParse(result.stdout.toString().trim());
    if (uid == null || uid <= 0) {
      throw const OmlxException('oMLX 启动安全检查无法确认当前用户');
    }
    return uid;
  }

  /// `%Mp%Lp` keeps the set-uid/set-gid/sticky digit that `%Lp` alone drops;
  /// macOS prints a sticky directory such as /private/tmp as plain 777
  /// without it, which made trusted system sticky roots unreachable.

  Future<void> _safeDirectory(
    String path,
    int uid, {
    bool private = false,
    bool sticky = false,
  }) async {
    final result = await _run('/usr/bin/stat', [
      '-f',
      _statFields,
      path,
    ], timeout: const Duration(seconds: 10));
    final fields = result.stdout.toString().trim().split(':');
    final owner = fields.length == 4 ? int.tryParse(fields[0]) : null;
    final mode = fields.length == 4 ? int.tryParse(fields[2], radix: 8) : null;
    final trustedSticky =
        sticky && owner == 0 && mode != null && mode & 0x200 != 0;
    if (owner == null ||
        mode == null ||
        fields[3] != 'Directory' ||
        (!trustedSticky && mode & 0x12 != 0) ||
        ((owner != 0 && owner != uid) && mode & 0x80 != 0) ||
        (private && (owner != uid || mode & 0x3f != 0))) {
      throw const OmlxException('oMLX 路径存在链接、权限歧义或其他用户可写祖先');
    }
    final acl = await _run('/bin/ls', [
      '-lde',
      path,
    ], timeout: const Duration(seconds: 10));
    final lines = acl.stdout.toString().trim().split('\n');
    // Deny-only ACEs (for example the standard `group:everyone deny delete`
    // on macOS home directories) can only restrict access, never widen it;
    // any allow entry or unclassifiable line stays fail-closed.
    if (!RegExp(r'^d[rwxstST-]{9}[+@]?\s').hasMatch(lines[0]) ||
        lines
            .skip(1)
            .any(
              (line) =>
                  !RegExp(r'^\s*\d+: (user|group):\S+ deny [a-z_,]+$')
                      .hasMatch(line),
            )) {
      throw const OmlxException('oMLX 路径 ACL 无法安全分类');
    }
  }

  Future<void> _ancestors(String path, int uid, {bool sticky = false}) async {
    await _safeDirectory('/', uid, sticky: sticky);
    var current = '';
    for (final part in path.split('/').where((p) => p.isNotEmpty)) {
      current = '$current/$part';
      await _safeDirectory(current, uid, sticky: sticky);
    }
  }

  Future<void> _builderGate() async {
    final uid = await _uid();
    await _safeDirectory('/', uid);
    var path = '';
    var missing = false;
    for (final part
        in OmlxEngine.builderPath.split('/').where((p) => p.isNotEmpty)) {
      path = '$path/$part';
      final result = await io.run(
        '/usr/bin/stat',
        ['-f', _statFields, path],
        timeout: const Duration(seconds: 10),
        environment: const {'LC_ALL': 'C'},
      );
      if (result.exitCode != 0) {
        // No bool.exists: permission/parse/other errors do not count as absence.
        if (result.exitCode == 1 &&
            result.stderr.toString().contains('No such file or directory')) {
          missing = true;
          continue;
        }
        throw const OmlxException('oMLX builder 路径无法安全分类');
      }
      if (missing) throw const OmlxException('oMLX builder 路径检查发生变化');
      try {
        await _safeDirectory(path, uid);
      } on OmlxException {
        throw const OmlxException('oMLX builder 路径存在链接、权限歧义或其他用户可写祖先');
      }
      if (path == OmlxEngine.builderPath) {
        throw const OmlxException('oMLX builder 路径存在，拒绝启动 Python');
      }
    }
    if (!missing) throw const OmlxException('oMLX builder 路径存在');
  }

  Future<Directory> _privateDirectory(String prefix) async {
    await installationDirectory.create(recursive: true);
    final parent = Directory(
      await installationDirectory.resolveSymbolicLinks(),
    );
    await _ancestors(parent.path, await _uid(), sticky: true);
    final directory = await parent.createTemp(prefix);
    try {
      await _run('/bin/chmod', [
        '700',
        directory.path,
      ], timeout: const Duration(seconds: 10));
      await _safeDirectory(directory.path, await _uid(), private: true);
      return directory;
    } catch (_) {
      // Creation already transferred ownership even if setup never returned.
      _inspectionResiduals.add(directory.path);
      _set(
        const OmlxState(
          status: OmlxInstallationStatus.failed,
          error: 'oMLX 私有目录初始化未完成，保留现场',
        ),
      );
      throw const OmlxException('oMLX 私有目录初始化未完成，保留现场');
    }
  }

  Future<({String release, String build})> _signature(Directory app) async {
    final plist = await _run('/usr/bin/plutil', [
      '-convert',
      'json',
      '-o',
      '-',
      '${app.path}/Contents/Info.plist',
    ]);
    final value = jsonDecode(plist.stdout.toString());
    return (
      release: value is Map && value['CFBundleShortVersionString'] is String
          ? value['CFBundleShortVersionString'] as String
          : '未知版本',
      build: value is Map && value['CFBundleVersion'] is String
          ? value['CFBundleVersion'] as String
          : 'unknown',
    );
  }

  // This is an installation metadata snapshot, not a package integrity check.
  Future<_Manifest> _inventory(Directory app) async {
    final canonical = await app.resolveSymbolicLinks();
    if (canonical != app.absolute.path) {
      throw const OmlxException('oMLX app 根路径不能是链接');
    }
    final executable = File('${app.path}/Contents/MacOS/omlx-cli');
    final stat = await executable.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw const OmlxException('oMLX 启动文件缺失');
    }
    return _Manifest(
      sha256
          .convert(
            utf8.encode(
              'omlx-cli:${stat.size}:${stat.modified.microsecondsSinceEpoch}',
            ),
          )
          .toString(),
      1,
      stat.size,
    );
  }

  Future<void> _bundleOwnership(Directory app) async {
    final uid = await _uid();
    await _ancestors(app.path, uid, sticky: true);
    final paths = <String>[app.path];
    await for (final entry in app.list(recursive: true, followLinks: false)) {
      if (await FileSystemEntity.type(entry.path, followLinks: false) !=
          FileSystemEntityType.link) {
        paths.add(entry.path);
      }
    }
    for (var index = 0; index < paths.length; index += 200) {
      final batch = paths.sublist(
        index,
        index + 200 > paths.length ? paths.length : index + 200,
      );
      final result = await _run('/usr/bin/stat', ['-f', _statFields, ...batch]);
      final lines = result.stdout.toString().trim().split('\n');
      if (lines.length != batch.length) {
        throw const OmlxException('oMLX 资源所有权证据不完整');
      }
      for (final line in lines) {
        final fields = line.split(':');
        final owner = fields.length == 4 ? int.tryParse(fields[0]) : null;
        final mode = fields.length == 4
            ? int.tryParse(fields[2], radix: 8)
            : null;
        if (owner == null ||
            mode == null ||
            mode & 0x12 != 0 ||
            ((owner != uid && owner != 0) && mode & 0x80 != 0)) {
          throw const OmlxException('oMLX 资源可由其他本地用户修改');
        }
      }
      // ACL presence is rejected rather than guessing group membership/deny order.
      final acl = await _run('/bin/ls', ['-lde', ...batch]);
      final aclLines = acl.stdout.toString().trim().split('\n');
      if (aclLines.length != batch.length ||
          aclLines.any(
            (line) => !RegExp(r'^[d-][rwxstST-]{9}[@]?\s').hasMatch(line),
          )) {
        throw const OmlxException('oMLX 资源 ACL 存在或无法解析');
      }
    }
  }

  Future<ProcessResult> _python(
    Directory app,
    Directory cwd,
    String executable,
    List<String> arguments, {
    bool optionalHelp = false,
  }) async {
    await _builderGate();
    await _safeDirectory(cwd.path, await _uid(), private: true);
    await _bundleOwnership(app);
    // Full-bundle ownership enumeration can be slow; make the baked-path check
    // again immediately before each launch, not only before that enumeration.
    await _builderGate();
    final resources = '${app.path}/Contents/Resources';
    try {
      return await _run(
        executable,
        arguments,
        timeout: Duration(
          seconds: optionalHelp
              ? 10
              : executable.endsWith('/omlx-cli')
              ? 60
              : 120,
        ),
        cwd: cwd.path,
        env: {
          'HOME': cwd.path,
          'TMPDIR': cwd.path,
          'PYTHONNOUSERSITE': '1',
          'PYTHONDONTWRITEBYTECODE': '1',
          if (executable.endsWith('/python3'))
            'PYTHONHOME': '$resources/Python/cpython-3.11',
          if (executable.endsWith('/python3'))
            'PYTHONPATH':
                '$resources:$resources/Python/framework-mlx-base/lib/python3.11/site-packages',
        },
      );
    } catch (_) {
      if (!optionalHelp) rethrow;
      // Only optional command I/O is soft. All private builder/ownership guards
      // above and the inspection's identity/content gates remain mandatory.
      return ProcessResult(0, 1, '', '');
    }
  }

  Future<OmlxReceipt> _readParametersImpl(
    Directory app, {
    OmlxReceipt? previousReceipt,
  }) => _serial(
    (epoch) => _readParameters(app, epoch, previousReceipt: previousReceipt),
  );

  Future<OmlxReceipt> _readParameters(
    Directory app,
    int epoch, {
    OmlxReceipt? previousReceipt,
  }) async {
    final metadata = await _inspect(app, epoch);
    final receipt = app.path == bundle.path
        ? (_state.receipt ?? metadata)
        : metadata;
    final cwd = await _privateDirectory('.inspect-');
    try {
      final help = await _python(
        app,
        cwd,
        '${app.path}/Contents/MacOS/omlx-cli',
        ['serve', '--help'],
        optionalHelp: true,
      );
      _check(epoch);
      final observed = OmlxReceipt(
        releaseLabel: receipt.releaseLabel,
        build: receipt.build,
        bundleManifestSha256: receipt.bundleManifestSha256,
        entries: receipt.entries,
        sizeBytes: receipt.sizeBytes,
        runtimeIdentity: receipt.runtimeIdentity,
        dmgSha256: receipt.dmgSha256,
        parameterRecognition:
            help.exitCode == 0 &&
                '${help.stdout}\n${help.stderr}'.length <= 512 * 1024
            ? EngineParameterRecognition.fromHelp(
                '${help.stdout}\n${help.stderr}',
                family: EngineFamily.omlx,
                version: receipt.releaseLabel,
                executablePath: '${app.path}/Contents/MacOS/omlx-cli',
                contentFingerprint: receipt.bundleManifestSha256,
                previous: previousReceipt?.parameterRecognition,
              )
            : (previousReceipt?.parameterRecognition ??
                      receipt.parameterRecognition ??
                      metadata.parameterRecognition ??
                      EngineParameterRecognition.builtIn(
                        family: EngineFamily.omlx,
                        version: receipt.releaseLabel,
                        executablePath: '${app.path}/Contents/MacOS/omlx-cli',
                        contentFingerprint: receipt.bundleManifestSha256,
                      ))
                  .withReadFailure(
                    version: receipt.releaseLabel,
                    notice: '本次帮助读取失败；保留原配置，由实际启动报告结果。',
                  ),
      );
      if (app.path == bundle.path &&
          _state.status == OmlxInstallationStatus.installed) {
        _set(
          OmlxState(
            status: OmlxInstallationStatus.installed,
            receipt: observed,
          ),
        );
      }
      return observed;
    } finally {
      if (await cwd.resolveSymbolicLinks() != cwd.path) {
        _inspectionResiduals.add(cwd.path);
        _set(
          const OmlxState(
            status: OmlxInstallationStatus.failed,
            error: 'oMLX 参数读取目录发生变化，保留现场',
          ),
        );
        throw const OmlxException('oMLX 参数读取目录发生变化，保留现场');
      }
      await cwd.delete(recursive: true);
    }
  }

  Future<OmlxReceipt> _inspect(
    Directory app,
    int epoch, {
    String? dmgSha256,
    EngineParameterRecognition? previousRecognition,
  }) async {
    _check(epoch);
    final snapshot = await _inventory(app);
    final identity = await _signature(app);
    _check(epoch);
    return OmlxReceipt(
      releaseLabel: identity.release,
      build: identity.build,
      bundleManifestSha256: snapshot.digest,
      entries: snapshot.entries,
      sizeBytes: snapshot.bytes,
      dmgSha256: dmgSha256,
      parameterRecognition:
          previousRecognition ??
          EngineParameterRecognition.builtIn(
            family: EngineFamily.omlx,
            version: identity.release,
            executablePath: '${app.path}/Contents/MacOS/omlx-cli',
            contentFingerprint: snapshot.digest,
          ),
      runtimeIdentity: const OmlxRuntimeIdentity(
        python: 'unknown',
        architecture: 'arm64',
      ),
    );
  }

  Future<OmlxReceipt> _inspectLinkedImpl(
    Directory app, {
    OmlxReceipt? previousReceipt,
  }) => _serial((epoch) async {
    try {
      if (previousReceipt == null) {
        return await _readParameters(app.absolute, epoch);
      }
      return await _inspect(
        app.absolute,
        epoch,
        previousRecognition: previousReceipt.parameterRecognition,
      );
    } on OmlxException {
      rethrow;
    } catch (_) {
      throw const OmlxException('oMLX 完整 app 验证失败；原生输出已丢弃');
    }
  });

  /// Unlink/removal rechecks content without launching the foreign application.
  Future<String> _linkedDigestImpl(Directory app) => _serial((epoch) async {
    try {
      final result = await _inventory(app);
      _check(epoch);
      return result.digest;
    } catch (_) {
      throw const OmlxException('oMLX 关联 app 内容无法重新确认');
    }
  });

  Future<void> _redownloadImpl({File? verifiedArtifact}) async {
    assertRemovable();
    if (_redownloading) throw const OmlxException('oMLX 正在重新下载');
    _redownloading = true;
    try {
      if (await _versionDirectory.exists()) {
        final receipt = _state.receipt;
        if (receipt == null) throw const OmlxException('无法确认重新下载目录的归属');
        await _ownedRemovalRange(receipt);
      }
      await redownloadEngine(
        _versionDirectory,
        () => install(verifiedArtifact: verifiedArtifact),
      );
    } catch (_) {
      await refreshInstallation();
      rethrow;
    } finally {
      _redownloading = false;
    }
  }

  Future<void> _installImpl({File? verifiedArtifact}) => _serial((epoch) async {
    final cancellation = DecisionCancellation();
    _downloadCancellation = cancellation;
    Directory? work;
    String? ownedDevice;
    bool detached = false;
    bool attachAttempted = false;
    bool published = false;
    _Manifest? publishedManifest;
    final publishedMetadata = <String, String>{};
    if (_state.residualDirectory != null || _state.ownedDevice != null) {
      throw const OmlxException('oMLX 清理残留尚未解决，禁止新安装');
    }
    _set(const OmlxState(status: OmlxInstallationStatus.installing));
    _installProgress(EngineInstallPhase.downloading, 0);
    try {
      // Existence is lexical, including dangling symlinks; never overwrite.
      if (await FileSystemEntity.type(
            _versionDirectory.path,
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        throw const OmlxException('oMLX 目标已存在，请验证或移除后重试');
      }
      if (verifiedArtifact != null) await _verifyArtifact(verifiedArtifact);
      work = await _privateDirectory('.install-');
      final artifact = verifiedArtifact ?? File('${work.path}/official.dmg');
      if (verifiedArtifact == null) {
        if (io case OmlxProgressiveDownload downloader) {
          final clock = Stopwatch()..start();
          await downloader.downloadWithProgress(
            release.url,
            artifact,
            cancellation: cancellation,
            onProgress: (bytes) => _installProgress(
              EngineInstallPhase.downloading,
              bytes,
              bytesPerSecond:
                  bytes *
                  Duration.microsecondsPerSecond /
                  max(1, clock.elapsedMicroseconds),
            ),
          );
        } else {
          await io.download(release.url, artifact);
        }
      }
      _installProgress(EngineInstallPhase.verifying, await artifact.length());
      await _verifyArtifact(
        artifact,
      ); // Even a preverified artifact is rehashed here.
      _check(epoch);
      _installProgress(
        EngineInstallPhase.unpacking,
        installationProgress!.received,
      );
      final mount = await Directory('${work.path}/readonly-mount').create();
      attachAttempted = true;
      final ProcessResult attach;
      try {
        attach = await _run('/usr/bin/hdiutil', [
          'attach',
          '-readonly',
          '-nobrowse',
          '-noautoopen',
          '-plist',
          '-mountpoint',
          mount.path,
          artifact.path,
        ]);
      } on OmlxException {
        // A command that failed cleanly with nothing mounted leaves no
        // ownership to prove, so the work directory can be removed normally.
        // A timeout or any other failure keeps the conservative residue path.
        if (await _isEmptyDirectory(mount)) attachAttempted = false;
        rethrow;
      }
      final attachment = await _plist(attach.stdout.toString());
      final entities = attachment['system-entities'];
      if (entities is! List) throw const OmlxException('oMLX 挂载所有权不明确，保留现场');
      final disks = entities
          .whereType<Map>()
          .map((e) => e['dev-entry'])
          .whereType<String>()
          .toSet();
      final mounted = entities
          .whereType<Map>()
          .where((e) => e['mount-point'] == mount.path)
          .toList();
      if (mounted.length != 1) throw const OmlxException('oMLX 挂载位置不明确，保留现场');
      final info = await _diskInfo(mount.path);
      final stores = info['APFSPhysicalStores'];
      if (info['MountPoint'] != mount.path ||
          info['BusProtocol'] != 'Disk Image' ||
          info['Writable'] != false ||
          stores is! List ||
          stores.length != 1 ||
          stores[0] is! Map) {
        throw const OmlxException('oMLX 只读挂载身份验证失败，保留现场');
      }
      final store = stores[0]['APFSPhysicalStore'];
      if (store is! String || !RegExp(r'^disk[0-9]+s[0-9]+$').hasMatch(store)) {
        throw const OmlxException('oMLX 物理设备身份无效');
      }
      final device = '/dev/${store.replaceFirst(RegExp(r's[0-9]+$'), '')}';
      if (!disks.contains(device)) {
        throw const OmlxException('oMLX 物理设备不属于当前挂载');
      }
      final deviceInfo = await _diskInfo(device);
      if (deviceInfo['DeviceNode'] != device ||
          deviceInfo['WholeDisk'] != true ||
          deviceInfo['BusProtocol'] != 'Disk Image') {
        throw const OmlxException('oMLX 整盘身份验证失败');
      }
      ownedDevice = device;
      _check(epoch);
      final source = Directory('${mount.path}/oMLX.app');
      await _signature(source);
      final sourceInventory = await _inventory(source);
      final staging = await Directory('${work.path}/staging').create();
      final copied = Directory('${staging.path}/oMLX.app');
      await _run('/usr/bin/ditto', [
        '--rsrc',
        '--extattr',
        '--acl',
        source.path,
        copied.path,
      ], timeout: const Duration(seconds: 180));
      if ((await _inventory(copied)).bytes != sourceInventory.bytes) {
        throw const OmlxException('oMLX 启动文件复制未完成');
      }
      // The official bundle ships group-writable CPython entries; only this
      // owned private copy is normalized, never ancestors or user paths.
      // _inspect below re-verifies manifest, signature and ownership on the
      // normalized bytes before any Python launch.
      await _run('/bin/chmod', [
        '-R',
        'go-w',
        copied.path,
      ], timeout: const Duration(seconds: 180));
      await _inspect(copied, epoch, dmgSha256: release.sha256);
      // No publication while an owned device still needs cleanup.
      await _detach(device, mount.path);
      detached = true;
      _check(epoch);
      if (await FileSystemEntity.type(
            _versionDirectory.path,
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        throw const OmlxException('oMLX 发布目标发生变化');
      }
      publishedManifest = await _inventory(copied);
      await staging.rename(_versionDirectory.path);
      published = true;
      final receipt = await _inspect(bundle, epoch, dmgSha256: release.sha256);
      final temporary = File('${_marker.path}.tmp');
      final metadata = jsonEncode({'schema': 1, 'receipt': receipt.toJson()});
      await temporary.writeAsString(metadata, flush: true);
      publishedMetadata[temporary.path] = metadata;
      await temporary.rename(_marker.path);
      publishedMetadata.remove(temporary.path);
      publishedMetadata[_marker.path] = metadata;
      _check(epoch);
      _set(
        OmlxState(status: OmlxInstallationStatus.installed, receipt: receipt),
      );
    } catch (_) {
      _set(
        const OmlxState(
          status: OmlxInstallationStatus.failed,
          error: 'oMLX 安装未完成；没有模型运行能力或 Ready 证明',
        ),
      );
      // Only undo a publication created by this operation with unchanged app bytes.
      if (published && publishedManifest != null) {
        try {
          if (await _versionDirectory.resolveSymbolicLinks() !=
                  _versionDirectory.path ||
              (await _inventory(bundle)).digest != publishedManifest.digest) {
            throw const OmlxException('oMLX 发布后内容变化，保留现场');
          }
          final entries = await _versionDirectory
              .list(followLinks: false)
              .toList();
          final owned = {bundle.path, ...publishedMetadata.keys};
          if (entries.length != owned.length ||
              entries.any((entry) => !owned.contains(entry.path))) {
            throw const OmlxException('oMLX 发布目录含未拥有文件，保留现场');
          }
          for (final entry in publishedMetadata.entries) {
            if (await FileSystemEntity.type(entry.key, followLinks: false) !=
                    FileSystemEntityType.file ||
                await File(entry.key).readAsString() != entry.value) {
              throw const OmlxException('oMLX 发布收据发生变化，保留现场');
            }
          }
          await _versionDirectory.delete(recursive: true);
        } catch (_) {
          _set(
            OmlxState(
              status: OmlxInstallationStatus.failed,
              error: 'oMLX 发布清理未完成',
              residualDirectory: _versionDirectory.path,
            ),
          );
        }
      }
      throw const OmlxException('oMLX 安装验证失败或取消；原生输出已丢弃');
    } finally {
      if (ownedDevice != null && !detached) {
        try {
          await _detach(ownedDevice, '${work!.path}/readonly-mount');
          detached = true;
        } catch (_) {
          _set(
            OmlxState(
              status: OmlxInstallationStatus.failed,
              error: 'oMLX 自有设备清理未完成',
              ownedDevice: ownedDevice,
              residualDirectory: work?.path,
            ),
          );
        }
      }
      // Unknown mount ownership: never detach guesses or delete its mountpoint.
      if (work != null) {
        if ((attachAttempted && ownedDevice == null) ||
            (ownedDevice != null && !detached)) {
          _set(
            OmlxState(
              status: OmlxInstallationStatus.failed,
              error: 'oMLX 挂载残留需人工确认',
              ownedDevice: ownedDevice,
              residualDirectory: work.path,
            ),
          );
        } else {
          try {
            if (await work.resolveSymbolicLinks() != work.path) {
              throw const OmlxException('oMLX 自有目录发生变化');
            }
            await work.delete(recursive: true);
          } catch (_) {
            _inspectionResiduals.add(
              work.path,
            ); // No active/ambiguous mount reaches this branch.
            _set(
              OmlxState(
                status: OmlxInstallationStatus.failed,
                error: 'oMLX 自有目录清理未完成',
                residualDirectory: work.path,
              ),
            );
          }
        }
      }
      _downloadCancellation = null;
      _installProgress(
        _state.status == OmlxInstallationStatus.installed
            ? EngineInstallPhase.complete
            : cancellation.isCancelled
            ? EngineInstallPhase.cancelled
            : EngineInstallPhase.failed,
        installationProgress?.received ?? 0,
        error: _state.error,
      );
    }
  });
  Future<void> _verifyArtifact(File artifact) async {
    if (await artifact.length() != release.sizeBytes ||
        (await sha256.bind(artifact.openRead()).first).toString() !=
            release.sha256) {
      throw const OmlxException('oMLX 官方 DMG 摘要或大小不符');
    }
  }

  Future<Map<String, Object?>> _diskInfo(String device) async {
    final result = await _run('/usr/sbin/diskutil', ['info', '-plist', device]);
    return _plist(result.stdout.toString());
  }

  Future<void> _detach(String device, String mountPath) async {
    final mounted = await _diskInfo(mountPath);
    final stores = mounted['APFSPhysicalStores'];
    if (mounted['MountPoint'] != mountPath ||
        mounted['BusProtocol'] != 'Disk Image' ||
        mounted['Writable'] != false ||
        stores is! List ||
        stores.length != 1 ||
        stores[0] is! Map ||
        stores[0]['APFSPhysicalStore'] is! String ||
        !RegExp(r'^disk[0-9]+s[0-9]+$')
            .hasMatch(stores[0]['APFSPhysicalStore'] as String) ||
        '/dev/${(stores[0]['APFSPhysicalStore'] as String).replaceFirst(RegExp(r's[0-9]+$'), '')}' !=
            device) {
      throw const OmlxException('oMLX 自有挂载与整盘关联已变化，拒绝卸载');
    }
    final info = await _diskInfo(device);
    if (info['DeviceNode'] != device ||
        info['WholeDisk'] != true ||
        info['BusProtocol'] != 'Disk Image') {
      throw const OmlxException('oMLX 待卸载自有整盘身份发生变化');
    }
    await _run('/usr/bin/hdiutil', [
      'detach',
      device,
    ], timeout: const Duration(seconds: 60));
  }

  Future<void> _refreshInstallationImpl() => _serial((epoch) async {
    // A metadata refresh must not erase unresolved device/directory ownership.
    if (_state.residualDirectory != null || _state.ownedDevice != null) return;
    if (await FileSystemEntity.type(
          _versionDirectory.path,
          followLinks: false,
        ) ==
        FileSystemEntityType.notFound) {
      _set(const OmlxState(status: OmlxInstallationStatus.notInstalled));
      return;
    }
    try {
      final marker = jsonDecode(await _marker.readAsString());
      if (marker is! Map || marker['schema'] != 1) {
        throw const OmlxException('oMLX 收据无效');
      }
      final expected = OmlxReceipt.fromJson(marker['receipt']);
      if (!await File('${bundle.path}/Contents/MacOS/omlx-cli').exists()) {
        throw const OmlxException('oMLX 启动文件缺失');
      }
      final actual = expected;
      _set(
        OmlxState(status: OmlxInstallationStatus.installed, receipt: actual),
      );
    } catch (_) {
      _set(
        const OmlxState(
          status: OmlxInstallationStatus.failed,
          error: 'oMLX 安装未通过重新验证；保留原有内容',
        ),
      );
    }
  });
  Future<void> _ownedRemovalRange(
    OmlxReceipt expected, {
    Directory? versionDirectory,
  }) async {
    final directory = versionDirectory ?? _versionDirectory;
    final ownedBundle = Directory('${directory.path}/oMLX.app');
    final marker = File('${directory.path}/installation.json');
    final finderMetadata = File('${directory.path}/.DS_Store');
    try {
      if (await directory.parent.resolveSymbolicLinks() !=
              await installationDirectory.resolveSymbolicLinks() ||
          await directory.resolveSymbolicLinks() != directory.path) {
        throw const OmlxException('oMLX 受管目录身份发生变化');
      }
      final entries = await directory.list(followLinks: false).toList();
      if ((entries.length != 2 && entries.length != 3) ||
          entries.any(
            (e) =>
                e.path != ownedBundle.path &&
                e.path != marker.path &&
                e.path != finderMetadata.path,
          ) ||
          (entries.length == 3 &&
              (await FileSystemEntity.type(
                        finderMetadata.path,
                        followLinks: false,
                      ) !=
                      FileSystemEntityType.file ||
                  await finderMetadata.length() > 65536)) ||
          await FileSystemEntity.type(marker.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await marker.length() > 65536) {
        throw const OmlxException('oMLX 删除范围含未拥有文件或收据链接');
      }
      final value = jsonDecode(await marker.readAsString());
      if (value is! Map ||
          value.length != 2 ||
          value['schema'] != 1 ||
          value['receipt'] is! Map ||
          (value['receipt'] as Map).length != expected.toJson().length ||
          jsonEncode(OmlxReceipt.fromJson(value['receipt']).toJson()) !=
              jsonEncode(expected.toJson())) {
        throw const OmlxException('oMLX 删除收据发生变化');
      }
    } on OmlxException {
      rethrow;
    } catch (_) {
      throw const OmlxException('oMLX 删除范围无法安全确认');
    }
  }

  Future<OmlxRemovalPlan> _prepareRemovalImpl() => _serial((epoch) async {
    assertRemovable();
    if (_state.status != OmlxInstallationStatus.installed ||
        _state.receipt == null ||
        _state.residualDirectory != null ||
        _state.ownedDevice != null) {
      throw const OmlxException('oMLX 未通过验证或存在清理残留');
    }
    await _ownedRemovalRange(_state.receipt!);
    final current = await _inventory(bundle);
    _check(epoch);
    return OmlxRemovalPlan._(
      this,
      _state.receipt!,
      bundle.path,
      current.digest,
    );
  });
  Future<void> _removeInstallationImpl(
    OmlxRemovalPlan plan, {
    required bool confirmed,
  }) => _serial((epoch) async {
    if (!confirmed) return;
    assertRemovable();
    if (!identical(plan._owner, this) ||
        plan.bundlePath != bundle.path ||
        _state.receipt?.bundleManifestSha256 !=
            plan.receipt.bundleManifestSha256 ||
        _state.residualDirectory != null ||
        _state.ownedDevice != null ||
        (await _inventory(bundle)).digest != plan._snapshot) {
      throw const OmlxException('oMLX 删除计划已失效或不属于当前安装');
    }
    await _ownedRemovalRange(plan.receipt);
    _check(epoch);
    final canonical = await _versionDirectory.resolveSymbolicLinks();
    if (canonical != _versionDirectory.path) {
      throw const OmlxException('oMLX 删除目录发生变化');
    }
    await _versionDirectory.delete(recursive: true);
    _set(const OmlxState(status: OmlxInstallationStatus.notInstalled));
  });

  /// Removes a previously planned managed version only after a different
  /// version has been installed and its release selection has been committed.
  Future<void> _removeSupersededInstallationImpl(
    OmlxRemovalPlan plan, {
    Set<String> protectedPaths = const {},
  }) => _serial((epoch) async {
    assertRemovable();
    final oldBundle = Directory(plan.bundlePath);
    final oldDirectory = oldBundle.parent;
    if (!identical(plan._owner, this) ||
        oldBundle.path != '${oldDirectory.path}/oMLX.app' ||
        oldDirectory.path == _versionDirectory.path ||
        _state.status != OmlxInstallationStatus.installed ||
        _state.receipt == null ||
        _state.residualDirectory != null ||
        _state.ownedDevice != null) {
      throw const OmlxException('oMLX 新旧安装状态无法确认，保留旧版本');
    }
    await _ownedRemovalRange(_state.receipt!);
    await _ownedRemovalRange(plan.receipt, versionDirectory: oldDirectory);
    if ((await _inventory(oldBundle)).digest != plan._snapshot) {
      throw const OmlxException('oMLX 旧安装已变化，保留旧版本');
    }
    for (final path in protectedPaths) {
      var canonical = path;
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        try {
          canonical = await Directory(path).resolveSymbolicLinks();
        } catch (_) {
          throw const OmlxException('oMLX 关联目录无法核验，保留旧版本');
        }
      }
      if (canonical == oldDirectory.path ||
          canonical.startsWith('${oldDirectory.path}/') ||
          canonical == '/' ||
          oldDirectory.path.startsWith(
            '${canonical.replaceFirst(RegExp(r'/$'), '')}/',
          )) {
        throw const OmlxException('oMLX 旧版本仍被关联，保留旧版本');
      }
    }
    final openFiles = await io.run('/usr/sbin/lsof', [
      '-n',
      '-P',
      '-F',
      'p',
      '+D',
      oldDirectory.path,
    ], timeout: const Duration(seconds: 60));
    if (openFiles.exitCode != 1 ||
        openFiles.stdout.toString().trim().isNotEmpty ||
        openFiles.stderr.toString().trim().isNotEmpty) {
      throw const OmlxException('oMLX 旧版本仍被使用或无法确认，保留旧版本');
    }
    _check(epoch);
    assertRemovable();
    await _ownedRemovalRange(plan.receipt, versionDirectory: oldDirectory);
    if ((await _inventory(oldBundle)).digest != plan._snapshot) {
      throw const OmlxException('oMLX 旧安装已变化，保留旧版本');
    }
    await oldDirectory.delete(recursive: true);
  });
  Future<void> _retryResidualCleanup() async {
    final originallyInspected = Set<String>.of(_inspectionResiduals);
    for (final path in originallyInspected) {
      try {
        final directory = Directory(path);
        final parent = await directory.parent.resolveSymbolicLinks();
        if (parent != await installationDirectory.resolveSymbolicLinks()) {
          throw const OmlxException('oMLX 清理父目录变化');
        }
        await _ancestors(parent, await _uid(), sticky: true);
        if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          if (await directory.resolveSymbolicLinks() != path) {
            throw const OmlxException('oMLX 清理目录变为链接');
          }
          await _safeDirectory(path, await _uid(), private: true);
          await directory.delete(recursive: true);
        }
        _inspectionResiduals.remove(path);
      } catch (_) {
        throw const OmlxException('oMLX 私有检查残留无法安全清理');
      }
    }
    var clearedDevice = false;
    var remaining = _state.residualDirectory;
    if (originallyInspected.contains(remaining)) remaining = null;
    if (_state.ownedDevice != null && remaining != null) {
      try {
        final work = Directory(remaining);
        if (await work.resolveSymbolicLinks() != work.path ||
            await work.parent.resolveSymbolicLinks() !=
                await installationDirectory.resolveSymbolicLinks()) {
          throw const OmlxException('oMLX 自有挂载目录变化');
        }
        await _safeDirectory(work.path, await _uid(), private: true);
        await _detach(_state.ownedDevice!, '${work.path}/readonly-mount');
        // Record successful detach before a directory-cleanup failure.
        _set(
          OmlxState(
            status: OmlxInstallationStatus.failed,
            error: 'oMLX 自有目录待清理',
            residualDirectory: remaining,
          ),
        );
        _inspectionResiduals.add(work.path);
        await work.delete(recursive: true);
        _inspectionResiduals.remove(work.path);
        remaining = null;
        clearedDevice = true;
      } catch (_) {
        throw const OmlxException('oMLX 自有挂载残留无法安全清理');
      }
    }
    if (remaining != null || _state.ownedDevice != null) {
      throw const OmlxException('oMLX 挂载所有权不明确或目录清理未完成；保留现场');
    }
    if (originallyInspected.isNotEmpty || clearedDevice) {
      _set(
        const OmlxState(
          status: OmlxInstallationStatus.failed,
          error: 'oMLX 残留已清理；安装需重新验证',
        ),
      );
    }
  }
}
