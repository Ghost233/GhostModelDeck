part of 'splash_engine.dart';

extension _SplashEngineBinding on SplashEngine {
  Future<SplashModelBinding> _bindModelImpl(
    String artifactId,
    Directory candidate,
  ) => _serial(() async {
    if (_shuttingDown) throw const SplashEngineException('Splash正在退出');
    final binding = await _readBinding(artifactId, candidate);
    _preparing.add(binding);
    try {
      await _syncUses();
      await _assertInstallation();
      await saveBinding(binding);
      _bindings[artifactId] = binding;
      return binding;
    } finally {
      _preparing.remove(binding);
      await _syncUses();
    }
  });

  Future<SplashModelBinding> _prepareModelBindingImpl(
    String artifactId, {
    Directory? previous,
    EngineLaunchConfiguration? configuration,
    DecisionCancellation? cancellation,
  }) async => _prepareBindingWithLease(
    artifactId,
    previous: previous,
    configuration: configuration ?? configurationFor(artifactId),
    cancellation: cancellation,
  );

  Future<SplashModelBinding> _prepareBindingWithLease(
    String artifactId, {
    Directory? previous,
    required EngineLaunchConfiguration configuration,
    DecisionCancellation? cancellation,
    bool forStart = false,
  }) {
    if (_shuttingDown || _admissionHolds > 0) {
      return Future.error(const SplashEngineException('Splash准备准入已关闭'));
    }
    if (cancellation?.isCancelled ?? false) {
      return Future.error(const SplashEngineException('Splash 模型准备已取消'));
    }
    if (configuration.family != EngineFamily.splash) {
      return Future.error(const SplashEngineException('Splash配置family不符'));
    }
    final epoch = _startEpoch;
    final operation = _withPreparationLease(artifactId, configuration, (
      projectors,
    ) async {
      final binding = await _prepareBindingRequest(
        artifactId,
        previous: previous,
        configuration: configuration,
        projectors: projectors,
        cancellation: cancellation,
      );
      if (_shuttingDown ||
          epoch != _startEpoch ||
          (cancellation?.isCancelled ?? false)) {
        throw const SplashEngineException('Splash 模型准备已取消');
      }
      if (forStart) {
        _preparing.add(binding);
        try {
          await _syncUses();
        } catch (_) {
          _preparing.remove(binding);
          rethrow;
        }
      }
      return binding;
    });
    return _preparations.track(operation);
  }

  Future<void> _awaitPreparationJobs() => _preparations.drainAll();

  Future<SplashModelBinding> _withPreparationLease(
    String artifactId,
    EngineLaunchConfiguration configuration,
    Future<SplashModelBinding> Function(List<String> projectors) prepare,
  ) async {
    final asset = library.state.artifacts
        .where((asset) => asset.id == artifactId)
        .singleOrNull;
    if (asset == null) {
      throw const SplashEngineException('模型不在当前模型库中');
    }
    final owner = Object();
    final paths = {for (final file in asset.files) file.realPath};
    await useRegistry.update(owner, paths);
    try {
      final projectors = await splashProjectorCandidates(
        asset,
        configuration.splashVision,
      );
      for (final projector in projectors) {
        paths.add(await File(projector).resolveSymbolicLinks());
      }
      final draft = configuration.drafter;
      if (draft?.enabled == true && draft?.path != null) {
        final directory = Directory(draft!.path!);
        if (await directory.exists()) {
          await for (final entry in directory.list(followLinks: false)) {
            if (entry is File || entry is Link) {
              paths.add(entry.path);
            }
          }
        }
      }
      await useRegistry.update(owner, paths);
      return await prepare(projectors);
    } finally {
      await useRegistry.update(owner, const []);
    }
  }

  Future<SplashModelBinding> _prepareBindingRequest(
    String artifactId, {
    Directory? previous,
    required EngineLaunchConfiguration configuration,
    required List<String> projectors,
    DecisionCancellation? cancellation,
  }) async {
    if (cancellation?.isCancelled ?? false) {
      throw const SplashEngineException('Splash 模型准备已取消');
    }
    final recorded = _bindings[artifactId];
    if (recorded != null) {
      final manifest = File('${recorded.assembly.path}/model.json');
      if (await manifest.exists() &&
          _object(
                jsonDecode(await manifest.readAsString()),
                'Splash assembly',
              )['model'] !=
              recorded.assemblyModel) {
        throw const SplashEngineException('Splash 模型身份已变化');
      }
      for (final role in recorded.roles.entries.where(
        (entry) => entry.key.startsWith('target/'),
      )) {
        final target = File('${recorded.assembly.path}/${role.key}');
        if (await target.exists() &&
            await target.resolveSymbolicLinks() != role.value) {
          throw const SplashEngineException('Splash 主模型引用已变化');
        }
      }
    }
    final selected = configuration;
    final hint = previous ?? recorded?.assembly;
    final key = jsonEncode([
      _drafterKey(artifactId, selected),
      hint?.path,
      projectors,
    ]);
    final shared = _modelPreparations.putIfAbsent(key, () {
      final token = DecisionCancellation();
      late final Future<SplashModelBinding> work;
      work = _prepareModelBinding(
        artifactId,
        hint,
        selected,
        projectors,
        cancellation: token,
      );
      return _SharedSplashPreparation(work, token);
    });
    shared.waiters++;
    var released = false;
    void releaseWaiter() {
      if (released) return;
      released = true;
      if (--shared.waiters <= 0) shared.cancellation.cancel();
    }

    final remove = cancellation?.listen(releaseWaiter);
    try {
      final binding = await shared.future;
      if (cancellation?.isCancelled ?? false) {
        throw const SplashEngineException('Splash 模型准备已取消');
      }
      // Concurrent starts share metadata work, but own separate file-use leases.
      return SplashModelBinding.fromJson(binding.toJson());
    } catch (error) {
      if (error is SplashEngineException) rethrow;
      if (error is StateError &&
          (_shuttingDown || (cancellation?.isCancelled ?? false))) {
        throw const SplashEngineException('Splash 模型准备已取消');
      }
      rethrow;
    } finally {
      remove?.call();
      releaseWaiter();
      if (identical(_modelPreparations[key], shared)) {
        _modelPreparations.remove(key);
      }
    }
  }

  Future<SplashModelBinding> _prepareModelBinding(
    String artifactId,
    Directory? previous,
    EngineLaunchConfiguration configuration,
    List<String> projectors, {
    DecisionCancellation? cancellation,
  }) async {
    final key = _drafterKey(artifactId, configuration);
    _drafterChecks[key] = const DrafterCheck();
    _publish();
    try {
      final asset = library.state.artifacts
          .where((asset) => asset.id == artifactId)
          .singleOrNull;
      if (asset == null) throw const SplashEngineException('模型不在当前模型库中');
      await _assertInstallation();
      if (await File('${_installation.root.path}/install/local.py').exists()) {
        // Linked engines may have been upgraded in place since help was saved.
        // Read directly here: the public readParameters entry serializes starts.
        final current = await SplashEngine.inspectInstallation(
          _installation.root,
          io: io,
          readParameters: true,
        );
        if (current.helpError == null && current.recognition.hasObservedHelp) {
          _installation = current;
        }
      }
      final directory = await prepareSplashModel(
        io: io,
        python: _installation.python,
        engine: _installation.root,
        root: modelDirectory,
        artifact: asset,
        previous: previous,
        drafter: configuration.drafter,
        nativeBinary: _installation.nativeBinary,
        configuration: configuration,
        recognition: _installation.recognition,
        projectors: projectors,
        cancellation: cancellation,
        startForCancellation: io is NativeSplashProcessIO,
        signalGroup: io.signalOwnedGroup,
      );
      final binding = await _readBinding(artifactId, directory);
      if (binding.hasVision != configuration.splashVision.enabled) {
        throw const SplashEngineException('Splash 实际准备的视觉组件与实例配置不符');
      }
      final draftConfig = binding.roles['draft/config.json'];
      final requested = configuration.drafter;
      if (requested != null && requested.enabled != (draftConfig != null)) {
        throw const SplashEngineException('Splash drafter 实际绑定与请求开关不符');
      }
      String? type;
      if (draftConfig != null) {
        if (requested != null &&
            (requested.path == null ||
                await Directory(requested.path!).resolveSymbolicLinks() !=
                    File(draftConfig).parent.path)) {
          throw const SplashEngineException('Splash drafter 实际来源与选择目录不符');
        }
        final draft = _object(
          jsonDecode(await File(draftConfig).readAsString()),
          'drafter config',
        );
        final architectures = draft['architectures'];
        if (architectures is List && architectures.every((v) => v is String)) {
          type = architectures.join(', ');
        }
      }
      _drafterChecks[key] = DrafterCheck(
        stage: draftConfig == null
            ? DrafterStage.disabled
            : DrafterStage.prepared,
        source: draftConfig == null ? null : File(draftConfig).parent.path,
        type: type,
      );
      return binding;
    } catch (error) {
      _drafterChecks[key] = DrafterCheck(error: error.toString());
      rethrow;
    } finally {
      _publish();
    }
  }

  Future<SplashModelBinding> _readBinding(
    String artifactId,
    Directory candidate,
  ) async {
    final assembly = Directory(await candidate.resolveSymbolicLinks());
    final manifest = File(
      await File('${assembly.path}/model.json').resolveSymbolicLinks(),
    );
    final manifestBytes = await manifest.readAsBytes();
    final manifestText = utf8.decode(manifestBytes);
    final manifestHash = sha256.convert(manifestBytes).toString();
    final row = _object(jsonDecode(manifestText), 'Splash assembly');
    final visionFormat = row['vision_format'];
    final roles = <String, String>{};
    final hashes = <String, String>{};
    final sizes = <String, int>{};
    for (final entry in _object(
      row['files'],
      'Splash assembly files',
    ).entries) {
      if (entry.key.startsWith('/') || entry.key.split('/').contains('..')) {
        throw const SplashEngineException('Splash assembly role路径无效');
      }
      final metadata = _object(entry.value, 'Splash assembly source');
      final path = await File('${assembly.path}/${entry.key}')
          .resolveSymbolicLinks();
      final recordedPath = await File(_path(metadata['path']))
          .resolveSymbolicLinks();
      if (path != recordedPath) {
        throw const SplashEngineException('Splash assembly链接与记录不符');
      }
      final source = File(path);
      final size = await source.length();
      final declared = _string(metadata['digest']);
      if (!RegExp(r'^(?:[a-f0-9]{40}|[a-f0-9]{64})$').hasMatch(declared)) {
        throw const SplashEngineException('Splash source内容身份格式无效');
      }
      roles[entry.key] = path;
      // Keep the assembly author's declaration without rereading model bytes.
      hashes[path] = declared;
      sizes[path] = size;
    }
    roles['model.json'] = manifest.path;
    hashes[manifest.path] = manifestHash;
    sizes[manifest.path] = manifestBytes.length;
    final assets = library.state.artifacts
        .where((asset) => asset.id == artifactId)
        .toList();
    if (assets.length != 1) {
      throw const SplashEngineException('目标模型资产不在当前模型库中或已发生变化，请重新扫描并选择。');
    }
    final asset = assets.single;
    final binding = SplashModelBinding.fromJson({
      'artifact_id': artifactId,
      'assembly': assembly.path,
      'tokenizer': await Directory('${assembly.path}/tokenizer')
          .resolveSymbolicLinks(),
      'native_model': _string(row['model']).startsWith('/')
          ? splashModelName(asset)
          : row['model'],
      'assembly_model': row['model'],
      'family': row['family'],
      'target_format': row['target_format'],
      'source_hashes': hashes,
      'source_sizes': sizes,
      'roles': roles,
    });
    final vision = roles.entries
        .where((entry) => entry.key.startsWith('vision/'))
        .toList();
    if (vision.isEmpty
        ? visionFormat != 'none'
        : (asset.format == 'GGUF'
              ? visionFormat != 'gguf' ||
                    vision.length != 1 ||
                    vision.single.key != 'vision/mmproj.gguf'
              : visionFormat != 'safetensors' ||
                    vision.any((file) => !file.key.endsWith('.safetensors')))) {
      throw const SplashEngineException('Splash 模型装配中的视觉组件无效');
    }
    final weights = asset.files
        .where(
          (file) =>
              file.path.endsWith('.gguf') || file.path.endsWith('.safetensors'),
        )
        .toList();
    final targets = roles.entries
        .where(
          (entry) =>
              entry.key.startsWith('target/') &&
              (entry.key.endsWith('.gguf') ||
                  entry.key.endsWith('.safetensors')),
        )
        .map((entry) => entry.value)
        .toSet();
    final selectedWeights = weights.map((file) => file.realPath).toSet();
    final coveredWeights = {
      ...targets,
      if (visionFormat == 'safetensors') ...vision.map((entry) => entry.value),
    };
    if (targets.isEmpty ||
        !selectedWeights.containsAll(targets) ||
        !coveredWeights.containsAll(selectedWeights)) {
      throw const SplashEngineException('Splash assembly target不是所选模型文件');
    }
    return binding;
  }

  Future<void> _assertInstallation() async {
    try {
      for (final file in [
        _installation.python,
        _installation.nativeBinary,
        File('${_installation.root.path}/server/server.py'),
      ]) {
        if (!await file.exists()) {
          throw SplashEngineException('Splash 文件缺失：${file.path}');
        }
      }
      _installationVerified = true;
      _error = null;
    } catch (error) {
      _installationVerified = false;
      _error = '$error';
      _publish();
      rethrow;
    }
  }
}

Future<SplashInstallation> _inspectSplashInstallation(
  Directory candidate, {
  SplashProcessIO? io,
  bool readParameters = false,
}) async {
  final root = Directory(await candidate.resolveSymbolicLinks());
  final packaged = await File('${root.path}/release.json').exists();
  final python = File(
    '${root.path}/${packaged ? 'python/bin/python3' : '.venv/bin/python'}',
  );
  final native = File(
    '${root.path}/${packaged ? 'engine/splash' : 'build/splash'}',
  );
  for (final file in [
    python,
    native,
    File('${root.path}/server/server.py'),
    File('${root.path}/install/launcher.py'),
  ]) {
    if (!await file.exists()) {
      throw SplashEngineException('Splash文件缺失：${file.path}');
    }
  }
  final expectedPrefix = await Directory(
    '${root.path}/${packaged ? 'python' : '.venv'}',
  ).resolveSymbolicLinks();
  final serverSource = await File('${root.path}/server/server.py')
      .readAsString();
  final supportsSystemone =
      serverSource.contains('"/v1/systemone": PostRoute(') ||
      RegExp(
        r'''\(\s*["']POST["']\s*,\s*["']/v1/systemone["']\s*\)\s*:\s*Route\(''',
      ).hasMatch(serverSource);
  var help = '';
  String? helpError;
  if (readParameters) {
    try {
      final result = await (io ?? NativeSplashProcessIO()).run(python.path, [
        '-B',
        '-P',
        '-c',
        'import runpy,sys; sys.path.insert(0,${jsonEncode(root.path)}); runpy.run_module("server.server",run_name="__main__")',
        '--help',
      ], timeout: const Duration(seconds: 10));
      if (result.exitCode == 0 &&
          '${result.stdout}\n${result.stderr}'.length <= 512 * 1024) {
        help = '${result.stdout}\n${result.stderr}';
      } else {
        helpError = 'Splash 帮助读取失败：${result.stderr}';
      }
    } catch (error) {
      helpError = 'Splash 帮助读取失败：$error';
    }
  }
  return SplashInstallation(
    kind: packaged
        ? SplashInstallationKind.packaged
        : SplashInstallationKind.source,
    root: root,
    python: python,
    moduleRoot: root,
    nativeBinary: native,
    observedVersion: packaged ? 'Splash' : 'Splash (source checkout)',
    pythonVersion: '未读取',
    pythonPrefix: expectedPrefix,
    help: help,
    helpError: helpError,
    verified: true,
    supportsSystemone: supportsSystemone,
    fingerprints: const {},
  );
}
