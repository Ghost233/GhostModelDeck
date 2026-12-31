import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'engine_redownload.dart';
import 'ane_progress.dart';

import 'package:crypto/crypto.dart';

import '../gateway/chat_protocol.dart';
import 'engine_install_progress.dart';
export 'engine_install_progress.dart';
import '../gateway/decision_protocol.dart';
import 'decision_runtime.dart';
import '../gateway/embedding_protocol.dart';
import 'engine_runtime.dart';
import 'engine_logs.dart';
import 'local_inference_http_client.dart';
import '../platform/managed_process_runner.dart';
import 'native_text_api.dart';
import 'runtime_lifecycle_coordinator.dart';
import 'engine_launch_configuration.dart';
import 'engine_parameter_recognition.dart';
import '../platform/ephemeral_port_allocator.dart';
import '../gateway/jev_debug.dart';

export 'engine_runtime.dart' show DecisionCancellation, DecisionFailureKind;
import '../storage/model_library.dart';
import '../storage/model_use_registry.dart';
import 'runtime_monitor.dart';
import 'runtime_memory.dart';

part 'llama_engine_models.dart';
part 'llama_engine_installation.dart';

class LlamaEngine
    implements
        EmbeddingRuntime,
        DecisionRuntime,
        RuntimeMonitorSource,
        NativeTextRuntime,
        EngineLogSource {
  LlamaEngine({
    required this.library,
    required this.installationDirectory,
    EngineProcessIO? io,
    LlamaRelease? release,
    ModelUseRegistry? useRegistry,
    this.loadTimeout = const Duration(seconds: 120),
    this.linkedInstallation,
    Map<String, Object?>? sourceBuild,
    String? installationId,
  }) : sourceBuild = sourceBuild == null ? null : Map.unmodifiable(sourceBuild),
       installationId =
           installationId ??
           (linkedInstallation == null
               ? 'official-llama-${(release ?? officialLlamaRelease).tag}'
               : null),
       _selectedRelease = release ?? officialLlamaRelease,
       io = io ?? NativeEngineProcessIO(),
       useRegistry = useRegistry ?? ModelUseRegistry(library),
       _parameterRecognition = linkedInstallation?.helpOutput == null
           ? EngineParameterRecognition.builtIn(
               family: linkedInstallation?.family ?? EngineFamily.llamaCpp,
             )
           : EngineParameterRecognition.fromHelp(
               linkedInstallation!.helpOutput!,
               family: linkedInstallation.family,
               version: linkedInstallation.version,
               executablePath: linkedInstallation.path,
               contentFingerprint: linkedInstallation.sha256,
             );
  EngineFamily get family =>
      linkedInstallation?.family ?? EngineFamily.llamaCpp;
  bool get _isGhostAne => family == EngineFamily.ghostAneEmbed;

  static bool supportsGhostAneModel(LibraryArtifact asset) =>
      asset.kind == AssetKind.embedding &&
      (asset.format == 'Safetensors' ||
          asset.format == 'GGUF' &&
              const {
                'gemma-embedding2',
                'qwen35',
              }.contains(asset.architecture));

  String _modelPath(LibraryArtifact asset, List<LibraryFile> files) {
    if (_isGhostAne && asset.format == 'Safetensors') {
      final config = files
          .where(
            (file) => File(file.path).uri.pathSegments.last == 'config.json',
          )
          .singleOrNull;
      if (config == null) {
        throw const LlamaEngineException('缺少嵌入模型 config.json');
      }
      return File(config.path).parent.path;
    }
    return files.first.path;
  }

  RuntimeCapacity? _runtimeCapacity(LlamaInstance instance) {
    if (!_isGhostAne) {
      return RuntimeCapacity.fromLlamaProperties(instance.properties);
    }
    final context = instance.properties['context_length'];
    final args = instance.launchCommand?.arguments ?? const <String>[];
    final index = args.indexWhere((arg) => arg == '--parallel' || arg == '-np');
    final parallel = index >= 0 ? args.elementAtOrNull(index + 1) : null;
    if (context is! int || context <= 0) return null;
    return RuntimeCapacity(
      contextPerSlot: context,
      slotCount: int.tryParse(parallel ?? '') ?? 1,
    );
  }

  final ModelLibrary library;
  @override
  final engineLogs = EngineLogBuffer();
  final Directory installationDirectory;
  final EngineProcessIO io;
  LlamaRelease _selectedRelease;
  LlamaRelease get release => _selectedRelease;
  void selectRelease(LlamaRelease value) {
    if (linkedInstallation != null ||
        hasLiveInstances ||
        state.installation == LlamaInstallationStatus.installing) {
      throw const LlamaEngineException('请先停止该引擎的模型实例和安装任务');
    }
    _selectedRelease = value;
  }

  EngineParameterRecognition _parameterRecognition;
  EngineParameterRecognition get parameterRecognition => _parameterRecognition;
  EngineLaunchConfiguration Function(String artifactId)?
  _readLaunchConfiguration;
  void readLaunchConfigurationFrom(
    EngineLaunchConfiguration Function(String artifactId) readConfiguration,
  ) => _readLaunchConfiguration = readConfiguration;
  final ModelUseRegistry useRegistry;
  final Duration loadTimeout;
  LinkedLlamaInstallation? linkedInstallation;
  final String? installationId;
  final Map<String, Object?>? sourceBuild;

  /// Capability declaration of the selected repository/ref, not a model allowlist.
  /// Earlier source registrations predate the explicit toggle and declare JEV.
  bool get declaresSystemone =>
      sourceBuild != null &&
      (sourceBuild!['supports_systemone'] ?? true) == true;
  @override
  bool get supportsSystemone =>
      !_isGhostAne &&
      (sourceBuild == null ? release.supportsSystemone : declaresSystemone);
  final _changes = StreamController<LlamaEngineState>.broadcast();
  LlamaEngineState _state = const LlamaEngineState();
  LlamaEngineState get state => _state;
  Stream<LlamaEngineState> get changes => _changes.stream;
  EngineInstallProgress? installationProgress;
  DecisionCancellation? _installCancellation;
  HttpClient? _installClient;
  void cancelInstallation() {
    _installCancellation?.cancel();
    _installClient?.close(force: true);
  }

  void _installProgress(
    EngineInstallPhase phase,
    int received, {
    double bytesPerSecond = 0,
    String? error,
  }) {
    installationProgress = EngineInstallProgress(
      phase,
      received: received,
      total: release.sizeBytes,
      bytesPerSecond: bytesPerSecond,
      error: error,
    );
    if (!_changes.isClosed) _changes.add(_state);
  }

  @override
  List<RuntimeInstance> get runtimeInstances =>
      List.unmodifiable(state.instances.map(_runtimeInstance));
  @override
  List<DecisionInstance> get decisionInstances =>
      state.instances.where((run) => !isTemporaryTest(run.id)).toList();

  @override
  Future<RuntimeTelemetry> readTelemetry(
    String instanceId, {
    required DecisionCancellation cancellation,
  }) async {
    final run = _running[instanceId];
    if (run == null ||
        run.exitCode != null ||
        run.stopping ||
        !_isCurrent(run)) {
      throw StateError('实例已停止');
    }
    Future<String?> read(String path) async {
      try {
        return await readMonitorHttp(
          run.instance.endpoint.resolve(path),
          cancellation: cancellation,
          headers: run.headers,
        );
      } on HttpException {
        return null;
      }
    }

    await _identity(
      run,
      const Duration(seconds: 2),
      cancellation: cancellation,
    );
    final values = await Future.wait([read('/slots'), read('/metrics')]);
    if (cancellation.isCancelled ||
        run.exitCode != null ||
        run.stopping ||
        !_isCurrent(run)) {
      throw StateError('实例已变化');
    }
    final slots = values[0] == null ? null : jsonDecode(values[0]!);
    if (_isGhostAne) {
      return RuntimeTelemetry.ghostAneEmbed(
        values[1],
        slots: slots,
        capacity: _runtimeCapacity(run.instance)?.slotCount,
      );
    }
    return RuntimeTelemetry.llama(
      slots: slots,
      metrics: values[1],
      isEmbedding: run.instance.asset.kind == AssetKind.embedding,
      memory: run.startupMemory.snapshot(),
      capacity: RuntimeCapacity.fromLlamaProperties(run.instance.properties)
          ?.slotCount,
    );
  }

  RuntimeInstance _runtimeInstance(LlamaInstance instance) => RuntimeInstance(
    id: instance.id,
    artifactId: instance.asset.id,
    status: switch (instance.status) {
      LlamaInstanceStatus.starting
          when _running[instance.id]?.textPreparationProgress != null =>
        RuntimeInstanceStatus.initializing,
      LlamaInstanceStatus.starting => RuntimeInstanceStatus.starting,
      LlamaInstanceStatus.ready => RuntimeInstanceStatus.ready,
      LlamaInstanceStatus.stopping => RuntimeInstanceStatus.stopping,
      LlamaInstanceStatus.stopped => RuntimeInstanceStatus.stopped,
      LlamaInstanceStatus.failed => RuntimeInstanceStatus.failed,
    },
    generation: instance.generation,
    activeRequests: instance.activeRequests,
    acceptingRequests: instance.acceptingRequests,
    hasLiveProcess: instance.hasLiveProcess,
    aneProgress: instance.status == LlamaInstanceStatus.starting
        ? _running[instance.id]?.aneProgress
        : null,
    preparationStartedAt:
        _isGhostAne &&
            instance.asset.format == 'GGUF' &&
            instance.status == LlamaInstanceStatus.starting
        ? _running[instance.id]?.startedAt
        : null,
    startupProgress: instance.status == LlamaInstanceStatus.starting
        ? _running[instance.id]?.textPreparationProgress
        : null,
    temporaryTest: _temporaryTestIds.contains(instance.id),
    launchInstanceId: _launchIdentities[instance.id]?.$1,
    launchRevision: _launchIdentities[instance.id]?.$2,
    inferenceConcurrency: _runtimeCapacity(instance)?.slotCount,
    inputModalities: _isGhostAne && instance.properties['modalities'] is List
        ? (instance.properties['modalities'] as List)
              .whereType<String>()
              .toList()
        : null,
    capabilities: {
      for (final capability in instance.capabilities)
        switch (capability) {
          LlamaCapability.choiceProbability =>
            RuntimeCapability.choiceProbability,
          LlamaCapability.scoreProbability =>
            RuntimeCapability.scoreProbability,
          LlamaCapability.noulScalar => RuntimeCapability.noulScalar,
          LlamaCapability.textGeneration => RuntimeCapability.textGeneration,
          LlamaCapability.embeddings => RuntimeCapability.embeddings,
        },
    },
    error: instance.error,
    capacity:
        instance.status == LlamaInstanceStatus.ready &&
            instance.acceptingRequests &&
            instance.hasLiveProcess
        ? _runtimeCapacity(instance)
        : null,
  );

  @override
  Future<RuntimeInstance> startRuntime(String artifactId) async =>
      _runtimeInstance(await start(artifactId));

  final _queue = SerialOperationQueue();
  Future<void> get _operations => _queue.idle;
  String? executablePath;
  String? observedVersion;
  String? _binarySha256;
  String? get binarySha256 => executablePath == null ? null : _binarySha256;
  LlamaBinaryVersion? get binaryVersion =>
      LlamaBinaryVersion.parse(observedVersion);
  final _launchIdentities = <String, (String, int)>{};
  final _temporaryTestIds = <String>{};
  bool isTemporaryTest(String instanceId) =>
      _temporaryTestIds.contains(instanceId);
  final _running = <String, _Running>{};
  final _instances = <String, LlamaInstance>{};
  final _reserved = <String, Set<String>>{};
  final _drafterChecks = <String, DrafterCheck>{};
  String _drafterKey(
    String artifactId,
    EngineLaunchConfiguration configuration,
  ) => jsonEncode([artifactId, configuration.loadingIdentity]);
  DrafterCheck? drafterCheckFor(
    String artifactId,
    EngineLaunchConfiguration configuration,
  ) => _drafterChecks[_drafterKey(artifactId, configuration)];

  DrafterCheck? actualDrafterFor(String launchId) => _running.entries
      .where(
        (entry) =>
            _launchIdentities[entry.key]?.$1 == launchId &&
            entry.value.instance.status == LlamaInstanceStatus.ready &&
            entry.value.exitCode == null,
      )
      .map((entry) => entry.value.actualDrafter)
      .singleOrNull;

  Future<List<String>> checkDrafterFiles(
    String artifactId,
    EngineLaunchConfiguration configuration,
  ) async {
    final key = _drafterKey(artifactId, configuration);
    _drafterChecks[key] = const DrafterCheck();
    _publishInstances();
    try {
      if (configuration.legacyLlamaDrafter != null) {
        throw const FormatException('旧草稿参数待修复：请在实例中明确选择草稿模式与来源，或关闭草稿模型');
      }
      final artifact = library.state.artifacts
          .where((a) => a.id == artifactId)
          .singleOrNull;
      if (artifact == null) throw const FormatException('目标模型不在当前模型库中');
      final paths = await checkLlamaDrafterFiles(configuration.drafter);
      _drafterChecks[key] = DrafterCheck(
        stage: configuration.drafter?.enabled == true
            ? DrafterStage.filesReady
            : DrafterStage.disabled,
        source:
            paths.firstOrNull ??
            (configuration.drafter?.enabled == true
                ? artifact.files.firstOrNull?.path
                : null),
        type: configuration.drafter?.enabled != true
            ? null
            : '${DrafterConfiguration.modes[configuration.drafter?.mode]} · '
                  '${configuration.drafter!.usesEmbeddedTarget ? '目标模型内嵌' : '独立 GGUF'}',
      );
      return paths;
    } catch (error) {
      _drafterChecks[key] = DrafterCheck(
        source: configuration.drafter?.path,
        error: error.toString(),
      );
      rethrow;
    } finally {
      _publishInstances();
    }
  }

  bool _detached = false;
  final _lifecycle = RuntimeLifecycleCoordinator(cacheShutdownSuccess: true);
  bool get _shuttingDown => _lifecycle.isShuttingDown;
  DecisionCancellation get _shutdownCancellation =>
      _lifecycle.shutdownCancellation;
  int get _generation => _lifecycle.epoch;
  bool get _recycling => _lifecycle.isRecycling;

  int _nextInstanceGeneration = 0;
  final _pendingStarts = <String, DecisionCancellation>{};
  final _startups = TrackedJobSet<String, LlamaInstance>();
  bool _redownloading = false;

  /// Hold new starts during an owning catalog's aggregate recycle.
  /// Already accepted starts remain owned by [stopManaged].
  @override
  void Function() holdStartAdmission() => _lifecycle.holdStartAdmission();

  Future<EngineLaunchCommand> previewLaunch(
    String artifactId, {
    EngineLaunchConfiguration? configuration,
  }) async {
    final executable = executablePath;
    if (executable == null) {
      throw const LlamaEngineException('请先安装或关联并核验引擎');
    }
    final assets = library.state.artifacts
        .where((asset) => asset.id == artifactId)
        .toList();
    if (assets.length != 1 || assets.single.files.isEmpty) {
      throw const LlamaEngineException('请选择完整模型变体');
    }
    final files = assets.single.files.toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    final selectedConfiguration =
        configuration ??
        _readLaunchConfiguration?.call(artifactId) ??
        EngineLaunchConfiguration(family: family);
    return selectedConfiguration.command(
      executable: executable,
      // The library snapshot already stores canonical real-file paths. Preview
      // reads that snapshot; start still verifies the current file before use.
      modelPath: _modelPath(assets.single, files),
      recognition: _parameterRecognition,
      executableArguments: _executableArguments(assets.single),
    );
  }

  List<String> _executableArguments(LibraryArtifact asset) => [
    '--metrics',
    if (asset.kind == AssetKind.embedding) '--embedding',
  ];

  Future<LlamaInstance> start(
    String artifactId, {
    EngineLaunchConfiguration? configuration,
    DecisionCancellation? cancellation,
    bool temporaryTest = false,
    String? launchInstanceId,
    int? launchRevision,
  }) {
    if (_shuttingDown) return Future.error(StateError('引擎正在退出'));
    if (_recycling || _redownloading || _lifecycle.isStartAdmissionHeld) {
      return Future.error(const LlamaEngineException('受管引擎正在回收'));
    }
    final generation = _generation;
    final instanceGeneration = ++_nextInstanceGeneration;
    final startupCancellation = cancellation ?? DecisionCancellation();
    void checkStartup() {
      _checkStartup();
      if (startupCancellation.isCancelled) {
        throw const LlamaEngineException('已取消所选实例的引擎启动');
      }
      if (generation != _generation) {
        throw const LlamaEngineException('受管引擎回收，已取消引擎启动');
      }
    }

    late final Future<LlamaInstance> operation;
    operation = _queue.runAfterCurrent(() async {
      // Freeze at operation admission, before any installation/model I/O.
      final selectedConfiguration =
          configuration ??
          _readLaunchConfiguration?.call(artifactId) ??
          EngineLaunchConfiguration(family: family);
      checkStartup();
      if (_detached) throw const LlamaEngineException('该引擎关联已解除');
      final recognition = _parameterRecognition;
      if (selectedConfiguration.family != family) {
        throw const LlamaEngineException('启动配置与引擎家族不一致');
      }
      selectedConfiguration.validateArgumentText();
      final executable = executablePath;
      if (state.installation != LlamaInstallationStatus.installed ||
          executable == null) {
        throw const LlamaEngineException('请先安装或关联引擎');
      }
      checkStartup();
      final assets = library.state.artifacts
          .where((value) => value.id == artifactId)
          .toList();
      if (assets.length != 1 ||
          assets.single.files.isEmpty ||
          (_isGhostAne
              ? !supportsGhostAneModel(assets.single)
              : assets.single.format != 'GGUF')) {
        throw LlamaEngineException(
          _isGhostAne
              ? '请选择 GhostAneEmbed 支持的 Gemma 或 WeMM 嵌入模型'
              : '请选择 GGUF 模型变体',
        );
      }
      final asset = assets.single;
      final alias =
          'jev-${List.generate(24, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
      if (temporaryTest) _temporaryTestIds.add(alias);
      if (launchInstanceId != null) {
        _launchIdentities[alias] = (launchInstanceId, launchRevision ?? 1);
      }
      _reserved[alias] = {
        ...asset.files.map((value) => value.path),
        if (selectedConfiguration.drafter?.enabled == true &&
            selectedConfiguration.drafter?.path != null)
          selectedConfiguration.drafter!.path!,
      };
      _Running? running;
      var apiKeys = const <String>[];
      var unexpectedStartupExit = false;
      PortReservation? portReservation;
      try {
        await _protect();
        checkStartup();
        final draftFiles = await checkDrafterFiles(
          artifactId,
          selectedConfiguration,
        );
        _reserved[alias]!.addAll(draftFiles);
        await _protect();
        checkStartup();
        final files = asset.files.toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        final selectedPath = _modelPath(asset, files);
        final path =
            await (_isGhostAne && asset.format == 'Safetensors'
                    ? Directory(selectedPath)
                    : File(selectedPath))
                .resolveSymbolicLinks();
        late Uri endpoint;
        late EngineLaunchCommand command;
        late _Running owned;
        var healthy = false;
        for (var portAttempt = 0; portAttempt < 3; portAttempt++) {
          checkStartup();
          portReservation?.release();
          portReservation = await EphemeralPortAllocator.instance.reserve();
          final port = portReservation.port;
          endpoint = Uri.parse('http://127.0.0.1:$port');
          command = selectedConfiguration.command(
            executable: executable,
            modelPath: path,
            alias: alias,
            port: port,
            recognition: recognition,
            managedArguments: {
              if (draftFiles.isNotEmpty) '--spec-draft-model': draftFiles.first,
            },
            executableArguments: _executableArguments(asset),
          );
          var instance = LlamaInstance(
            id: alias,
            generation: instanceGeneration,
            installationId: installationId,
            binaryVersion: binaryVersion,
            binarySha256: binarySha256,
            asset: asset,
            endpoint: endpoint,
            status: LlamaInstanceStatus.starting,
          );
          _pendingStarts[alias] = startupCancellation;
          _startups.trackDone(alias, operation);
          _instances[alias] = instance;
          _publishInstances();
          checkStartup();
          apiKeys = await _llamaApiKeys(command.arguments);
          checkStartup();
          final child = await io.start(command.executable, command.arguments);
          instance = _copy(
            instance,
            pid: child.pid,
            engineServiceId: 'llama-service-$alias',
            processEnvironment: child is _NativeChild
                ? child.environment
                : null,
            launchCommand: command,
            hasLiveProcess: true,
            status: startupCancellation.isCancelled
                ? LlamaInstanceStatus.stopping
                : LlamaInstanceStatus.starting,
          );
          running = _Running(
            instance,
            child,
            startupCancellation,
            apiKeys,
            resolvedModelPath: path,
            aneProgress: _isGhostAne && asset.format == 'GGUF'
                ? AneProgress(
                    selectedConfiguration.contextLengthFor(
                          recognition: recognition,
                        ) ??
                        8192,
                    cacheDir: selectedConfiguration.argumentValue(
                      '--cache-dir',
                      recognition: recognition,
                    ),
                    modelPath: path,
                    digest: files
                        .where((f) => f.path == selectedPath)
                        .firstOrNull
                        ?.sha256,
                  )
                : null,
          );
          // Capture existing manifests before a rebuild invalidates them.
          if (running.aneProgress?.digest != null) running.aneProgress?.begin();
          _running[alias] = running;
          _instances[alias] = instance;
          _publishInstances();
          owned = running;
          final attempt = owned;
          final watch = Stopwatch()..start();
          for (final output in [
            (child.stdout, 'stdout'),
            (child.stderr, 'stderr'),
          ]) {
            engineLogs.capture(
              output.$1,
              engine: _isGhostAne
                  ? 'GhostAneEmbed'
                  : 'llama.cpp · ${release.artifactTag ?? release.tag}',
              instance: '$alias · ${asset.name}',
              channel: output.$2,
              pid: child.pid,
              onLine: output.$2 == 'stderr'
                  ? (raw) {
                      final line = attempt.safe(raw);
                      if (attempt.instance.status ==
                          LlamaInstanceStatus.starting) {
                        attempt.startupMemory.add(line);
                        if (_isGhostAne &&
                            _isCurrent(attempt) &&
                            attempt.observeTextPreparation(line)) {
                          _publishInstances();
                        }
                      }
                    }
                  : null,
              onBytes: output.$2 != 'stderr'
                  ? null
                  : (bytes) => owned.appendLogBytes(bytes),
            );
          }
          unawaited(
            child.exitCode.then((code) async {
              owned.exitCode = code;
              // A native argument rejection seals admission too. Remember whether
              // it preceded a user stop so its stderr is not reported as cancellation.
              unexpectedStartupExit =
                  !owned.stopping && !owned.startupCancellation.isCancelled;
              // An in-flight stop owns its terminal publication. A failed stop,
              // however, leaves a sealed live residual whose later exit we own.
              final residual =
                  owned.stopping &&
                  owned.instance.status == LlamaInstanceStatus.failed;
              if ((!owned.stopping || residual) && _isCurrent(owned)) {
                final stopError = residual ? owned.instance.error : null;
                if (!residual) _seal(owned);
                owned.instance = _copy(
                  owned.instance,
                  status: LlamaInstanceStatus.failed,
                  hasLiveProcess: false,
                  acceptingRequests: false,
                  error: stopError == null
                      ? '受管引擎已退出 ($code)'
                      : '$stopError；受管引擎已退出 ($code)',
                );
                _instances[alias] = owned.instance;
                _publishInstances();
                await Future.wait(
                  owned.active.snapshot().map((p) => p.drained.future).toList(),
                );
                if (!_isCurrent(owned)) return;
                _publishRun(owned);
                if (_pendingStarts.containsKey(alias)) return;
                if (residual) {
                  if (owned.instance.status != LlamaInstanceStatus.failed) {
                    return;
                  }
                  _running.remove(alias);
                }
                _reserved.remove(alias);
                await _protect();
              }
            }, onError: (Object _) {}),
          );
          checkStartup();
          healthy = false;
          // ANE compilation can be silent while macOS queues or specializes a graph.
          final waitForGraphs = _isGhostAne && asset.format == 'GGUF';
          while ((waitForGraphs || watch.elapsed < loadTimeout) &&
              !startupCancellation.isCancelled &&
              owned.exitCode == null &&
              !_shuttingDown &&
              !owned.stopping) {
            try {
              final health = jsonDecode(
                await _request(
                  owned,
                  endpoint.resolve('/health'),
                  timeout: const Duration(seconds: 1),
                  cancellation: owned.startupCancellation,
                ),
              );
              if (health is Map && health['status'] == 'ok') {
                healthy = true;
                break;
              }
            } catch (_) {
              /* Cold loading may return 503 or refuse the socket. */
            }
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
          portReservation.release();
          portReservation = null;
          if (healthy ||
              portAttempt == 2 ||
              owned.exitCode == null ||
              startupCancellation.isCancelled ||
              _shuttingDown ||
              owned.stopping ||
              !_isAddressInUse(owned.log)) {
            break;
          }
          // Port collided with another local process before llama-server bound;
          // reset the exited attempt and retry with a fresh ephemeral port.
          unexpectedStartupExit = false;
          unawaited(owned.aneProgress?.finish());
          _running.remove(alias);
        }
        checkStartup();
        if (!healthy || owned.exitCode != null) {
          throw LlamaEngineException(
            '引擎未完成冷加载${owned.log.isEmpty ? '' : ': ${_failureReason(owned.log)}'}',
          );
        }
        final properties = await _identity(
          owned,
          const Duration(seconds: 5),
          cancellation: owned.startupCancellation,
        );
        owned.instance = _copy(owned.instance, properties: properties);
        if (selectedConfiguration.drafter?.enabled == true) {
          final key = _drafterKey(artifactId, selectedConfiguration);
          final checked = _drafterChecks[key];
          _drafterChecks[key] = DrafterCheck(
            stage: DrafterStage.unverified,
            source: draftFiles.firstOrNull ?? path,
            type: checked?.type,
          );
        }
        owned.actualDrafter = selectedConfiguration.drafter?.enabled == true
            ? _drafterChecks[_drafterKey(artifactId, selectedConfiguration)]
            : const DrafterCheck(stage: DrafterStage.disabled);
        // Startup advertises selected engine interfaces, never model scores.
        // Model support and inference results come from explicit user requests.
        final capabilities = <LlamaCapability>{
          if (asset.kind == AssetKind.embedding)
            LlamaCapability.embeddings
          else
            LlamaCapability.textGeneration,
        };
        if (supportsSystemone && asset.kind != AssetKind.embedding) {
          capabilities.addAll({
            LlamaCapability.choiceProbability,
            LlamaCapability.scoreProbability,
            LlamaCapability.noulScalar,
          });
          owned.instance = _copy(
            owned.instance,
            decisionEndpoint: endpoint,
            decisionPid: owned.child.pid,
            decisionSourceIdentity: {
              'kind': 'engine_declared_systemone',
              'capability_origin': sourceBuild == null
                  ? 'engine_release'
                  : 'source_declaration',
              'source': sourceBuild?['source'] ?? release.url.toString(),
              'requested_ref': sourceBuild?['requested_ref'],
              'commit': sourceBuild?['commit'] ?? release.commit,
              'binary_sha256': owned.instance.binarySha256,
              'native_endpoint': endpoint.toString(),
              'generation': instanceGeneration,
              'model': alias,
            },
          );
        }
        checkStartup();
        owned.instance = _copy(
          owned.instance,
          status: LlamaInstanceStatus.ready,
          acceptingRequests: true,
          lastResult: null,
          lastTextResult: null,
          typedEvidence: const {},
          capabilities: Set.unmodifiable(capabilities),
        );
        _instances[alias] = owned.instance;
        _publishInstances();
        return owned.instance;
      } catch (error) {
        _drafterChecks[_drafterKey(
          artifactId,
          selectedConfiguration,
        )] = DrafterCheck(
          source: selectedConfiguration.drafter?.path,
          error: _safeLlama(error.toString(), apiKeys),
        );
        final cancelled =
            startupCancellation.isCancelled && !unexpectedStartupExit;
        if (unexpectedStartupExit && running != null && running.log.isEmpty) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final rawReason =
            unexpectedStartupExit &&
                running != null &&
                !_shuttingDown &&
                generation == _generation
            ? '引擎启动时退出 (${running.exitCode})'
                  '${running.log.isEmpty ? '' : ': ${_failureReason(running.log)}'}'
            : error is LlamaEngineException
            ? error.message
            : error is DecisionProtocolException
            ? error.message
            : '引擎启动失败：$error';
        final reason = _safeLlama(rawReason, apiKeys);
        if (running != null) {
          await _fail(running, reason, cancelled: cancelled);
        } else {
          _reserved.remove(alias);
          await _protect();
          final instance = _instances[alias];
          if (instance != null) {
            _instances[alias] = _copy(
              instance,
              status: cancelled
                  ? LlamaInstanceStatus.stopped
                  : LlamaInstanceStatus.failed,
              error: reason,
            );
            _publishInstances();
          }
        }
        throw LlamaEngineException(reason);
      } finally {
        unawaited(running?.aneProgress?.finish());
        portReservation?.release();
        _pendingStarts.remove(alias);
      }
    });
    return _startups.track(operation);
  }

  Future<void> _awaitStartupJobs() => _startups.drainAll();

  void _checkStartup() {
    if (_shuttingDown) throw const LlamaEngineException('应用退出，已取消引擎启动');
  }

  @override
  Future<DecisionResult> decide(
    String instanceId,
    DecisionRequest request, {
    Duration timeout = const Duration(seconds: 60),
    DecisionCancellation? cancellation,
  }) async {
    if (_shuttingDown) {
      throw const LlamaRequestException(
        '引擎正在退出',
        kind: DecisionFailureKind.notReady,
      );
    }
    final running = _running[instanceId];
    if (running == null ||
        running.instance.status != LlamaInstanceStatus.ready ||
        !running.instance.capabilities.contains(
          LlamaCapability.choiceProbability,
        ) ||
        running.stopping ||
        running.exitCode != null) {
      throw const LlamaRequestException(
        '所选受管实例尚未就绪',
        kind: DecisionFailureKind.notReady,
      );
    }
    final permit = _admit(running, cancellation);
    try {
      final watch = Stopwatch()..start();
      await _identity(running, timeout, cancellation: permit.cancellation);
      final result = await _decision(
        running,
        request,
        timeout - watch.elapsed,
        cancellation: permit.cancellation,
      );
      _checkTerminal(running, permit.cancellation);
      running.instance = _copy(running.instance, lastResult: result);
      _instances[instanceId] = running.instance;
      _publishInstances();
      return result;
    } catch (error) {
      final reason = error is LlamaEngineException
          ? error.message
          : error is DecisionProtocolException
          ? error.message
          : error is TimeoutException
          ? '决策已超时'
          : '决策失败：${error.runtimeType}';
      _release(running, permit);
      if (error is _InstanceIdentityException) {
        await _fail(running, reason);
      }
      if (error is LlamaRequestException) rethrow;
      throw LlamaRequestException(
        reason,
        kind: error is TimeoutException
            ? DecisionFailureKind.timedOut
            : error is DecisionProtocolException
            ? DecisionFailureKind.invalidResponse
            : DecisionFailureKind.failed,
      );
    } finally {
      _release(running, permit);
    }
  }

  @override
  Future<DecisionBatchResult> decideBatch(
    String instanceId,
    DecisionBatchRequest request, {
    Duration timeout = const Duration(seconds: 60),
    DecisionCancellation? cancellation,
    DecisionIOTrace? ioTrace,
  }) async {
    final running = _running[instanceId];
    if (_shuttingDown ||
        running == null ||
        !_isCurrent(running) ||
        running.instance.status != LlamaInstanceStatus.ready ||
        running.stopping ||
        running.exitCode != null ||
        request.questions.values.any(
          (q) => !running.instance.capabilities.contains(
            capabilityForPrimitive(q.type),
          ),
        )) {
      ioTrace?.seal();
      throw const LlamaRequestException(
        '所选受管实例没有可用的 typed 能力',
        kind: DecisionFailureKind.notReady,
      );
    }
    final permit = _admit(running, cancellation);
    ioTrace?.bindOwnerCredentials(running.apiKeys);
    try {
      final watch = Stopwatch()..start();
      await _identity(running, timeout, cancellation: permit.cancellation);
      final result = await _batchDecision(
        running,
        request,
        timeout - watch.elapsed,
        cancellation: permit.cancellation,
        ioTrace: ioTrace,
      );
      _checkTerminal(running, permit.cancellation);
      running.instance = _copy(running.instance, lastBatchResult: result);
      _publishRun(running);
      return result;
    } on _InstanceIdentityException catch (error) {
      _release(running, permit);
      await _fail(running, error.message);
      throw LlamaRequestException(
        error.message,
        kind: DecisionFailureKind.failed,
      );
    } finally {
      ioTrace?.seal();
      _release(running, permit);
    }
  }

  void _checkTerminal(_Running running, DecisionCancellation? cancellation) {
    if (cancellation?.isCancelled == true ||
        _shutdownCancellation.isCancelled ||
        running.exitCode != null ||
        running.stopping ||
        !_isCurrent(running)) {
      throw const LlamaRequestException(
        '决策已取消或运行代次失效',
        kind: DecisionFailureKind.cancelled,
      );
    }
  }

  Future<DecisionBatchResult> _batchDecision(
    _Running running,
    DecisionBatchRequest request,
    Duration timeout, {
    DecisionCancellation? cancellation,
    DecisionIOTrace? ioTrace,
  }) async {
    final watch = Stopwatch()..start();
    final raw = await _request(
      running,
      (running.instance.decisionEndpoint ?? running.instance.endpoint).resolve(
        '/v1/systemone',
      ),
      timeout: timeout,
      body: request.toSystemone(model: running.instance.id),
      cancellation: cancellation,
      maxResponseBytes: decisionMaxResponseBytes,
      ioTrace: ioTrace,
    );
    try {
      final result = DecisionBatchResult.parse(
        raw,
        request,
        expectedModel: running.instance.id,
        elapsed: watch.elapsed,
      );
      _checkTerminal(running, cancellation);
      return result;
    } on DecisionProtocolException catch (error) {
      throw LlamaRequestException(
        error.message,
        kind: DecisionFailureKind.invalidResponse,
        rawResponse: running.safe(raw),
      );
    }
  }

  String _failureReason(String log) {
    final lines = log
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
    for (final line in lines.reversed) {
      final start = line.indexOf('LMSTUDIO_STARTUP_ERROR:');
      if (start < 0) continue;
      try {
        final value = jsonDecode(
          line.substring(start + 'LMSTUDIO_STARTUP_ERROR:'.length).trim(),
        );
        if (value is Map && value['message'] is String) {
          final message = (value['message'] as String).replaceAll(
            RegExp(r'[\x00-\x1f\x7f]'),
            ' ',
          );
          return message.length > 512
              ? '${message.substring(0, 512)}…'
              : message;
        }
      } on FormatException {
        /* Ordinary llama-server diagnostics remain available. */
      }
    }
    final errors = lines
        .where(
          (line) => RegExp(
            r'error loading model|wrong number|wrong shape|error|failed',
            caseSensitive: false,
          ).hasMatch(line),
        )
        .toList();
    final value = (errors.isNotEmpty ? errors.first : lines.last).replaceAll(
      RegExp(r'[\x00-\x1f\x7f]'),
      ' ',
    );
    return value.length > 512 ? '${value.substring(0, 512)}…' : value;
  }

  static bool _isAddressInUse(String log) => isAddressInUseLog(log);

  Future<Map<String, dynamic>> _identity(
    _Running running,
    Duration timeout, {
    DecisionCancellation? cancellation,
  }) async {
    if (running.exitCode != null || running.stopping || !_isCurrent(running)) {
      throw const LlamaRequestException(
        '受管进程已停止',
        kind: DecisionFailureKind.cancelled,
      );
    }
    final value = jsonDecode(
      await _request(
        running,
        running.instance.endpoint.resolve('/props'),
        timeout: timeout,
        cancellation: cancellation,
      ),
    );
    if (running.exitCode != null || running.stopping || !_isCurrent(running)) {
      throw const LlamaRequestException(
        '受管进程已停止',
        kind: DecisionFailureKind.cancelled,
      );
    }
    if (_isGhostAne) {
      if (value is! Map<String, dynamic> ||
          value['owned_by'] != 'ghostane' ||
          value['alias'] != running.instance.id ||
          value['model'] != running.instance.id) {
        throw const _InstanceIdentityException('GhostAneEmbed 实际引擎或模型别名不匹配');
      }
      return Map.unmodifiable(value);
    }
    final paths =
        running.instance.asset.files.map((value) => value.path).toList()
          ..sort();
    final modelPath = value is Map<String, dynamic>
        ? value['model_path']
        : null;
    if (value is! Map<String, dynamic> ||
        value['model_alias'] != running.instance.id ||
        (modelPath != running.resolvedModelPath && modelPath != paths.first)) {
      throw const _InstanceIdentityException('引擎实际 alias 或模型路径不匹配');
    }
    return Map.unmodifiable(value);
  }

  Future<DecisionResult> _decision(
    _Running running,
    DecisionRequest request,
    Duration timeout, {
    DecisionCancellation? cancellation,
  }) async {
    final watch = Stopwatch()..start();
    final raw = await _request(
      running,
      (running.instance.decisionEndpoint ?? running.instance.endpoint).resolve(
        '/v1/systemone',
      ),
      timeout: timeout,
      body: request.toSystemone(model: running.instance.id),
      cancellation: cancellation,
      maxResponseBytes: decisionMaxResponseBytes,
    );
    final DecisionResult result;
    try {
      result = DecisionResult.parse(
        raw,
        request,
        expectedModel: running.instance.id,
        elapsed: watch.elapsed,
      );
    } on DecisionProtocolException catch (error) {
      throw LlamaRequestException(
        error.message,
        kind: DecisionFailureKind.invalidResponse,
        rawResponse: running.safe(raw),
      );
    }
    if (running.exitCode != null || running.stopping || !_isCurrent(running)) {
      throw const LlamaEngineException('决策期间受管进程停止');
    }
    return result;
  }

  @override
  Future<EmbeddingResult> generateEmbeddings(
    String instanceId,
    EmbeddingRequest request, {
    Duration timeout = const Duration(seconds: 120),
    DecisionCancellation? cancellation,
  }) async {
    final running = _running[instanceId];
    if (_shuttingDown ||
        running == null ||
        running.instance.status != LlamaInstanceStatus.ready ||
        !running.instance.capabilities.contains(LlamaCapability.embeddings) ||
        running.stopping ||
        running.exitCode != null) {
      throw const LlamaRequestException(
        '所选实例没有已验证的嵌入能力',
        kind: DecisionFailureKind.notReady,
      );
    }
    final permit = _admit(running, cancellation);
    try {
      final watch = Stopwatch()..start();
      await _identity(running, timeout, cancellation: permit.cancellation);
      final result = await _embedding(
        running,
        request,
        timeout - watch.elapsed,
        cancellation: permit.cancellation,
      );
      _checkTerminal(running, permit.cancellation);
      return result;
    } on _InstanceIdentityException catch (error) {
      _release(running, permit);
      await _fail(running, error.message);
      throw LlamaRequestException(
        error.message,
        kind: DecisionFailureKind.failed,
      );
    } finally {
      _release(running, permit);
    }
  }

  Future<EmbeddingResult> _embedding(
    _Running running,
    EmbeddingRequest request,
    Duration timeout, {
    DecisionCancellation? cancellation,
  }) async {
    final raw = await _request(
      running,
      running.instance.endpoint.resolve('/v1/embeddings'),
      timeout: timeout,
      body: request.toJson(model: running.instance.id),
      cancellation: cancellation,
      maxResponseBytes: 16 * 1024 * 1024,
    );
    try {
      final result = EmbeddingResult.parse(
        raw,
        request: request,
        expectedModel: running.instance.id,
      );
      _checkTerminal(running, cancellation);
      return result;
    } on EmbeddingProtocolException catch (error) {
      throw LlamaRequestException(
        error.message,
        kind: DecisionFailureKind.invalidResponse,
        rawResponse: running.safe(raw),
      );
    }
  }

  @override
  Future<void> runNativeText(
    String instanceId, {
    required int expectedGeneration,
    required NativeTextCall call,
    required DecisionCancellation cancellation,
    required NativeTextConsumer consume,
  }) async {
    final running = _running[instanceId];
    if (_shuttingDown ||
        running == null ||
        running.instance.generation != expectedGeneration ||
        !_isCurrent(running) ||
        running.instance.status != LlamaInstanceStatus.ready ||
        !running.instance.capabilities.contains(
          LlamaCapability.textGeneration,
        ) ||
        running.stopping ||
        running.exitCode != null) {
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    }
    final permit = _admit(running, cancellation);
    final watch = Stopwatch()..start();
    try {
      await _identity(running, call.timeout, cancellation: permit.cancellation);
      await call.forward(
        address: running.instance.endpoint,
        model: running.instance.id,
        authentication: running.headers,
        redact: running.safe,
        remaining: call.timeout - watch.elapsed,
        cancellation: permit.cancellation,
        consume: consume,
      );
    } on _InstanceIdentityException catch (error) {
      _release(running, permit);
      await _fail(running, error.message);
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    } finally {
      _release(running, permit);
    }
  }

  @override
  Future<TextResult> generateText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) async {
    final running = _running[instanceId];
    if (_shuttingDown ||
        running == null ||
        running.instance.status != LlamaInstanceStatus.ready ||
        !running.instance.capabilities.contains(
          LlamaCapability.textGeneration,
        ) ||
        running.stopping ||
        running.exitCode != null) {
      throw const LlamaRequestException(
        '所选实例没有已验证的文本生成能力',
        kind: DecisionFailureKind.notReady,
      );
    }
    final permit = _admit(running, cancellation);
    try {
      final watch = Stopwatch()..start();
      await _identity(running, timeout, cancellation: permit.cancellation);
      final result = await _text(
        running,
        request,
        timeout - watch.elapsed,
        cancellation: permit.cancellation,
      );
      running.instance = _copy(running.instance, lastTextResult: result);
      _instances[instanceId] = running.instance;
      _publishInstances();
      return result;
    } on _InstanceIdentityException catch (error) {
      _release(running, permit);
      await _fail(running, error.message);
      throw LlamaRequestException(
        error.message,
        kind: DecisionFailureKind.failed,
      );
    } finally {
      _release(running, permit);
    }
  }

  /// Resident-only SSE. Cancellation drains this request, never its peers.
  @override
  Stream<TextStreamEvent> streamText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) => createCancellableEventStream<TextStreamEvent>(
    externalCancellation: cancellation,
    pump: (emit, streamCancel, _) async {
      final running = _running[instanceId];
      RequestPermit? permit;
      try {
        if (_shuttingDown ||
            running == null ||
            !_isCurrent(running) ||
            running.instance.status != LlamaInstanceStatus.ready ||
            !running.instance.capabilities.contains(
              LlamaCapability.textGeneration,
            ) ||
            running.stopping ||
            running.exitCode != null) {
          throw const LlamaRequestException(
            '所选实例没有已验证的文本生成能力',
            kind: DecisionFailureKind.notReady,
          );
        }
        final active = _admit(running, streamCancel);
        permit = active;
        final watch = Stopwatch()..start();
        await _identity(running, timeout, cancellation: active.cancellation);
        final result = await _streamText(
          running,
          request,
          timeout - watch.elapsed,
          active.cancellation,
          emit,
        );
        // Recheck after the future race, before any terminal publication.
        if (active.cancellation.isCancelled ||
            _shutdownCancellation.isCancelled ||
            running.stopping ||
            running.exitCode != null ||
            !_isCurrent(running)) {
          throw const LlamaRequestException(
            '文本流已取消',
            kind: DecisionFailureKind.cancelled,
          );
        }
        running.instance = _copy(running.instance, lastTextResult: result);
        _publishRun(running);
        emit(TextStreamEvent.complete(result));
      } on _InstanceIdentityException catch (error) {
        if (running != null && permit != null) {
          _release(running, permit);
          permit = null;
          await _fail(running, error.message);
        }
        rethrow;
      } finally {
        if (running != null && permit != null) _release(running, permit);
      }
    },
  );

  Future<TextResult> _streamText(
    _Running running,
    TextRequest request,
    Duration timeout,
    DecisionCancellation cancellation,
    void Function(TextStreamEvent) emit,
  ) async {
    if (timeout <= Duration.zero) {
      throw const LlamaRequestException(
        '文本流已超时',
        kind: DecisionFailureKind.timedOut,
      );
    }
    if (cancellation.isCancelled || _shutdownCancellation.isCancelled) {
      throw const LlamaRequestException(
        '文本流已取消',
        kind: DecisionFailureKind.cancelled,
      );
    }
    final decoder = TextStreamDecoder(expectedModel: running.instance.id);
    try {
      await streamLocalSse(
        uri: running.instance.endpoint.resolve('/v1/chat/completions'),
        headers: running.headers,
        encodedJsonBody: jsonEncode(
          request.toChat(
            model: running.instance.id,
            stream: true,
            unlimitedAsNegativeOne: true,
          ),
        ),
        connectTimeout: timeout,
        totalTimeout: timeout,
        maxTotalBytes: 4 * 1024 * 1024,
        requireEventStream: true,
        allowTrailingEventWithoutBlankLine: false,
        cancellations: [_shutdownCancellation, cancellation],
        onHttpError: (statusCode, _) => throw LlamaRequestException(
          '引擎 HTTP $statusCode',
          kind: DecisionFailureKind.failed,
        ),
        onEvent: (payload) {
          if (cancellation.isCancelled ||
              running.stopping ||
              running.exitCode != null ||
              !_isCurrent(running)) {
            throw const LlamaRequestException(
              '文本流已取消',
              kind: DecisionFailureKind.cancelled,
            );
          }
          final event = decoder.add(payload);
          if (event != null) emit(event);
        },
      );
      if (cancellation.isCancelled ||
          running.stopping ||
          running.exitCode != null ||
          !_isCurrent(running)) {
        throw const LlamaRequestException(
          '文本流已取消',
          kind: DecisionFailureKind.cancelled,
        );
      }
      return decoder.finish();
    } on LlamaRequestException {
      rethrow;
    } on LocalHttpException catch (error) {
      if (error.kind == LocalHttpFailureKind.cancelled ||
          cancellation.isCancelled ||
          _shutdownCancellation.isCancelled ||
          running.stopping ||
          running.exitCode != null ||
          !_isCurrent(running)) {
        throw LlamaRequestException(
          '文本流已取消',
          kind: DecisionFailureKind.cancelled,
          rawResponse: running.safe(decoder.rawResponse),
        );
      }
      if (error.kind == LocalHttpFailureKind.timedOut) {
        throw LlamaRequestException(
          '文本流已超时',
          kind: DecisionFailureKind.timedOut,
          rawResponse: running.safe(decoder.rawResponse),
        );
      }
      if (error.kind == LocalHttpFailureKind.invalidContentType) {
        throw LlamaRequestException(
          '文本流响应不是 SSE',
          kind: DecisionFailureKind.invalidResponse,
          rawResponse: running.safe(decoder.rawResponse),
        );
      }
      if (error.kind == LocalHttpFailureKind.responseTooLarge) {
        throw LlamaRequestException(
          '文本流超过 4 MiB 上限',
          kind: DecisionFailureKind.invalidResponse,
          rawResponse: running.safe(decoder.rawResponse),
        );
      }
      if (error.kind == LocalHttpFailureKind.invalidUtf8) {
        throw LlamaRequestException(
          error.message.contains('未完整') ? '文本流事件未完整结束' : '文本流不是有效 UTF-8',
          kind: DecisionFailureKind.invalidResponse,
          rawResponse: running.safe(decoder.rawResponse),
        );
      }
      throw LlamaRequestException(
        '文本流连接失败：${error.cause ?? error.message}',
        kind: DecisionFailureKind.failed,
        rawResponse: running.safe(decoder.rawResponse),
      );
    } on TextProtocolException catch (error) {
      throw LlamaRequestException(
        error.message,
        kind: DecisionFailureKind.invalidResponse,
        rawResponse: running.safe(decoder.rawResponse),
      );
    } on IOException catch (error) {
      if (cancellation.isCancelled ||
          _shutdownCancellation.isCancelled ||
          running.stopping ||
          running.exitCode != null ||
          !_isCurrent(running)) {
        throw LlamaRequestException(
          '文本流已取消',
          kind: DecisionFailureKind.cancelled,
          rawResponse: running.safe(decoder.rawResponse),
        );
      }
      throw LlamaRequestException(
        '文本流连接失败：$error',
        kind: DecisionFailureKind.failed,
        rawResponse: running.safe(decoder.rawResponse),
      );
    }
  }

  Future<TextResult> _text(
    _Running running,
    TextRequest request,
    Duration timeout, {
    DecisionCancellation? cancellation,
  }) async {
    final raw = await _request(
      running,
      running.instance.endpoint.resolve('/v1/chat/completions'),
      timeout: timeout,
      body: request.toChat(
        model: running.instance.id,
        unlimitedAsNegativeOne: true,
      ),
      cancellation: cancellation,
    );
    final TextResult result;
    try {
      result = TextResult.parse(raw, expectedModel: running.instance.id);
    } on TextProtocolException catch (error) {
      throw LlamaRequestException(
        error.message,
        kind: DecisionFailureKind.invalidResponse,
        rawResponse: running.safe(raw),
      );
    }
    if (running.exitCode != null || running.stopping || !_isCurrent(running)) {
      throw const LlamaRequestException(
        '文本生成期间受管进程停止',
        kind: DecisionFailureKind.notReady,
      );
    }
    return result;
  }

  Future<String> _request(
    _Running running,
    Uri uri, {
    required Duration timeout,
    Map<String, Object?>? body,
    DecisionCancellation? cancellation,
    int? maxResponseBytes,
    DecisionIOTrace? ioTrace,
  }) async {
    if (timeout <= Duration.zero) {
      throw const LlamaRequestException(
        '决策已超时',
        kind: DecisionFailureKind.timedOut,
      );
    }
    if (cancellation?.isCancelled == true ||
        _shutdownCancellation.isCancelled) {
      throw const LlamaRequestException(
        '决策已取消',
        kind: DecisionFailureKind.cancelled,
      );
    }
    final encoded = body == null ? null : jsonEncode(body);
    if (encoded != null) ioTrace?.sent(encoded);
    try {
      final response = await sendLocalHttpRequest(
        method: body == null ? 'GET' : 'POST',
        uri: uri,
        headers: uri.origin == running.instance.endpoint.origin
            ? running.headers
            : const {},
        encodedJsonBody: encoded,
        connectTimeout: timeout,
        timeout: timeout,
        maxResponseBytes: maxResponseBytes,
        cancellations: [_shutdownCancellation, cancellation],
      );
      final raw = response.body;
      ioTrace?.received(raw, response.statusCode);
      if (response.statusCode != 200) {
        throw LlamaRequestException(
          running.safe(
            '引擎 HTTP ${response.statusCode}: ${raw.length > 1024 ? raw.substring(0, 1024) : raw}',
          ),
          kind: DecisionFailureKind.failed,
          rawResponse: running.safe(raw),
        );
      }
      return raw;
    } on LocalHttpException catch (error) {
      throw switch (error.kind) {
        LocalHttpFailureKind.timedOut => const LlamaRequestException(
          '决策已超时',
          kind: DecisionFailureKind.timedOut,
        ),
        LocalHttpFailureKind.cancelled => const LlamaRequestException(
          '决策已取消',
          kind: DecisionFailureKind.cancelled,
        ),
        LocalHttpFailureKind.responseTooLarge => const LlamaRequestException(
          'typed 响应超出字节上限',
          kind: DecisionFailureKind.invalidResponse,
        ),
        LocalHttpFailureKind.invalidUtf8 => const LlamaRequestException(
          '引擎响应不是有效 UTF8',
          kind: DecisionFailureKind.invalidResponse,
        ),
        LocalHttpFailureKind.invalidContentType ||
        LocalHttpFailureKind.transport => LlamaRequestException(
          '请求失败：${error.cause ?? error.message}',
          kind: DecisionFailureKind.failed,
        ),
      };
    } finally {
      ioTrace?.seal();
    }
  }

  RequestPermit _admit(_Running running, DecisionCancellation? external) {
    final permit = RequestPermit(external);
    running.active.add(permit);
    _publishRun(running);
    return permit;
  }

  void _release(_Running running, RequestPermit permit) {
    if (!running.active.remove(permit)) return;
    permit.dispose();
    _publishRun(running);
  }

  bool _isCurrent(_Running running) =>
      identical(_running[running.instance.id], running) &&
      _instances[running.instance.id]?.generation ==
          running.instance.generation;

  void _publishRun(_Running running) {
    final error = running.instance.error;
    if (error != null) {
      running.instance = _copy(running.instance, error: running.safe(error));
    }
    if (!_isCurrent(running)) return;
    running.instance = _copy(
      running.instance,
      activeRequests: running.active.length,
      hasLiveProcess: running.hasLiveOwnedProcess,
      acceptingRequests:
          !running.stopping &&
          running.exitCode == null &&
          running.instance.status == LlamaInstanceStatus.ready,
      error: running.instance.error,
    );
    _instances[running.instance.id] = running.instance;
    _publishInstances();
  }

  void _seal(_Running running) {
    running.stopping = true;
    running.startupCancellation.cancel();
    running.instance = _copy(
      running.instance,
      status: LlamaInstanceStatus.stopping,
      capabilities: const {},
    );
    for (final permit in running.active.snapshot()) {
      permit.cancellation.cancel();
    }
    _publishRun(running);
  }

  Future<void> _stopChild(_Running running) async {
    _seal(running);
    await Future.wait(
      running.active.snapshot().map((p) => p.drained.future).toList(),
    );
    try {
      if (running.exitCode == null) {
        final exited = await terminateProcess(
          exitCode: running.child.exitCode,
          sendSignal: (signal) => running.child.kill(signal),
          gracePeriod: const Duration(seconds: 5),
          killTimeout: const Duration(seconds: 5),
          rethrowSignalErrors: true,
        );
        if (!exited) {
          throw TimeoutException(
            '受管进程在 SIGKILL 后仍未退出',
            const Duration(seconds: 5),
          );
        }
      }
      _reserved.remove(running.instance.id);
      await _protect();
    } catch (error) {
      running.instance = _copy(
        running.instance,
        status: LlamaInstanceStatus.failed,
        error: '受管进程停止未完成：$error',
      );
      _publishRun(running);
      rethrow;
    }
  }

  Future<void> _fail(
    _Running running,
    String reason, {
    bool cancelled = false,
  }) async {
    reason = running.safe(reason);
    try {
      await _stopChild(running);
    } catch (cleanupError, stack) {
      final failure = LlamaEngineException(
        running.safe('$reason；受管资源收尾失败：$cleanupError'),
      );
      running.instance = _copy(
        running.instance,
        status: LlamaInstanceStatus.failed,
        capabilities: const {},
        error: failure.message,
      );
      _publishRun(running);
      Error.throwWithStackTrace(failure, stack);
    }
    running.instance = _copy(
      running.instance,
      status: cancelled
          ? LlamaInstanceStatus.stopped
          : LlamaInstanceStatus.failed,
      error: reason,
    );
    _publishRun(running);
  }

  @override
  Future<void> stop(String instanceId) {
    final running = _running[instanceId];
    if (running == null) {
      final pending = _pendingStarts[instanceId];
      if (pending == null) {
        return Future.error(const LlamaEngineException('仅可停止本应用创建的引擎进程'));
      }
      pending.cancel();
      _instances[instanceId] = _copy(
        _instances[instanceId]!,
        status: LlamaInstanceStatus.stopping,
        capabilities: const {},
        acceptingRequests: false,
      );
      _publishInstances();
      final startup = _startups.forKey(instanceId);
      return _serial(() async {
        await startup;
        final late = _running[instanceId];
        if (late != null) {
          await _stopChild(late);
          late.instance = _copy(
            late.instance,
            status: LlamaInstanceStatus.stopped,
          );
          _publishRun(late);
        } else {
          _instances[instanceId] = _copy(
            _instances[instanceId]!,
            status: LlamaInstanceStatus.stopped,
          );
          _publishInstances();
        }
      }, cleanup: true);
    }
    if (running.instance.status == LlamaInstanceStatus.stopped) {
      return Future.value();
    }
    _seal(running);
    final startup = _startups.forKey(instanceId);
    return _serial(() async {
      await startup;
      await _stopChild(running);
      running.instance = _copy(
        running.instance,
        status: LlamaInstanceStatus.stopped,
      );
      _publishRun(running);
      _pruneTemporary(instanceId);
    }, cleanup: true);
  }

  void _pruneTemporary(String alias) {
    if (!_temporaryTestIds.remove(alias)) return;
    _running.remove(alias);
    _instances.remove(alias);
    _launchIdentities.remove(alias);
  }

  @override
  Future<void> stopManaged() => _lifecycle.runRecycle(() {
    cancelInstallation();
    for (final entry in _pendingStarts.entries.toList()) {
      entry.value.cancel();
      final instance = _instances[entry.key]!;
      _instances[entry.key] = _copy(
        instance,
        status: LlamaInstanceStatus.stopping,
        capabilities: const {},
        acceptingRequests: false,
      );
    }
    _publishInstances();
    for (final running in _running.values.toList()) {
      if (!running.hasLiveOwnedProcess) continue;
      _seal(running);
    }
    return _serial(() async {
      await _awaitStartupJobs();
      final failures = <Object>[];
      for (final running in _running.values.toList()) {
        if (!running.hasLiveOwnedProcess) continue;
        try {
          await _stopChild(running);
          running.instance = _copy(
            running.instance,
            status: LlamaInstanceStatus.stopped,
          );
          _publishRun(running);
          _pruneTemporary(running.instance.id);
        } catch (error) {
          failures.add(error);
        }
      }
      if (failures.isNotEmpty) {
        throw LlamaEngineException('受管引擎回收未完成：$failures');
      }
    }, cleanup: true);
  });

  Future<void> _protect() =>
      useRegistry.update(this, _reserved.values.expand((value) => value));
  void _publishInstances() => _publish(
    LlamaEngineState(
      installation: state.installation,
      version: state.version,
      error: state.error,
      instances: List.unmodifiable(_instances.values),
    ),
  );
  LlamaInstance _copy(
    LlamaInstance value, {
    LlamaInstanceStatus? status,
    int? pid,
    String? engineServiceId,
    Uri? decisionEndpoint,
    Map<String, Object?>? decisionSourceIdentity,
    int? decisionPid,
    Map<String, String>? processEnvironment,
    EngineLaunchCommand? launchCommand,
    int? activeRequests,
    bool? acceptingRequests,
    bool? hasLiveProcess,
    Map<String, dynamic>? properties,
    DecisionResult? lastResult,
    TextResult? lastTextResult,
    DecisionBatchResult? lastBatchResult,
    Map<DecisionPrimitive, DecisionBatchResult>? typedEvidence,
    Set<LlamaCapability>? capabilities,
    String? error,
  }) => LlamaInstance(
    id: value.id,
    generation: value.generation,
    installationId: value.installationId,
    engineServiceId: engineServiceId ?? value.engineServiceId,
    processEnvironment: processEnvironment ?? value.processEnvironment,
    launchCommand: launchCommand ?? value.launchCommand,
    binaryVersion: value.binaryVersion,
    binarySha256: value.binarySha256,
    asset: value.asset,
    endpoint: value.endpoint,
    decisionEndpoint: decisionEndpoint ?? value.decisionEndpoint,
    decisionSourceIdentity:
        decisionSourceIdentity ?? value.decisionSourceIdentity,
    decisionPid: decisionPid ?? value.decisionPid,
    status: status ?? value.status,
    pid: pid ?? value.pid,
    activeRequests: activeRequests ?? value.activeRequests,
    acceptingRequests: acceptingRequests ?? value.acceptingRequests,
    hasLiveProcess: hasLiveProcess ?? value.hasLiveProcess,
    properties: properties ?? value.properties,
    lastResult: lastResult ?? value.lastResult,
    lastTextResult: lastTextResult ?? value.lastTextResult,
    lastBatchResult: lastBatchResult ?? value.lastBatchResult,
    typedEvidence: typedEvidence ?? value.typedEvidence,
    capabilities: capabilities ?? value.capabilities,
    error: error,
  );
  Future<T> _serial<T>(Future<T> Function() work, {bool cleanup = false}) {
    if (_shuttingDown && !cleanup) return Future.error(StateError('引擎正在退出'));
    return _queue.run(
      work,
      checkAdmission: () {
        if (_shuttingDown && !cleanup) throw StateError('引擎正在退出');
      },
    );
  }

  void beginShutdown() => _lifecycle.beginShutdown(
    bumpEpochOnShutdown: false,
    onBegin: cancelInstallation,
  );

  @override
  Future<void> shutdown() => _lifecycle.runShutdown(() {
    beginShutdown();
    return _drainAndStop();
  });

  Future<void> _drainAndStop() async {
    await _operations;
    await _awaitStartupJobs();
    final errors = <Object>[];
    for (final running in _running.values.toList()) {
      if (!running.hasLiveOwnedProcess) continue;
      try {
        await stop(running.instance.id);
      } catch (error) {
        errors.add(error);
      }
    }
    if (errors.isNotEmpty || hasLiveInstances) {
      throw StateError('引擎退出未完成：${errors.join('; ')}');
    }
  }

  Future<void> redownload({File? verifiedArchive}) =>
      _redownloadImpl(verifiedArchive: verifiedArchive);

  Future<void> install({File? verifiedArchive}) =>
      _installImpl(verifiedArchive: verifiedArchive);

  Future<void> readParameters() => _readParametersImpl();

  Future<void> refreshInstallation() => _refreshInstallationImpl();

  bool get hasLiveInstances =>
      _startups.hasActiveJobs ||
      _reserved.isNotEmpty ||
      _running.values.any((running) => running.hasLiveOwnedProcess);

  Future<void> detachLinked({Future<void> Function()? persistRemoval}) =>
      _detachLinkedImpl(persistRemoval: persistRemoval);

  Future<LlamaRemovalPlan> prepareRemoval() => _prepareRemovalImpl();

  Future<void> removeInstallation(
    LlamaRemovalPlan plan, {
    required bool confirmed,
  }) => _removeInstallationImpl(plan, confirmed: confirmed);

  void _publish(LlamaEngineState value) {
    _state = LlamaEngineState(
      installation: value.installation,
      version: value.version,
      error: value.error,
      instances: List.unmodifiable(_instances.values),
    );
    if (!_changes.isClosed) _changes.add(_state);
  }

  void close() {
    unawaited(engineLogs.close());
    _changes.close();
  }
}
