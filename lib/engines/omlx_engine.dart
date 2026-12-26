import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'engine_redownload.dart';

import 'dart:math';

import 'package:crypto/crypto.dart';

import '../gateway/chat_protocol.dart';
import 'engine_runtime.dart';
import 'engine_logs.dart';
import '../gateway/jev_debug.dart';
import 'engine_launch_configuration.dart';
import 'engine_parameter_recognition.dart';
import '../platform/ephemeral_port_allocator.dart';
import 'local_inference_http_client.dart';
import '../platform/managed_process_runner.dart';
import '../storage/model_library.dart';
import '../storage/model_use_registry.dart';
import 'native_text_api.dart';
import 'runtime_lifecycle_coordinator.dart';
import 'runtime_monitor.dart';
import 'engine_install_progress.dart';
import 'managed_engine_release.dart';

part 'omlx_engine_models.dart';
part 'omlx_engine_installation.dart';

class OmlxEngine
    implements
        EngineRuntime,
        RuntimeMonitorSource,
        EngineLogSource,
        NativeTextRuntime {
  OmlxEngine({
    required this.installationDirectory,
    ManagedEngineRelease? release,
    OmlxProcessIO? io,
    this._library,
    OmlxPoolIO? poolIo,
    this._useRegistry,
    this._poolLoadTimeout = const Duration(seconds: 120),
    this._poolStopTimeout = const Duration(seconds: 20),
    EngineLogBuffer? engineLogs,
  }) : _selectedRelease =
           release ??
           ManagedEngineRelease(
             family: EngineFamily.omlx,
             tag: 'v0.7.0',
             url: Uri.parse(artifactUrl),
             sha256: dmgDigest,
             sizeBytes: 830879938,
           ),
       io = io ?? NativeOmlxProcessIO(),
       _poolIo = poolIo ?? const NativeOmlxPoolIO(),
       engineLogs = engineLogs ?? EngineLogBuffer(),
       _ownsLogs = engineLogs == null;
  @override
  final EngineLogBuffer engineLogs;
  final bool _ownsLogs;
  static const dmgDigest =
      '2e3bb06ac6ee7f50986ba1417e909d432ccd2be471db752a4a2d3b5651e3bce0';
  static const artifactUrl =
      'https://github.com/jundot/omlx/releases/download/v0.7.0/oMLX-0.7.0-macos26-27.dmg';
  static const builderPath =
      '/Users/cryingneko/Workspace/omlx/omlx/packaging/_export/cpython-3.11/lib/python3.11/site-packages';
  final OmlxProcessIO io;
  final Directory installationDirectory;
  ManagedEngineRelease _selectedRelease;
  ManagedEngineRelease get release => _selectedRelease;
  void selectRelease(ManagedEngineRelease value) {
    assertRemovable();
    if (value.family != EngineFamily.omlx ||
        state.status == OmlxInstallationStatus.installing) {
      throw const OmlxException('oMLX 发行选择无效或安装尚未结束');
    }
    _selectedRelease = value;
  }

  final _changes = StreamController<OmlxState>.broadcast();
  OmlxState _state = const OmlxState(
    status: OmlxInstallationStatus.notInstalled,
  );
  final _inspectionResiduals = <String>{};
  OmlxState get state => _state;
  Stream<OmlxState> get changes => _changes.stream;
  EngineInstallProgress? installationProgress;
  final _downloadTicks = StreamController<void>.broadcast();
  Stream<void> get downloadTicks => _downloadTicks.stream;
  EngineInstallTiming? _installTiming;
  DecisionCancellation? _downloadCancellation;
  void cancelInstallation() {
    if (_state.status != OmlxInstallationStatus.installing) return;
    _downloadCancellation?.cancel();
    _lifecycle.bumpEpoch();
  }

  void _installProgress(
    EngineInstallPhase phase,
    int bytes, {
    double bytesPerSecond = 0,
    String? error,
  }) {
    final bytesOnly =
        phase == EngineInstallPhase.downloading &&
        installationProgress?.phase == phase;
    (_installTiming ??= EngineInstallTiming('omlx')).enter(phase.name);
    installationProgress = EngineInstallProgress(
      phase,
      received: bytes,
      total: release.sizeBytes,
      bytesPerSecond: bytesPerSecond,
      error: error,
    );
    if (!installationProgress!.active) _installTiming = null;
    if (_changes.isClosed) return;
    if (bytesOnly) {
      _downloadTicks.add(null);
    } else {
      _changes.add(_state);
    }
  }

  final _lifecycle = RuntimeLifecycleCoordinator(
    cacheShutdownSuccess: false,
    cacheRecycleSuccess: false,
  );
  int get _epoch => _lifecycle.epoch;
  bool get _closed => _lifecycle.isShuttingDown;
  bool get _held => _lifecycle.isRecycling;
  final _queue = SerialOperationQueue();
  Future<void> get _operations => _queue.idle;
  final _admissionHoldsGate = AdmissionHoldGate();
  int get _admissionHolds => _admissionHoldsGate.count;
  bool _redownloading = false;
  final ModelLibrary? _library;
  final OmlxPoolIO _poolIo;
  final ModelUseRegistry? _useRegistry;
  final Duration _poolLoadTimeout;
  final Duration _poolStopTimeout;
  final List<_OmlxRun> _runs = <_OmlxRun>[];
  final _configured = <String, OmlxEngine>{};
  final _configuredStartsMap = <String, Future<RuntimeInstance>>{};
  int _configuredGeneration = 0;
  final _configuredSubscriptions = <String, StreamSubscription<OmlxState>>{};
  Directory? _selectedBundle;
  EngineLaunchConfiguration? _selectedConfiguration;
  String? _selectedModelDirectory;
  String? _launchInstanceId;
  int? _launchRevision;
  bool _temporaryTest = false;
  String? _runtimePrefix;
  _OmlxPool? _startingPool;
  _OmlxPool? _pool;
  final _poolOperationQueue = SerialOperationQueue();
  int _runtimeIds = 0;
  int _poolGeneration = 0;
  final _runtimeStartsSet = TrackedJobSet<String, RuntimeInstance>();
  void Function() holdInstallationAdmission() {
    cancelInstallation();
    _lifecycle.bumpEpoch();
    return _admissionHoldsGate.acquire();
  }

  Directory get _versionDirectory =>
      Directory('${installationDirectory.path}/${release.version}');
  Directory get bundle =>
      _selectedBundle ?? Directory('${_versionDirectory.path}/oMLX.app');
  File get _marker => File('${_versionDirectory.path}/installation.json');
  void _set(OmlxState state) {
    _state = _inspectionResiduals.isEmpty
        ? state
        : OmlxState(
            status: OmlxInstallationStatus.failed,
            receipt: state.receipt,
            error: state.error ?? 'oMLX 私有检查目录清理未完成',
            residualDirectory:
                state.residualDirectory ?? _inspectionResiduals.first,
            ownedDevice: state.ownedDevice,
          );
    if (!_changes.isClosed) _changes.add(_state);
  }

  Future<T> _serial<T>(Future<T> Function(int epoch) work) {
    if (_closed || _held || _admissionHolds != 0) {
      return Future.error(const OmlxException('oMLX 安装管理正在退出或回收'));
    }
    final epoch = _epoch;
    return _queue.run(() {
      _check(epoch);
      return work(epoch);
    });
  }

  void _check(int epoch) {
    if (_closed || epoch != _epoch) throw const OmlxException('oMLX 操作已取消');
  }

  bool get hasLiveInstances =>
      _configuredStartsMap.isNotEmpty ||
      _runtimeStartsSet.hasActiveJobs ||
      _startingPool != null ||
      _pool?.dead == false ||
      _configured.values.any((engine) => engine.hasLiveInstances) ||
      runtimeInstances.any(
        (run) =>
            run.hasLiveProcess || run.status == RuntimeInstanceStatus.starting,
      );

  void assertRemovable() {
    if (hasLiveInstances) {
      throw const OmlxException('请先停止该引擎的模型实例');
    }
  }

  Future<OmlxReceipt> readParameters(
    Directory app, {
    OmlxReceipt? previousReceipt,
  }) => _readParametersImpl(app, previousReceipt: previousReceipt);

  Future<OmlxReceipt> inspectLinked(
    Directory app, {
    OmlxReceipt? previousReceipt,
  }) => _inspectLinkedImpl(app, previousReceipt: previousReceipt);

  Future<String> linkedDigest(Directory app) => _linkedDigestImpl(app);

  Future<void> redownload({File? verifiedArtifact}) =>
      _redownloadImpl(verifiedArtifact: verifiedArtifact);

  Future<void> install({File? verifiedArtifact}) =>
      _installImpl(verifiedArtifact: verifiedArtifact);

  Future<void> refreshInstallation() => _refreshInstallationImpl();

  Future<OmlxRemovalPlan> prepareRemoval() => _prepareRemovalImpl();

  Future<void> removeInstallation(
    OmlxRemovalPlan plan, {
    required bool confirmed,
  }) => _removeInstallationImpl(plan, confirmed: confirmed);

  Future<void> removeSupersededInstallation(
    OmlxRemovalPlan plan, {
    Set<String> protectedPaths = const {},
  }) => _removeSupersededInstallationImpl(plan, protectedPaths: protectedPaths);

  // ---------------------------------------------------------------------
  // Owned oMLX model pool (docs/spec.md A04/A05/A07).
  //
  // Installed ≠ Started ≠ Ready. One owned front-end serve process per pool
  // generation; enablement is pin-only settings + fallback-false readback +
  // physical load + physical-row reconciliation. Inference only follows explicit requests. The
  // request fence rejects unknown/cold/disabled/drifted selections without
  // hidden retries or background loads.
  // ---------------------------------------------------------------------

  Future<T> _poolSerial<T>(Future<T> Function() work) =>
      _poolOperationQueue.run(work);

  @override
  List<RuntimeInstance> get runtimeInstances => List.unmodifiable([
    ..._runs.map((run) => run.snapshot()),
    for (final child in _configured.values) ...child.runtimeInstances,
  ]);

  OmlxEngine? _configuredOwner(String id) => _configured.values
      .where((child) => child.runtimeInstances.any((run) => run.id == id))
      .singleOrNull;

  @override
  Future<RuntimeTelemetry> readTelemetry(
    String instanceId, {
    required DecisionCancellation cancellation,
  }) async {
    final owner = _configuredOwner(instanceId);
    if (owner != null) {
      return owner.readTelemetry(instanceId, cancellation: cancellation);
    }
    final run = _admitRun(instanceId);
    final uri = run.pool
        .uri('/admin/api/stats')
        .replace(queryParameters: {'model': run.modelId, 'scope': 'session'});
    final raw = await readMonitorHttp(
      uri,
      cancellation: cancellation,
      headers: {'cookie': 'omlx_admin_session=${run.pool.cookie}'},
    );
    if (cancellation.isCancelled || !identical(_admitRun(instanceId), run)) {
      throw StateError('实例已变化');
    }
    return RuntimeTelemetry.omlx(
      jsonDecode(raw),
      run.modelId,
      modelScoped: true,
    );
  }

  EngineLaunchCommand? actualCommandFor(String id) {
    final owner = _configuredOwner(id);
    if (owner != null) return owner.actualCommandFor(id);
    return _runs.where((run) => run.id == id).firstOrNull?.pool.command;
  }

  String? actualVersionFor(String id) {
    final owner = _configured.values
        .where((child) => child.runtimeInstances.any((run) => run.id == id))
        .firstOrNull;
    return (owner ?? this)._state.receipt?.parameterRecognition?.version;
  }

  EngineLaunchCommand previewLaunch(
    EngineLaunchConfiguration configuration, {
    Directory? sourceBundle,
    EngineParameterRecognition? recognition,
  }) => _composePoolCommand(
    configuration,
    sourceBundle ?? bundle,
    '<仅包含所选模型的运行目录>',
    '<启动时分配的私有数据目录>',
    '<启动时分配的端口>',
    recognition: recognition,
    provisional: true,
  );

  EngineLaunchCommand _composePoolCommand(
    EngineLaunchConfiguration configuration,
    Directory app,
    String modelRoot,
    String basePath,
    String port, {
    EngineParameterRecognition? recognition,
    bool provisional = false,
  }) {
    final parameters = configuration.command(
      executable: '${app.path}/Contents/MacOS/omlx-cli',
      modelPath: '',
      recognition: recognition,
    );
    return EngineLaunchCommand(
      executable: '${app.path}/Contents/MacOS/omlx-cli',
      provisional: provisional,
      arguments: [
        'serve',
        '--model-dir',
        modelRoot,
        '--host',
        '127.0.0.1',
        '--port',
        port,
        '--base-path',
        basePath,
        '--no-hf-cache',
        ...parameters.arguments,
      ],
      overriddenForm: parameters.overriddenForm,
      notices: parameters.notices,
    );
  }

  Future<RuntimeInstance> startWithConfiguration(
    String artifactId,
    EngineLaunchConfiguration configuration, {
    required String launchInstanceId,
    required int launchRevision,
    Directory? sourceBundle,
    OmlxReceipt? sourceReceipt,
    DecisionCancellation? cancellation,
    bool temporaryTest = false,
  }) {
    if (_closed ||
        _held ||
        _redownloading ||
        _admissionHolds != 0 ||
        _lifecycle.isStartAdmissionHeld) {
      return Future.error(const OmlxException('oMLX 启动准入已关闭'));
    }
    final pending = _configuredStartsMap[launchInstanceId];
    if (pending != null) return pending;
    final operation = _startConfigured(
      artifactId,
      configuration,
      launchInstanceId,
      launchRevision,
      sourceBundle ?? bundle,
      sourceReceipt ?? _state.receipt,
      cancellation,
      temporaryTest,
    );
    _configuredStartsMap[launchInstanceId] = operation;
    unawaited(
      operation.then<void>(
        (_) {
          _configuredStartsMap.remove(launchInstanceId);
        },
        onError: (Object _) {
          _configuredStartsMap.remove(launchInstanceId);
        },
      ),
    );
    return operation;
  }

  Future<RuntimeInstance> _startConfigured(
    String artifactId,
    EngineLaunchConfiguration configuration,
    String launchInstanceId,
    int launchRevision,
    Directory sourceBundle,
    OmlxReceipt? receipt,
    DecisionCancellation? cancellation,
    bool temporaryTest,
  ) async {
    if (configuration.family != EngineFamily.omlx || receipt == null) {
      throw const OmlxException('oMLX 参数或安装收据不可用');
    }
    configuration.validateArgumentText();
    final previous = _configured[launchInstanceId];
    if (previous != null) {
      final ready = previous.runtimeInstances.where(
        (run) =>
            run.status == RuntimeInstanceStatus.ready && run.hasLiveProcess,
      );
      if (ready.length == 1) return ready.single;
      if (previous.runtimeInstances.any((run) => run.hasLiveProcess)) {
        throw const OmlxException('oMLX 实例仍有未释放的运行资源');
      }
      await previous.shutdown();
      await _configuredSubscriptions.remove(launchInstanceId)?.cancel();
      previous.close();
      _configured.remove(launchInstanceId);
    }
    final library = _library;
    if (library == null) throw const OmlxException('oMLX 没有已关联模型库');
    final artifact = library.state.artifacts
        .where((asset) => asset.id == artifactId)
        .singleOrNull;
    if (artifact == null) throw const OmlxException('oMLX 模型引用缺失');
    final directory = await _modelDirectory(artifact);
    if (_closed ||
        _held ||
        _lifecycle.isStartAdmissionHeld ||
        cancellation?.isCancelled == true) {
      throw const OmlxException('oMLX 启动已取消');
    }
    final child =
        OmlxEngine(
            installationDirectory: installationDirectory,
            release: release,
            io: io,
            library: library,
            poolIo: _poolIo,
            useRegistry: _useRegistry,
            poolLoadTimeout: _poolLoadTimeout,
            poolStopTimeout: _poolStopTimeout,
            engineLogs: engineLogs,
          )
          .._selectedBundle = sourceBundle
          .._selectedConfiguration = configuration
          .._selectedModelDirectory = directory
          .._launchInstanceId = launchInstanceId
          .._launchRevision = launchRevision
          .._temporaryTest = temporaryTest
          .._runtimePrefix = '$launchInstanceId-${++_configuredGeneration}';
    _configured[launchInstanceId] = child;
    _configuredSubscriptions[launchInstanceId] = child.changes.listen(
      (_) => _set(_state),
    );
    final removeCancellation = cancellation?.listen(child.beginShutdown);
    try {
      child._set(
        OmlxState(status: OmlxInstallationStatus.installed, receipt: receipt),
      );
      if (_closed || cancellation?.isCancelled == true) {
        throw const OmlxException('oMLX 启动已取消');
      }
      return await child.startRuntime(artifactId);
    } catch (error) {
      try {
        await child.shutdown();
      } catch (cleanup) {
        throw OmlxException('$error；运行资源收尾失败：$cleanup');
      }
      // A child that never ran has nothing left to show or to clean up.
      if (!child.hasLiveInstances) {
        await _disposeConfigured(launchInstanceId, child);
      }
      rethrow;
    } finally {
      removeCancellation?.call();
    }
  }

  @override
  void Function() holdStartAdmission() => _lifecycle.holdStartAdmission();

  @override
  Future<RuntimeInstance> startRuntime(String artifactId) {
    if (_closed ||
        _held ||
        _redownloading ||
        _admissionHolds != 0 ||
        _lifecycle.isStartAdmissionHeld) {
      return Future.error(const OmlxException('oMLX 安装管理正在退出或回收'));
    }
    final epoch = _epoch;
    final operation = _poolSerial(() => _startRuntime(artifactId, epoch));
    return _runtimeStartsSet.track(operation);
  }

  Future<RuntimeInstance> _startRuntime(String artifactId, int epoch) async {
    _checkRuntimeStart(epoch);
    if (_state.status != OmlxInstallationStatus.installed ||
        _state.receipt == null) {
      throw const OmlxException('oMLX 尚未通过安装核验，模型池不可用');
    }
    final library = _library;
    if (library == null) {
      throw const OmlxException('oMLX 模型池需要已扫描的模型库');
    }
    final artifact = library.state.artifacts
        .where((asset) => asset.id == artifactId)
        .singleOrNull;
    if (artifact == null) throw const OmlxException('oMLX 模型引用缺失');
    if (artifact.format != 'Safetensors') {
      throw const OmlxException('oMLX 需要 Safetensors 模型');
    }
    final directory = await _modelDirectory(artifact);
    _checkRuntimeStart(epoch);
    final modelId = _baseName(directory);
    for (final run in _runs.toList()) {
      if (run.artifactId != artifactId) continue;
      if (run.status == RuntimeInstanceStatus.ready) {
        return run.snapshot();
      }
      if (run.status == RuntimeInstanceStatus.stopped ||
          (run.status == RuntimeInstanceStatus.failed && !run.hasLiveProcess)) {
        // A terminal run without a live process is replaced, keeping one
        // visible run per enabled artifact.
        _runs.remove(run);
        continue;
      }
      throw const OmlxException('oMLX 实例正在停止或回收，请稍后重试');
    }
    final pool = await _ensurePool();
    _checkRuntimeStart(epoch);
    final run = _OmlxRun(
      id: '${_runtimePrefix ?? 'omlx'}-${++_runtimeIds}',
      launchInstanceId: _launchInstanceId,
      launchRevision: _launchRevision,
      temporaryTest: _temporaryTest,
      artifactId: artifactId,
      modelId: modelId,
      directory: directory,
      filePaths: artifact.files.map((file) => file.path).toSet(),
      pool: pool,
    );
    _runs.add(run);
    await _syncUseRegistration();
    var loaded = false;
    try {
      await _pin(pool, modelId, true);
      _checkRuntimeStart(epoch);
      await _load(pool, modelId);
      loaded = true;
      await _checkPhysicalRow(pool, run);
      _checkRuntimeStart(epoch);
      run.status = RuntimeInstanceStatus.ready;
      run.acceptingRequests = true;
      await _syncUseRegistration();
      return run.snapshot();
    } catch (error) {
      Object? cleanupFailure;
      if (loaded) {
        try {
          await _unload(pool, modelId);
        } catch (cleanup) {
          cleanupFailure = cleanup;
        }
      }
      run.status = RuntimeInstanceStatus.failed;
      run.acceptingRequests = false;
      run.hasLiveProcess = cleanupFailure != null || (_closed && !pool.dead);
      run.error = pool.redact(
        '$error${cleanupFailure == null ? '' : '；卸载失败：$cleanupFailure'}',
      );
      await _syncUseRegistration();
      throw OmlxException(run.error!);
    }
  }

  void _checkRuntimeStart(int epoch) {
    _check(epoch);
    if (_held || _lifecycle.isStartAdmissionHeld) {
      throw const OmlxException('oMLX 启动已取消');
    }
  }

  Future<String> _modelDirectory(LibraryArtifact artifact) async {
    if (artifact.files.isEmpty) {
      throw const OmlxException('oMLX 资产没有可核验文件');
    }
    final directories = <String>{};
    for (final file in artifact.files) {
      final resolved = await File(file.path).resolveSymbolicLinks();
      directories.add(_dirName(resolved));
    }
    if (directories.length != 1) {
      throw const OmlxException('oMLX 资产文件组不符合单目录冻结形态');
    }
    return directories.single;
  }

  Future<_OmlxPool> _ensurePool() async {
    final existing = _pool;
    if (existing != null && !existing.dead) return existing;
    if (existing != null) {
      existing.child.kill(ProcessSignal.sigkill);
      existing.client.close(force: true);
      await _retirePoolBase(existing);
      _pool = null;
    }
    final pool = await _spawnPool();
    _pool = pool;
    return pool;
  }

  Future<_OmlxPool> _spawnPool() async {
    final rootPath = _library?.state.rootPath;
    if (rootPath == null) {
      throw const OmlxException('oMLX 模型库尚未扫描');
    }
    var modelRoot = await Directory(rootPath).resolveSymbolicLinks();
    final generation = ++_poolGeneration;

    final base = await _privateDirectory('.pool-');
    if (_selectedModelDirectory != null) {
      final root = await Directory('${base.path}/models').create();
      await Link('${root.path}/${_baseName(_selectedModelDirectory!)}')
          .create(_selectedModelDirectory!);
      modelRoot = root.path;
    }
    OmlxPoolChild? child;
    _OmlxPool? spawned;
    PortReservation? portReservation;
    try {
      // Check bundle ownership before reserving the port so multi-second stat
      // sweeps never widen the port-reservation TOCTOU window.
      await _bundleOwnership(bundle);
      final apiKey = _poolSecret('k');
      final signingSecret = _poolSecret('s');
      for (var portAttempt = 0; portAttempt < 3; portAttempt++) {
        final stderrTail = BoundedTailBuffer(4096);
        try {
          portReservation = await EphemeralPortAllocator.instance.reserve();
          final port = portReservation.port;
          final settings = <String, Object?>{
            'version': '1.0',
            'server': {
              'host': '127.0.0.1',
              'port': port,
              // Real default 'chunk' emits keepalive frames whose model is the
              // literal string 'keepalive', breaking decoder binding (#23).
              'sse_keepalive_mode': 'off',
            },
            'model': {
              'model_dirs': [modelRoot],
              'model_fallback': false,
            },
            'auth': {
              'api_key': apiKey,
              'secret_key': signingSecret,
              'skip_api_key_verification': false,
              'allow_unauthenticated_inference': false,
              'sub_keys': <Object?>[],
            },
          };
          final settingsFile = File('${base.path}/settings.json');
          await settingsFile.writeAsString(jsonEncode(settings));
          await _run('/bin/chmod', [
            '600',
            settingsFile.path,
          ], timeout: const Duration(seconds: 10));

          final command = _composePoolCommand(
            _selectedConfiguration ??
                EngineLaunchConfiguration(family: EngineFamily.omlx),
            bundle,
            modelRoot,
            base.path,
            '$port',
            recognition: _state.receipt?.parameterRecognition,
          );
          child = await _poolIo.start(
            command.executable,
            command.arguments,
            workingDirectory: base.path,
            environment: {
              'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
              'HOME': base.path,
              'LC_ALL': 'C',
            },
          );
          final pool = _OmlxPool(
            generation: generation,
            command: command,
            child: child,
            base: base,
            port: port,
            apiKey: apiKey,
            signingSecret: signingSecret,
            client: HttpClient()
              ..connectionTimeout = const Duration(seconds: 15),
          );
          spawned = pool;
          // Bind redaction to this pool's credentials before consuming any output.
          unawaited(
            child.exitCode.then(
              (code) => _onPoolExit(pool, code),
              onError: (Object _) {},
            ),
          );
          for (final output in [
            (child.stdout, 'stdout'),
            (child.stderr, 'stderr'),
          ]) {
            engineLogs.capture(
              output.$1,
              engine: 'oMLX · ${release.tag}',
              instance: _launchInstanceId ?? 'oMLX 服务 $generation',
              channel: output.$2,
              onBytes: output.$2 != 'stderr'
                  ? null
                  : (bytes) => stderrTail.addBytes(bytes),
              redact: (line) =>
                  sealDebugJson({
                        'credentials': [
                          {'api_key': pool.apiKey},
                          {'api_key': pool.signingSecret},
                          {'cookie': pool.cookie},
                        ],
                        'message': line,
                      })['message']
                      as String,
            );
          }
          _startingPool = pool;
          await _awaitHealth(pool);
          portReservation.release();
          portReservation = null;
          pool.cookie = await _login(pool);
          await _enforceFallback(pool);
          await _reconcileStale(pool);
          _startingPool = null;
          return pool;
        } catch (error) {
          portReservation?.release();
          portReservation = null;
          if (spawned?.dead == true && stderrTail.isEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          final logText = '$error\n$stderrTail';
          final isAddrInUse = isAddressInUseLog(logText);
          if (portAttempt < 2 &&
              !_closed &&
              !_held &&
              (spawned?.dead ?? false) &&
              isAddrInUse) {
            _startingPool = null;
            spawned?.client.close(force: true);
            spawned = null;
            child?.kill(ProcessSignal.sigkill);
            if (child != null) {
              try {
                await child.exitCode.timeout(_poolStopTimeout);
              } catch (_) {}
            }
            child = null;
            continue;
          }
          rethrow;
        }
      }
      throw const OmlxException('oMLX 服务端口分配失败');
    } catch (_) {
      portReservation?.release();
      _startingPool = null;
      spawned?.client.close(force: true);
      child?.kill(ProcessSignal.sigkill);
      if (child != null) {
        try {
          await child.exitCode.timeout(_poolStopTimeout);
        } catch (_) {
          // The base below is still removed; the original failure is reported.
        }
      }
      try {
        await base.delete(recursive: true);
      } catch (_) {
        // An owned residual base is safe; the next spawn uses a fresh one.
      }
      rethrow;
    }
  }

  static String _poolSecret(String prefix) {
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256));
    return '$prefix-${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
  }

  Future<void> _onPoolExit(_OmlxPool pool, int code) async {
    if (pool.retired || pool.dead) return;
    pool.dead = true;
    await _poolSerial(() async {
      if (pool.retired ||
          (!identical(_pool, pool) && !identical(_startingPool, pool))) {
        return;
      }
      for (final run in _runs) {
        if (!identical(run.pool, pool) ||
            (run.status != RuntimeInstanceStatus.ready &&
                run.status != RuntimeInstanceStatus.starting)) {
          continue;
        }
        run.status = RuntimeInstanceStatus.failed;
        run.acceptingRequests = false;
        run.hasLiveProcess = false;
        run.error = 'oMLX 服务进程意外退出';
        for (final op in run.inFlight.snapshot()) {
          op.cancel(
            const OmlxRequestException(
              OmlxRequestKind.serviceFailed,
              'oMLX 服务进程意外退出',
            ),
          );
        }
      }
      await _syncUseRegistration();
    });
  }

  Future<void> _awaitHealth(_OmlxPool pool) async {
    final deadline = DateTime.now().add(_poolLoadTimeout);
    while (true) {
      if (_closed || _held) throw const OmlxException('oMLX 启动已取消');
      if (pool.dead) {
        throw const OmlxException('oMLX 服务进程在启动期退出');
      }
      try {
        final request = await pool.client.getUrl(pool.uri('/health'));
        final response = await request.close().timeout(
          const Duration(seconds: 2),
        );
        await response.drain<void>();
        if (response.statusCode == 200) return;
      } catch (_) {
        // Not up yet; keep polling until the deadline.
      }
      if (DateTime.now().isAfter(deadline)) {
        throw const OmlxException('oMLX 服务健康检查超时');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<String> _login(_OmlxPool pool) async {
    final request = await pool.client.postUrl(pool.uri('/admin/api/login'));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'api_key': pool.apiKey, 'remember': false}));
    final response = await request.close().timeout(_poolLoadTimeout);
    final body = await utf8.decoder.bind(response).join();
    if (response.statusCode != 200) {
      throw OmlxException('oMLX 管理会话登录失败：${pool.redact(body)}');
    }
    for (final header in response.headers['set-cookie'] ?? const <String>[]) {
      final match = RegExp(r'omlx_admin_session=([^;\s]+)').firstMatch(header);
      if (match != null) return match.group(1)!;
    }
    throw const OmlxException('oMLX 管理会话缺少登录凭据');
  }

  Future<Map<String, Object?>> _admin(
    _OmlxPool pool,
    String method,
    String path,
    Map<String, Object?>? body,
  ) async {
    final request = await pool.client.openUrl(method, pool.uri(path));
    request.headers.contentType = ContentType.json;
    request.headers.set('cookie', 'omlx_admin_session=${pool.cookie}');
    if (body != null) request.write(jsonEncode(body));
    final response = await request.close().timeout(_poolLoadTimeout);
    final text = await utf8.decoder.bind(response).join();
    if (response.statusCode != 200) {
      throw OmlxException('oMLX 管理请求失败：${pool.redact(text)}');
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const OmlxException('oMLX 管理响应无法投影');
    }
    return Map<String, Object?>.from(decoded);
  }

  Future<String> _bearer(
    _OmlxPool pool,
    String method,
    String path,
    Map<String, Object?>? body, {
    Duration? timeout,
    Set<HttpClientRequest>? track,
  }) async {
    final request = await pool.client.openUrl(method, pool.uri(path));
    // A tracked request can be aborted on its own (shutdown / recycle) without
    // closing the shared client that the unload of other models still needs.
    track?.add(request);
    try {
      if (track != null && (_closed || _held)) request.abort();
      request.headers.set('authorization', 'Bearer ${pool.apiKey}');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close().timeout(
        timeout ?? _poolLoadTimeout,
      );
      final text = await utf8.decoder.bind(response).join();
      if (response.statusCode != 200) {
        throw OmlxException('oMLX 服务请求失败：${pool.redact(text)}');
      }
      return text;
    } finally {
      track?.remove(request);
    }
  }

  Future<void> _pin(_OmlxPool pool, String modelId, bool pinned) async {
    final response = await _admin(
      pool,
      'PUT',
      '/admin/api/models/$modelId/settings',
      {'is_pinned': pinned},
    );
    final settings = response['settings'];
    if (settings is! Map || settings['is_pinned'] != pinned) {
      throw const OmlxException('oMLX 模型 pin 设置读回失败');
    }
  }

  Future<void> _enforceFallback(_OmlxPool pool) async {
    final response = await _admin(pool, 'POST', '/admin/api/global-settings', {
      'model_fallback': false,
    });
    // Real packaged 0.7.0 acknowledges with {success, runtime_applied} and
    // does not echo the settings (issue #22); a settings echo is absent.
    final applied = response['runtime_applied'];
    if (response['success'] != true ||
        applied is! List ||
        !applied.contains('model_fallback')) {
      throw const OmlxException('oMLX model_fallback 设置未被接受');
    }
    // Read back via GET. The raw body carries live credentials, so only the
    // nested flag is projected in memory; the body never reaches exceptions,
    // logs, snapshots, or evidence.
    final readback = await _admin(
      pool,
      'GET',
      '/admin/api/global-settings',
      null,
    );
    final model = readback['model'];
    if (model is! Map || model['model_fallback'] != false) {
      throw const OmlxException('oMLX model_fallback 读回失败');
    }
  }

  /// A resurrected pin or load from a previous service state is unwound
  /// before any enablement work of this generation.
  Future<void> _reconcileStale(_OmlxPool pool) async {
    final text = await _bearer(pool, 'GET', '/v1/models/status', null);
    final decoded = jsonDecode(text);
    if (decoded is! Map || decoded['models'] is! List) {
      throw const OmlxException('oMLX 状态响应无法投影');
    }
    for (final row in decoded['models'] as List) {
      if (row is! Map || row['source_model_id'] != null) continue;
      final id = row['id'];
      if (id is! String) continue;
      if (row['pinned'] == true) await _pin(pool, id, false);
      if (row['loaded'] == true) await _unload(pool, id);
    }
  }

  Future<void> _load(_OmlxPool pool, String modelId) async {
    try {
      await _bearer(
        pool,
        'POST',
        '/v1/models/$modelId/load',
        const {},
        track: pool.loadRequests,
      );
    } on OmlxException catch (error) {
      throw OmlxException('oMLX 模型物理装载失败：${pool.redact(error.message)}');
    }
  }

  Future<void> _unload(_OmlxPool pool, String modelId) async {
    try {
      await _bearer(pool, 'POST', '/v1/models/$modelId/unload', const {});
    } on OmlxException catch (error) {
      // An unload rejected because the row is already unloaded still
      // satisfies the exact lifecycle; anything else keeps evidence.
      final row = await _physicalRow(pool, modelId);
      if (row['loaded'] != false) {
        throw OmlxException('oMLX 模型卸载失败：${pool.redact(error.message)}');
      }
    }
  }

  Future<Map<String, Object?>> _physicalRow(
    _OmlxPool pool,
    String modelId,
  ) async {
    final text = await _bearer(pool, 'GET', '/v1/models/status', null);
    final decoded = jsonDecode(text);
    if (decoded is! Map || decoded['models'] is! List) {
      throw const OmlxException('oMLX 状态响应无法投影');
    }
    for (final row in decoded['models'] as List) {
      if (row is Map &&
          row['id'] == modelId &&
          row['source_model_id'] == null) {
        return Map<String, Object?>.from(row);
      }
    }
    throw const OmlxException('oMLX 状态缺少所选模型的物理行');
  }

  Future<void> _checkPhysicalRow(_OmlxPool pool, _OmlxRun run) async {
    final row = await _physicalRow(pool, run.modelId);
    final path = row['model_path'];
    String? canonical;
    if (path is String) {
      try {
        canonical = await File(path).resolveSymbolicLinks();
      } catch (_) {
        canonical = null;
      }
    }
    if (row['loaded'] != true ||
        row['is_loading'] != false ||
        row['pinned'] != true ||
        canonical == null ||
        canonical != run.directory) {
      throw const OmlxException('oMLX 物理行与冻结构造不一致');
    }
  }

  _OmlxRun _admitRun(String instanceId) {
    if (_closed) {
      throw const OmlxRequestException(OmlxRequestKind.notReady, 'oMLX 引擎已关闭');
    }
    for (final run in _runs) {
      if (run.id != instanceId) continue;
      final pool = run.pool;
      if (run.status != RuntimeInstanceStatus.ready ||
          !run.acceptingRequests ||
          !identical(_pool, pool) ||
          pool.dead ||
          pool.retired) {
        throw const OmlxRequestException(
          OmlxRequestKind.notReady,
          'oMLX 实例未就绪或已回收',
        );
      }
      return run;
    }
    throw const OmlxRequestException(OmlxRequestKind.notReady, '未知 oMLX 实例');
  }

  void _release(_OmlxRun run, _OmlxInFlight op) {
    run.inFlight.remove(op);
    if (!op.done.isCompleted) op.done.complete();
  }

  @override
  Future<void> runNativeText(
    String instanceId, {
    required int expectedGeneration,
    required NativeTextCall call,
    required DecisionCancellation cancellation,
    required NativeTextConsumer consume,
  }) async {
    final owner = _configuredOwner(instanceId);
    if (owner != null && !_closed) {
      return owner.runNativeText(
        instanceId,
        expectedGeneration: expectedGeneration,
        call: call,
        cancellation: cancellation,
        consume: consume,
      );
    }
    if (call.endpoint != NativeTextEndpoint.chat) {
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    }
    final _OmlxRun run;
    try {
      run = _admitRun(instanceId);
    } on OmlxRequestException {
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    }
    final pool = run.pool;
    if (pool.generation != expectedGeneration) {
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    }
    final permit = DecisionCancellation();
    final op = _OmlxInFlight()..abort = permit.cancel;
    run.inFlight.add(op);
    final unlisten = cancellation.listen(permit.cancel);
    try {
      await call.forward(
        address: pool.uri('/'),
        model: run.modelId,
        authentication: {'authorization': 'Bearer ${pool.apiKey}'},
        redact: pool.redact,
        remaining: call.timeout,
        cancellation: permit,
        consume: consume,
      );
    } finally {
      unlisten();
      _release(run, op);
    }
  }

  @override
  Future<TextResult> generateText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) async {
    final owner = _configuredOwner(instanceId);
    if (owner != null && !_closed) {
      return owner.generateText(
        instanceId,
        request,
        timeout: timeout,
        cancellation: cancellation,
      );
    }
    final run = _admitRun(instanceId);
    final pool = run.pool;
    final op = _OmlxInFlight();
    run.inFlight.add(op);
    final unlisten = cancellation?.listen(
      () => op.cancel(
        const OmlxRequestException(OmlxRequestKind.cancelled, '请求已取消'),
      ),
    );
    try {
      final text = await _inFlightCall(
        pool,
        op,
        '/v1/chat/completions',
        jsonEncode(request.toChat(model: run.modelId)),
        timeout,
      );
      if (op.cancelled) throw op.terminal!;
      try {
        return TextResult.parse(text, expectedModel: run.modelId);
      } on TextProtocolException catch (error) {
        throw OmlxRequestException(
          OmlxRequestKind.invalidResponse,
          'oMLX 响应无效：${error.message}',
        );
      }
    } finally {
      unlisten?.call();
      _release(run, op);
    }
  }

  static const _maxResponseBytes = 16 * 1024 * 1024;
  static const _maxStreamBufferChars = 4 * 1024 * 1024;

  Future<String> _inFlightCall(
    _OmlxPool pool,
    _OmlxInFlight op,
    String path,
    String body,
    Duration timeout,
  ) async {
    try {
      final response = await sendLocalHttpRequest(
        method: 'POST',
        uri: pool.uri(path),
        sharedClient: pool.client,
        headers: {'authorization': 'Bearer ${pool.apiKey}'},
        encodedJsonBody: body,
        timeout: timeout,
        maxResponseBytes: _maxResponseBytes,
        allowMalformedUtf8: true,
        shouldAbortBeforeSend: () => op.cancelled,
        onAbortReady: (abort) {
          op.abort = abort;
          if (op.cancelled) abort();
        },
      );
      if (op.cancelled) throw op.terminal!;
      if (response.statusCode != 200) {
        throw OmlxRequestException(
          OmlxRequestKind.serviceFailed,
          'oMLX 服务拒绝请求：${pool.redact(response.body)}',
        );
      }
      return response.body;
    } on LocalHttpException catch (error) {
      if (op.cancelled) throw op.terminal!;
      throw switch (error.kind) {
        LocalHttpFailureKind.timedOut => const OmlxRequestException(
          OmlxRequestKind.timeout,
          'oMLX 请求超时',
        ),
        LocalHttpFailureKind.responseTooLarge => const OmlxRequestException(
          OmlxRequestKind.invalidResponse,
          'oMLX 响应超过大小上限',
        ),
        LocalHttpFailureKind.cancelled =>
          op.terminal ??
              const OmlxRequestException(OmlxRequestKind.cancelled, '请求已取消'),
        LocalHttpFailureKind.invalidUtf8 ||
        LocalHttpFailureKind.invalidContentType ||
        LocalHttpFailureKind.transport => const OmlxRequestException(
          OmlxRequestKind.serviceFailed,
          'oMLX 服务连接失败',
        ),
      };
    } on OmlxRequestException {
      rethrow;
    } catch (_) {
      if (op.cancelled) throw op.terminal!;
      throw const OmlxRequestException(
        OmlxRequestKind.serviceFailed,
        'oMLX 服务连接失败',
      );
    } finally {
      op.abort = null;
    }
  }

  /// Real SSE over the same fenced path: genuine finish/usage/[DONE], abort
  /// on cancellation, never a fabricated terminal frame.
  ///
  /// The stream is controller-backed so that cancelling the subscription
  /// aborts the upstream request at once and releases the admitted request,
  /// and every wait on the response is bounded by [timeout].
  @override
  Stream<TextStreamEvent> streamText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) {
    final owner = _configuredOwner(instanceId);
    if (owner != null && !_closed) {
      return owner.streamText(
        instanceId,
        request,
        timeout: timeout,
        cancellation: cancellation,
      );
    }
    return createCancellableEventStream<TextStreamEvent>(
      externalCancellation: cancellation,
      pump: (emit, streamCancel, _) async {
        _OmlxRun? run;
        _OmlxInFlight? op;
        void Function()? unlisten;
        try {
          final admittedRun = _admitRun(instanceId);
          run = admittedRun;
          final pool = admittedRun.pool;
          final inFlight = _OmlxInFlight();
          op = inFlight;
          admittedRun.inFlight.add(inFlight);
          unlisten = streamCancel.listen(
            () => inFlight.cancel(
              const OmlxRequestException(OmlxRequestKind.cancelled, '请求已取消'),
            ),
          );
          final decoder = TextStreamDecoder(expectedModel: admittedRun.modelId);
          var done = false;
          await streamLocalSse(
            uri: pool.uri('/v1/chat/completions'),
            sharedClient: pool.client,
            headers: {'authorization': 'Bearer ${pool.apiKey}'},
            encodedJsonBody: jsonEncode(
              request.toChat(model: admittedRun.modelId, stream: true),
            ),
            headerTimeout: timeout,
            idleTimeout: timeout,
            maxEventChars: _maxStreamBufferChars,
            requireEventStream: false,
            allowTrailingEventWithoutBlankLine: false,
            allowMalformedUtf8: false,
            onAbortReady: (abort) {
              inFlight.abort = abort;
              if (inFlight.cancelled) abort();
            },
            onHttpError: (statusCode, text) => throw OmlxRequestException(
              OmlxRequestKind.serviceFailed,
              'oMLX 服务拒绝请求：${pool.redact(text)}',
            ),
            onEvent: (payload) {
              if (inFlight.cancelled) throw inFlight.terminal!;
              final trimmed = payload.trim();
              if (trimmed.isEmpty) return;
              TextStreamEvent? event;
              try {
                event = decoder.add(trimmed);
              } on TextProtocolException catch (error) {
                throw OmlxRequestException(
                  OmlxRequestKind.invalidResponse,
                  'oMLX 流无效：${error.message}',
                );
              }
              if (trimmed == '[DONE]') {
                done = true;
              } else if (event != null) {
                emit(event);
              }
            },
          );
          if (inFlight.cancelled) throw inFlight.terminal!;
          if (!done) {
            throw const OmlxRequestException(
              OmlxRequestKind.invalidResponse,
              'oMLX 流缺少终止帧',
            );
          }
          emit(TextStreamEvent.complete(decoder.finish()));
        } on LocalHttpException catch (error) {
          if (op?.cancelled == true) throw op!.terminal!;
          throw switch (error.kind) {
            LocalHttpFailureKind.timedOut => const OmlxRequestException(
              OmlxRequestKind.timeout,
              'oMLX 请求超时',
            ),
            LocalHttpFailureKind.responseTooLarge => const OmlxRequestException(
              OmlxRequestKind.invalidResponse,
              'oMLX 流事件超过大小上限',
            ),
            LocalHttpFailureKind.cancelled =>
              op?.terminal ??
                  const OmlxRequestException(
                    OmlxRequestKind.cancelled,
                    '请求已取消',
                  ),
            LocalHttpFailureKind.invalidUtf8 => OmlxRequestException(
              OmlxRequestKind.invalidResponse,
              error.message.contains('未完整')
                  ? 'oMLX 流缺少终止帧'
                  : 'oMLX 流无效：${error.message}',
            ),
            LocalHttpFailureKind.invalidContentType ||
            LocalHttpFailureKind.transport => const OmlxRequestException(
              OmlxRequestKind.serviceFailed,
              'oMLX 流连接失败',
            ),
          };
        } on OmlxRequestException {
          rethrow;
        } catch (_) {
          if (op?.cancelled == true) throw op!.terminal!;
          throw const OmlxRequestException(
            OmlxRequestKind.serviceFailed,
            'oMLX 流连接失败',
          );
        } finally {
          op?.abort = null;
          unlisten?.call();
          if (run != null && op != null) _release(run, op);
        }
      },
    );
  }

  @override
  Future<void> stop(String instanceId) {
    final owner = _configuredOwner(instanceId);
    if (owner != null) return _stopConfigured(owner, instanceId);
    _OmlxRun? target;
    for (final run in _runs) {
      if (run.id == instanceId) target = run;
    }
    if (target == null) {
      return Future.error(
        const OmlxRequestException(OmlxRequestKind.notReady, '未知 oMLX 实例'),
      );
    }
    // Seal admission synchronously: late work is rejected immediately, before
    // the drain of already-admitted work completes.
    target.acceptingRequests = false;
    if (target.status == RuntimeInstanceStatus.ready) {
      target.status = RuntimeInstanceStatus.stopping;
    }
    return _poolSerial(() => _stopRun(target!));
  }

  Future<void> _stopConfigured(OmlxEngine owner, String instanceId) async {
    // The owned process must end even when the model refuses to unload: the
    // child shutdown always runs, and the first failure is the one reported.
    Object? failure;
    StackTrace? trace;
    try {
      await owner.stop(instanceId);
    } catch (error, stack) {
      failure = error;
      trace = stack;
    }
    try {
      await owner.shutdown();
    } catch (error, stack) {
      if (failure == null) {
        failure = error;
        trace = stack;
      }
    }
    if (owner._temporaryTest && !owner.hasLiveInstances) {
      for (final entry in _configured.entries.toList()) {
        if (identical(entry.value, owner)) {
          await _disposeConfigured(entry.key, owner);
        }
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, trace!);
  }

  Future<void> _stopRun(_OmlxRun run) async {
    if (run.status == RuntimeInstanceStatus.stopped) return;
    for (final op in run.inFlight.snapshot()) {
      op.cancel(
        const OmlxRequestException(OmlxRequestKind.cancelled, 'oMLX 实例已停止'),
      );
    }
    while (!run.inFlight.isEmpty) {
      await Future.wait(run.inFlight.snapshot().map((op) => op.done.future));
    }
    if (run.status == RuntimeInstanceStatus.failed && !run.hasLiveProcess) {
      run.status = RuntimeInstanceStatus.stopped;
      await _syncUseRegistration();
      return;
    }
    final pool = _pool;
    if (pool == null ||
        pool.dead ||
        !identical(pool, run.pool) ||
        pool.retired) {
      run.status = RuntimeInstanceStatus.stopped;
      run.hasLiveProcess = false;
      run.unloadPending = false;
      await _syncUseRegistration();
      return;
    }
    try {
      await _unload(pool, run.modelId);
      run.status = RuntimeInstanceStatus.stopped;
      run.hasLiveProcess = false;
      run.unloadPending = false;
      run.error = null;
    } on OmlxException catch (error) {
      run.status = RuntimeInstanceStatus.failed;
      run.hasLiveProcess = true;
      run.unloadPending = true;
      run.error = error.message;
      await _syncUseRegistration();
      rethrow;
    }
    await _syncUseRegistration();
  }

  Future<void> _recyclePool() async {
    final live = <_OmlxRun>[];
    for (final run in _runs) {
      if (run.status == RuntimeInstanceStatus.ready ||
          run.status == RuntimeInstanceStatus.starting) {
        run.acceptingRequests = false;
        run.status = RuntimeInstanceStatus.stopping;
      }
      if (run.status == RuntimeInstanceStatus.stopping ||
          (run.status == RuntimeInstanceStatus.failed && run.hasLiveProcess)) {
        live.add(run);
      }
    }
    for (final run in live) {
      for (final op in run.inFlight.snapshot()) {
        op.cancel(
          const OmlxRequestException(OmlxRequestKind.cancelled, 'oMLX 池正在回收'),
        );
      }
    }
    await _poolSerial(() => _recyclePoolNative(live));
  }

  Future<void> _recyclePoolNative(List<_OmlxRun> live) async {
    final pool = _pool;
    for (final run in live) {
      while (!run.inFlight.isEmpty) {
        await Future.wait(run.inFlight.snapshot().map((op) => op.done.future));
      }
    }
    if (pool == null) {
      for (final run in live) {
        run.status = RuntimeInstanceStatus.stopped;
        run.hasLiveProcess = false;
        run.unloadPending = false;
      }
      await _syncUseRegistration();
      return;
    }
    if (!pool.dead) {
      for (final run in live) {
        if (!identical(run.pool, pool)) continue;
        try {
          await _unload(pool, run.modelId);
        } catch (_) {
          // The unload is best effort here: the process is ended below, which
          // releases whatever the model still held.
          run.status = RuntimeInstanceStatus.failed;
          run.hasLiveProcess = true;
          run.unloadPending = true;
          run.error = 'oMLX 池回收未完成：模型仍可能驻留';
        }
      }
    }
    final exited = pool.dead
        ? true
        : await terminateProcess(
            exitCode: pool.child.exitCode,
            sendSignal: pool.child.kill,
            gracePeriod: _poolStopTimeout,
            killTimeout: _poolStopTimeout,
          );
    if (!exited) {
      // Failed-live residue stays visible and retryable; the owned process
      // and its base are kept as evidence for the next stopManaged.
      for (final run in live) {
        run.status = RuntimeInstanceStatus.failed;
        run.hasLiveProcess = true;
        run.error = 'oMLX 池回收未完成，请重试';
      }
      await _syncUseRegistration();
      throw const OmlxException('oMLX 池回收未完成，请重试');
    }
    pool.retired = true;
    _pool = null;
    pool.client.close(force: true);
    await _retirePoolBase(pool);
    for (final run in live) {
      run.status = RuntimeInstanceStatus.stopped;
      run.hasLiveProcess = false;
      run.unloadPending = false;
    }
    await _syncUseRegistration();
  }

  Future<void> _retirePoolBase(_OmlxPool pool) async {
    try {
      final base = pool.base;
      if (await base.resolveSymbolicLinks() != base.path) return;
      final parent = await base.parent.resolveSymbolicLinks();
      if (parent != await installationDirectory.resolveSymbolicLinks()) {
        return;
      }
      await base.delete(recursive: true);
    } catch (_) {
      // An owned residual base is safe; the next spawn uses a fresh one.
    }
  }

  Future<void> _syncUseRegistration() async {
    final registry = _useRegistry;
    if (registry == null) return;
    final paths = <String>{};
    for (final run in _runs) {
      final inUse =
          run.status == RuntimeInstanceStatus.starting ||
          run.status == RuntimeInstanceStatus.ready ||
          run.status == RuntimeInstanceStatus.stopping ||
          (run.status == RuntimeInstanceStatus.failed && run.hasLiveProcess);
      if (inUse) paths.addAll(run.filePaths);
    }
    await registry.update(this, paths);
  }

  void beginShutdown() => _lifecycle.beginShutdown(
    bumpEpochOnShutdown: true,
    onBegin: () {
      for (final child in _configured.values) {
        child.beginShutdown();
      }
      cancelInstallation();
      _abortPendingStarts();
    },
  );

  /// Interrupts pool spawns and model loads that are still in flight. A live
  /// pool keeps its shared client: the recycle that follows still needs it
  /// to unload the models that are already resident.
  void _abortPendingStarts() {
    _startingPool?.client.close(force: true);
    _pool?.abortLoads();
  }

  @override
  Future<void> shutdown() => _lifecycle.runShutdown(_shutdownNow);

  Future<void> _shutdownNow() async {
    beginShutdown();
    try {
      await Future.wait(
        _configuredStartsMap.values.map(
          (start) => start.then<void>((_) {}, onError: (Object _) {}),
        ),
      );
      await Future.wait(
        _configured.values.toList().map((child) => child.shutdown()),
      );
      await _recyclePool();
      await _disposeFinishedTests();
    } finally {
      await _operations;
      await _retryResidualCleanup();
    }
  }

  @override
  Future<void> stopManaged() => _lifecycle.runRecycle(() async {
    _abortPendingStarts();
    Object? failure;
    StackTrace? trace;
    try {
      for (final child in _configured.values) {
        child.beginShutdown();
      }
      await Future.wait(
        _configuredStartsMap.values.map(
          (start) => start.then<void>((_) {}, onError: (Object _) {}),
        ),
      );
      await Future.wait(
        _configured.values.toList().map((child) => child.shutdown()),
      );
      await _recyclePool();
      await _disposeFinishedTests();
    } catch (error, stack) {
      failure = error;
      trace = stack;
    }
    try {
      await _operations;
      await _retryResidualCleanup();
    } catch (error, stack) {
      if (failure == null) {
        failure = error;
        trace = stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, trace!);
  });

  Future<void> _disposeConfigured(String key, OmlxEngine child) async {
    if (!identical(_configured[key], child)) return;
    _configured.remove(key);
    await _configuredSubscriptions.remove(key)?.cancel();
    child.close();
  }

  /// Temporary launch checks have a unique id each time, so their finished
  /// children are released here. Ordinary configured instances stay listed as
  /// stopped until the same instance is started again.
  Future<void> _disposeFinishedTests() async {
    for (final entry in _configured.entries.toList()) {
      final child = entry.value;
      if (child._temporaryTest && !child.hasLiveInstances) {
        await _disposeConfigured(entry.key, child);
      }
    }
  }

  void close() {
    beginShutdown();
    for (final subscription in _configuredSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    for (final child in _configured.values) {
      child.close();
    }
    if (_ownsLogs) unawaited(engineLogs.close());
    _downloadTicks.close();
    _changes.close();
  }
}

/// One enabled model instance inside the owned pool generation.
