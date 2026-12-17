import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'engine_parameter_definitions.dart';
import 'engine_parameter_recognition.dart';
import '../platform/ephemeral_port_allocator.dart';
import 'engine_runtime.dart';
import 'engine_logs.dart';
import 'local_inference_http_client.dart';
import '../platform/managed_process_runner.dart';
import 'native_text_api.dart';
import 'runtime_lifecycle_coordinator.dart';
import 'engine_launch_configuration.dart';
import 'launch_argument_text.dart';
import 'llama_engine.dart';
import '../storage/model_library.dart';
import '../storage/model_use_registry.dart';
import 'splash_preparation.dart';
import '../gateway/chat_protocol.dart';
import '../gateway/decision_protocol.dart';
import 'decision_runtime.dart';
import '../gateway/jev_debug.dart';
import 'runtime_monitor.dart';
import 'splash_operation_client.dart';

part 'splash_engine_models.dart';
part 'splash_engine_binding.dart';

class SplashEngine
    implements
        DecisionRuntime,
        RuntimeMonitorSource,
        EngineLogSource,
        NativeTextRuntime {
  SplashEngine({
    required SplashInstallation installation,
    required this.library,
    required this.useRegistry,
    required this.runtimeDirectory,
    Directory? modelDirectory,
    required this.configurationFor,
    required this.saveBinding,
    Iterable<SplashModelBinding> bindings = const [],
    SplashProcessIO? io,
  }) : modelDirectory =
           modelDirectory ?? Directory('${runtimeDirectory.path}/models'),
       _installation = installation,
       _installationVerified = installation.verified,
       io = io ?? NativeSplashProcessIO(),
       _bindings = {
         for (final binding in bindings) binding.artifactId: binding,
       };

  SplashInstallation _installation;
  bool _installationVerified;
  SplashInstallation get installation => _installation;
  final ModelLibrary library;
  @override
  final engineLogs = EngineLogBuffer();
  final ModelUseRegistry useRegistry;
  final Directory runtimeDirectory;
  final Directory modelDirectory;
  final EngineLaunchConfiguration Function(String artifactId) configurationFor;
  final Future<void> Function(SplashModelBinding binding) saveBinding;
  final SplashProcessIO io;
  final Map<String, SplashModelBinding> _bindings;
  final _queue = SerialOperationQueue();
  final _startups = TrackedJobSet<String, RuntimeInstance>();
  final _modelPreparations = <String, _SharedSplashPreparation>{};
  final _preparations = TrackedJobSet<String, SplashModelBinding>();
  final _drafterChecks = <String, DrafterCheck>{};
  final _runs = <String, _SplashRun>{};
  final _preparing = <SplashModelBinding>{};
  final _changes = StreamController<SplashEngineState>.broadcast();
  int _generation = 0;
  final _lifecycle = RuntimeLifecycleCoordinator(
    cacheShutdownSuccess: false,
    cacheRecycleSuccess: false,
  );
  bool get _shuttingDown => _lifecycle.isShuttingDown;
  int get _startEpoch => _lifecycle.epoch;
  int get _admissionHolds => _lifecycle.isStartAdmissionHeld ? 1 : 0;
  String? _error;
  SplashEngineState get state => SplashEngineState(
    installation: _error == null && _installationVerified
        ? LlamaInstallationStatus.installed
        : LlamaInstallationStatus.failed,
    recognition: _installation.recognition,
    instances: runtimeInstances,
    error: _error ?? (_installationVerified ? null : 'Splash关联记录尚未重新核验'),
  );
  Stream<SplashEngineState> get changes => _changes.stream;
  @override
  List<RuntimeInstance> get runtimeInstances =>
      List.unmodifiable(_runs.values.map((run) => run.snapshot()));
  bool get hasLiveInstances =>
      _startups.hasActiveJobs ||
      _runs.values.any(
        (run) => run.groupLive || run.status == RuntimeInstanceStatus.starting,
      );
  int? pidFor(String id) => _runs[id]?.child?.pid;
  Uri? endpointFor(String id) => _runs[id]?.endpoint;

  /// The callback owns this permit until it returns and must stop its I/O when
  /// [DecisionCancellation] fires. Releasing this local permit does not prove
  /// native completion or cache release; the operation ledger keeps that state.
  Future<T> withTrackedClient<T>(
    String instanceId, {
    required int expectedGeneration,
    required Future<T> Function(
      SplashOperationClient client,
      String nativeModel,
      String responseModel,
      DecisionCancellation cancellation,
    )
    work,
    Duration timeout = const Duration(seconds: 60),
    DecisionCancellation? cancellation,
    bool checkIdentityBefore = true,
    bool checkIdentityAfter = true,
  }) async {
    if (timeout <= Duration.zero) {
      throw const FormatException('Splash追踪请求时限无效');
    }
    final run = _admit(instanceId);
    if (run.generation != expectedGeneration) {
      throw const SplashRequestException(
        'Splash运行代次已变化',
        kind: DecisionFailureKind.notReady,
      );
    }
    final permit = _permit(run, cancellation);
    final budget = _SplashBudget(timeout, permit.cancellation);
    try {
      if (checkIdentityBefore) {
        await _checkedIdentity(run, budget: budget);
      }
      final client = SplashOperationClient(
        endpoint: run.endpoint,
        headers: run.headers,
        timeout: budget.remaining,
      );
      final responseModel = run.responseModel;
      if (responseModel == null) {
        throw const SplashEngineException('Splash响应模型身份未确认');
      }
      final result = await work(
        client,
        run.id,
        responseModel,
        permit.cancellation,
      );
      budget.remaining;
      if (checkIdentityAfter) {
        await _checkedIdentity(run, budget: budget);
      }
      return result;
    } finally {
      budget.close();
      _release(run, permit);
    }
  }

  @override
  bool get supportsSystemone => _installation.supportsSystemone;
  @override
  List<DecisionInstance> get decisionInstances => [
    for (final run in _runs.values)
      if (!run.temporaryTest) _SplashDecisionInstance(run),
  ];
  @override
  Future<RuntimeTelemetry> readTelemetry(
    String instanceId, {
    required DecisionCancellation cancellation,
  }) async {
    final run = _runs[instanceId];
    if (run == null ||
        run.exit != null ||
        run.status != RuntimeInstanceStatus.ready) {
      throw StateError('实例未就绪');
    }
    final row = _object(
      jsonDecode(
        await readMonitorHttp(
          run.endpoint.resolve('/status'),
          cancellation: cancellation,
          headers: run.headers,
        ),
      ),
      'Splash status',
    );
    final instance = _object(row['instance'], 'Splash instance');
    final transport = _object(row['transport'], 'Splash transport');
    if (cancellation.isCancelled ||
        !identical(_runs[instanceId], run) ||
        run.exit != null ||
        run.status != RuntimeInstanceStatus.ready ||
        instance['pid'] != run.child?.pid ||
        instance['id'] != run.serverId ||
        instance['model'] != run.binding.nativeModel ||
        transport['restarts'] != run.transportEpoch ||
        transport['ready'] != true ||
        row['ready'] != true) {
      throw StateError('实例身份已变化');
    }
    _recordNativeFeatures(run, row);
    final telemetry = RuntimeTelemetry.splash(row);
    if (telemetry.capacity != null) {
      run.inferenceConcurrency = telemetry.capacity;
    }
    return telemetry;
  }

  _SplashRun? _readyLaunch(String launchId) => _runs.values
      .where(
        (run) =>
            run.launchInstanceId == launchId &&
            run.status == RuntimeInstanceStatus.ready &&
            run.exit == null,
      )
      .singleOrNull;
  DrafterCheck? actualDrafterFor(String launchId) =>
      _readyLaunch(launchId)?.actualDrafter;
  String? actualCompactFor(String launchId) =>
      _readyLaunch(launchId)?.compactStatus;

  void _recordNativeFeatures(_SplashRun run, Map<String, dynamic> status) {
    final features = status['startup_features'];
    final type = features is Map ? features['drafter'] : null;
    final source = run.binding.roles['draft/config.json'];
    if (source != null && (type is! String || type.isEmpty || type == 'none')) {
      throw SplashEngineException('已请求开启草稿模型，但原生未报告实际启用：$source');
    }
    if (source == null && type is String && type != 'none') {
      throw SplashEngineException('草稿模型已关闭，但原生报告 $type');
    }
    run.actualDrafter = DrafterCheck(
      stage: source == null ? DrafterStage.disabled : DrafterStage.running,
      source: source == null ? null : File(source).parent.path,
      type: type is String ? type : null,
    );
    final optional = features is Map ? features['optional'] : null;
    if (optional is Map && optional['compact_draft_head'] is bool) {
      final requested = optional['compact_draft_head'] == true;
      final valid = optional['compact_validated'] == true;
      final reason = optional['compact_reason'];
      final fallback = optional['compact_request_fallbacks'];
      String? ranking;
      final arguments = run.command.arguments;
      for (var index = arguments.length - 1; index >= 0; index--) {
        final argument = arguments[index];
        final separator = argument.indexOf('=');
        final name = separator < 0
            ? argument
            : argument.substring(0, separator);
        if (run.recognition.canonicalName(name) != '--compact-draft-ranking') {
          continue;
        }
        if (separator >= 0) {
          ranking = argument.substring(separator + 1);
          break;
        }
        if (index + 1 < arguments.length) {
          ranking = arguments[index + 1];
          break;
        }
      }
      final capacity = optional['compact_capacity'];
      run.compactStatus = !requested
          ? '关闭'
          : [
              valid ? '已验证' : '原生未验证',
              if (capacity is int && capacity > 0) '实际容量 $capacity',
              if (ranking != null) '实际 ranking $ranking',
              if (valid) '按原生条件使用：单路文本且当前 token 覆盖满足',
              if (reason is String && reason.isNotEmpty)
                '${!valid
                    ? '原因'
                    : reason == 'lookup supplied proposals; draft head skipped'
                    ? '跳过草稿 head'
                    : '完整 head 回退'}：$reason',
              if (fallback is int) '请求回退次数 $fallback',
            ].join('；');
    }
  }

  EngineLaunchCommand? actualCommandFor(String id) => _runs[id]?.command;
  Future<SplashVision> detectVision(LibraryArtifact asset) =>
      detectSplashVision(
        io: io,
        python: _installation.python,
        engine: _installation.root,
        artifact: asset,
      );

  Future<String> detectVisionProjector(LibraryArtifact asset) =>
      detectSplashProjector(
        io: io,
        python: _installation.python,
        engine: _installation.root,
        artifact: asset,
      );

  String? actualVisionFor(String launchInstanceId) {
    final run = _runs.values
        .where(
          (run) =>
              run.launchInstanceId == launchInstanceId &&
              run.status == RuntimeInstanceStatus.ready,
        )
        .singleOrNull;
    if (run == null) return null;
    if (run.inputModalities?.contains('image') != true) return '纯文本';
    return run.binding.roles['vision/mmproj.gguf'] ?? '已挂载模型内置视觉塔';
  }

  String? actualVersionFor(String id) => _runs[id]?.version;
  void _publish() {
    if (!_changes.isClosed) _changes.add(state);
  }

  SplashModelBinding? bindingFor(String artifactId) => _bindings[artifactId];

  String _drafterKey(
    String artifactId,
    EngineLaunchConfiguration configuration,
  ) => jsonEncode([artifactId, configuration.loadingIdentity]);

  DrafterCheck? drafterCheckFor(
    String artifactId,
    EngineLaunchConfiguration configuration,
  ) => _drafterChecks[_drafterKey(artifactId, configuration)];

  Future<DrafterConfiguration> drafterConfigurationFor(
    String artifactId, {
    Directory? previous,
  }) async {
    final assembly = previous ?? _bindings[artifactId]?.assembly;
    if (assembly == null) return const DrafterConfiguration(enabled: false);
    final manifest = File('${assembly.path}/model.json');
    if (await manifest.exists()) {
      final record = _object(
        jsonDecode(await manifest.readAsString()),
        'Splash assembly',
      );
      final sources = record['sources'];
      final draft = sources is Map ? sources['draft'] : null;
      final directory = draft is Map ? draft['repo'] : null;
      if (directory is String && directory.startsWith('/')) {
        return DrafterConfiguration(enabled: true, path: directory);
      }
    }
    return const DrafterConfiguration(enabled: false);
  }

  Iterable<SplashModelBinding> get bindings =>
      List.unmodifiable(_bindings.values);
  EngineLaunchCommand composeLaunch(
    EngineLaunchConfiguration configuration, {
    SplashModelBinding? binding,
    String? alias,
    int? port,
  }) {
    if (configuration.family != EngineFamily.splash) {
      throw const SplashEngineException('Splash配置family不符');
    }
    final assembly = binding?.assembly.path ?? '<由 GMD 自动准备的模型运行目录>';
    final persistentCache =
        configuration.formValues['--persistent-cache'] == 'true' ||
        parseLaunchArgumentText(configuration.argumentText).any(
          (token) =>
              !token.hasLiteralPrefix &&
              _installation.recognition.canonicalName(token.value) ==
                  '--persistent-cache',
        );
    final bootstrap =
        '# Ghost Model Deck Splash owned group\n'
        'import os,fcntl,runpy,sys; os.setsid(); '
        'sys.path.insert(0,${jsonEncode(_installation.moduleRoot.path)}); '
        'lock=open(${jsonEncode('$assembly/model.json')},"rb"); fcntl.flock(lock,fcntl.LOCK_SH); '
        'runpy.run_module("server.server",run_name="__main__")';
    return configuration.command(
      executable: _installation.python.path,
      modelPath: assembly,
      alias: alias,
      port: port,
      recognition: _installation.recognition,
      executableArguments: ['-B', '-P', '-c', bootstrap, assembly],
      managedArguments: {
        '--model': binding?.nativeModel ?? '<绑定的 Splash 模型身份>',
        '--tokenizer': binding?.tokenizer.path ?? '<绑定的本地 tokenizer 目录>',
        '--binary': _installation.nativeBinary.path,
        if (persistentCache) '--cache-dir': '${runtimeDirectory.path}/cache',
      },
    );
  }

  Future<EngineLaunchCommand> previewLaunch(
    String artifactId, {
    EngineLaunchConfiguration? configuration,
  }) async {
    await _assertInstallation();
    return composeLaunch(
      configuration ?? configurationFor(artifactId),
      binding: _bindings[artifactId],
    );
  }

  @override
  Future<RuntimeInstance> startRuntime(String artifactId) =>
      startWithConfiguration(artifactId, configurationFor(artifactId));

  Future<RuntimeInstance> startWithConfiguration(
    String artifactId,
    EngineLaunchConfiguration configuration, {
    DecisionCancellation? cancellation,
    bool temporaryTest = false,
    String? launchInstanceId,
    int? launchRevision,
    Directory? assembly,
    Directory? preparationHint,
  }) {
    if (_shuttingDown || _admissionHolds > 0) {
      return Future.error(const SplashEngineException('Splash启动准入已关闭'));
    }
    final epoch = _startEpoch;
    final operation = _queue.runAfterCurrent(() async {
      if (_shuttingDown) throw const SplashEngineException('Splash正在退出');
      final activation = configuration.formValues['--activations'];
      final recognition = _installation.recognition;
      const versionedOptions = {
        ...EngineParameterDefinitions.splashModernOptions,
        '--chat-template',
      };
      if (activation != null && activation.isNotEmpty && activation != 'auto' ||
          configuration.formValues['--kv-format'] == 'nvfp4' ||
          configuration.formValues['--state-format'] == 'q4h' ||
          versionedOptions.any(
            (name) => configuration.formValues[name]?.isNotEmpty == true,
          ) ||
          parseLaunchArgumentText(configuration.argumentText).any((token) {
            final name = recognition.canonicalName(
              token.value.split('=').first,
            );
            return versionedOptions.contains(name) ||
                name == '--kv-format' ||
                name == '--activations' ||
                name == '--state-format';
          })) {
        // Saved instances can start before any editor has read current help.
        _installation = await inspectInstallation(
          _installation.root,
          io: io,
          readParameters: true,
        );
      }
      final binding = await _prepareBindingWithLease(
        artifactId,
        configuration: configuration,
        previous:
            assembly ?? preparationHint ?? _bindings[artifactId]?.assembly,
        cancellation: cancellation,
        forStart: true,
      );
      try {
        await _verifyBinding(binding);
        await _assertInstallation();
        if (_shuttingDown ||
            epoch != _startEpoch ||
            (cancellation?.isCancelled ?? false)) {
          throw const SplashEngineException('Splash启动已取消');
        }
        if (!temporaryTest) {
          _bindings[artifactId] = binding;
        }
        final id =
            'splash-${List.generate(16, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
        final asset = library.state.artifacts.singleWhere(
          (asset) => asset.id == artifactId,
        );
        final startupDone = Completer<void>();
        _startups.trackDone(id, startupDone.future);
        late _SplashRun run;
        PortReservation? portReservation;
        try {
          for (var portAttempt = 0; portAttempt < 3; portAttempt++) {
            portReservation = await EphemeralPortAllocator.instance.reserve();
            final port = portReservation.port;
            run = _SplashRun(
              id,
              binding,
              composeLaunch(
                configuration,
                binding: binding,
                alias: id,
                port: port,
              ),
              ++_generation,
              Uri.parse('http://127.0.0.1:$port'),
              _installation.observedVersion,
              asset,
              _installation.supportsSystemone,
              null,
              _installation.recognition,
            );
            run.temporaryTest = temporaryTest;
            run.launchInstanceId = launchInstanceId;
            run.launchRevision = launchRevision;
            _runs[id] = run;
            await _syncUses();
            _publish();
            run.child = await io.start(
              run.command.executable,
              run.command.arguments,
            );
            run.groupLive = true;
            for (final output in [
              (run.child!.stdout, 'stdout'),
              (run.child!.stderr, 'stderr'),
            ]) {
              engineLogs.capture(
                output.$1,
                engine: 'Splash · ${run.version}',
                instance: '${run.id} · ${run.asset.name}',
                channel: output.$2,
                redact: run.safe,
                onBytes: output.$2 != 'stderr' ? null : run.appendStderr,
              );
            }
            final activeRun = run;
            unawaited(
              activeRun.child!.exitCode.then((code) {
                activeRun.exit = code;
                if (activeRun.status == RuntimeInstanceStatus.ready) {
                  activeRun.status = RuntimeInstanceStatus.failed;
                  final details = activeRun.stderr.toString();
                  final tail = details.length > 4000
                      ? details.substring(details.length - 4000)
                      : details;
                  activeRun.error = activeRun.safe(
                    tail.isEmpty
                        ? 'Splash进程意外退出：$code'
                        : 'Splash进程意外退出：$code $tail',
                  );
                  activeRun.cancellation.cancel();
                  _publish();
                  unawaited(
                    _serial(() async {
                      try {
                        await _stopRun(activeRun);
                      } catch (cleanup) {
                        activeRun.error = '${activeRun.error}；收尾：$cleanup';
                      }
                      _publish();
                    }),
                  );
                }
              }, onError: (Object _) {}),
            );
            final deadline = DateTime.now().add(const Duration(seconds: 600));
            var addressInUseExit = false;
            for (;;) {
              if (run.exit != null ||
                  _shuttingDown ||
                  (cancellation?.isCancelled ?? false) ||
                  run.cancellation.isCancelled) {
                if (run.exit != null && run.stderr.isEmpty) {
                  await Future<void>.delayed(const Duration(milliseconds: 20));
                }
                if (portAttempt < 2 &&
                    run.exit != null &&
                    !_shuttingDown &&
                    !(cancellation?.isCancelled ?? false) &&
                    !run.cancellation.isCancelled &&
                    epoch == _startEpoch &&
                    isAddressInUseLog(run.stderr.toString())) {
                  addressInUseExit = true;
                  break;
                }
                throw SplashEngineException('Splash启动终止：${run.stderr}');
              }
              try {
                await _identity(run, initial: true);
                break;
              } on SocketException {
                if (DateTime.now().isAfter(deadline)) rethrow;
              } on HttpException {
                if (DateTime.now().isAfter(deadline)) rethrow;
              } on _SplashLoading {
                if (DateTime.now().isAfter(deadline)) {
                  throw const SplashEngineException('Splash启动超时');
                }
              } on SplashRequestException catch (error) {
                if (error.kind != DecisionFailureKind.timedOut ||
                    DateTime.now().isAfter(deadline)) {
                  rethrow;
                }
              }
              await Future<void>.delayed(const Duration(milliseconds: 100));
            }
            portReservation.release();
            portReservation = null;
            if (addressInUseExit) {
              await _stopRun(run);
              continue;
            }
            break;
          }
          if (run.exit != null ||
              run.cancellation.isCancelled ||
              _shuttingDown ||
              (cancellation?.isCancelled ?? false) ||
              epoch != _startEpoch) {
            throw const SplashEngineException('Splash启动已取消或进程退出');
          }
          run.status = RuntimeInstanceStatus.ready;
          final checked =
              _drafterChecks[_drafterKey(artifactId, configuration)];
          if (checked != null && checked.stage == DrafterStage.prepared) {
            _drafterChecks[_drafterKey(
              artifactId,
              configuration,
            )] = DrafterCheck(
              stage: DrafterStage.running,
              type: checked.type,
              source: checked.source,
            );
          }
          _publish();
          return run.snapshot();
        } catch (error) {
          final cancelledByCaller =
              run.exit == null &&
              (_shuttingDown ||
                  (cancellation?.isCancelled ?? false) ||
                  run.cancellation.isCancelled);
          if (run.exit != null && run.stderr.isEmpty) {
            // Allow the stderr pipe listener a moment to deliver fast-crash bytes.
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          final checked =
              _drafterChecks[_drafterKey(artifactId, configuration)];
          _drafterChecks[_drafterKey(artifactId, configuration)] = DrafterCheck(
            type: checked?.type,
            source: checked?.source,
            error: run.safe(error.toString()),
          );
          final details = run.stderr.toString();
          final failure = run.exit == null
              ? '$error'
              : 'Splash启动进程退出（状态 ${run.exit}）：$error';
          final message = run.safe(
            details.isEmpty
                ? failure
                : '$failure\n启动日志：${details.length > 4000 ? details.substring(details.length - 4000) : details}',
          );
          try {
            await _stopRun(run);
            if (cancelledByCaller) {
              run.status = RuntimeInstanceStatus.stopped;
              run.error = null;
            } else {
              run.status = RuntimeInstanceStatus.failed;
              run.error = message;
            }
          } catch (cleanup) {
            run.status = RuntimeInstanceStatus.failed;
            run.error = run.safe('$message；收尾：$cleanup');
          }
          _publish();
          throw SplashEngineException(
            cancelledByCaller ? message : (run.error ?? message),
          );
        } finally {
          portReservation?.release();
          if (!startupDone.isCompleted) startupDone.complete();
        }
      } finally {
        _preparing.remove(binding);
        await _syncUses();
      }
    });
    return _startups.track(operation);
  }

  Future<void> _awaitStartupJobs() => _startups.drainAll();

  _SplashRun _admit(String id) {
    final run = _runs[id];
    if (_shuttingDown ||
        run == null ||
        run.status != RuntimeInstanceStatus.ready ||
        run.cancellation.isCancelled) {
      throw const SplashRequestException(
        'Splash实例尚未Ready或已停止',
        kind: DecisionFailureKind.notReady,
      );
    }
    return run;
  }

  RequestPermit _permit(_SplashRun run, DecisionCancellation? external) {
    final permit = RequestPermit(external);
    if (permit.cancellation.isCancelled) {
      permit.dispose();
      throw const SplashRequestException(
        'Splash请求已取消',
        kind: DecisionFailureKind.cancelled,
      );
    }
    run.requests.add(permit);
    _publish();
    return permit;
  }

  void _release(_SplashRun run, RequestPermit permit) {
    if (!run.requests.remove(permit)) {
      permit.dispose();
      return;
    }
    permit.dispose();
    _publish();
  }

  Future<void> _checkedIdentity(_SplashRun run, {_SplashBudget? budget}) async {
    try {
      await _identity(run, budget: budget);
    } catch (error) {
      if (budget?.cancellation.isCancelled == true) throw budget!.terminal;
      if (error is SplashRequestException &&
          [
            DecisionFailureKind.cancelled,
            DecisionFailureKind.timedOut,
          ].contains(error.kind)) {
        rethrow;
      }
      if (run.cancellation.isCancelled &&
          run.status != RuntimeInstanceStatus.failed) {
        throw const SplashRequestException(
          'Splash请求已取消',
          kind: DecisionFailureKind.cancelled,
        );
      }
      if (error is _SplashLoading) {
        throw const SplashRequestException(
          'Splash暂时未就绪，请稍后重试',
          kind: DecisionFailureKind.notReady,
        );
      }
      if (error is SocketException || error is HttpException) {
        // Transient transport hiccup while the process is still ours; do not
        // poison a healthy instance or leave an unowned process alive.
        throw SplashRequestException(
          run.safe('Splash瞬时连接失败，请稍后重试：$error'),
          kind: DecisionFailureKind.notReady,
        );
      }
      if (!run.cancellation.isCancelled) {
        run.status = RuntimeInstanceStatus.failed;
        run.error = run.safe('Splash Ready身份失效：$error');
        run.cancellation.cancel();
        _publish();
        unawaited(
          _serial(() async {
            try {
              await _stopRun(run);
            } catch (cleanup) {
              run.error = run.safe('${run.error}；收尾：$cleanup');
            }
            _publish();
          }),
        );
      }
      throw SplashRequestException(
        run.safe('Splash Ready身份失效：$error'),
        kind: DecisionFailureKind.notReady,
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
    final run = _admit(instanceId);
    if (run.generation != expectedGeneration ||
        !run.snapshot().capabilities.contains(
          RuntimeCapability.textGeneration,
        )) {
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    }
    final permit = _permit(run, cancellation);
    final budget = _SplashBudget(call.timeout, permit.cancellation);
    try {
      await _checkedIdentity(run, budget: budget);
      final remaining = budget.remaining;
      // Connection/header/non-SSE/idle timeouts are enforced by NativeTextCall.
      budget.close();
      await call.forward(
        address: run.endpoint,
        model: run.id,
        authentication: run.headers,
        redact: run.safe,
        remaining: remaining,
        cancellation: permit.cancellation,
        consume: consume,
      );
    } catch (error) {
      if (budget.timedOut) throw budget.terminal;
      rethrow;
    } finally {
      budget.close();
      _release(run, permit);
    }
  }

  @override
  Future<TextResult> generateText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) async {
    final run = _admit(instanceId);
    final permit = _permit(run, cancellation);
    final budget = _SplashBudget(timeout, permit.cancellation);
    try {
      await _checkedIdentity(run, budget: budget);
      return await _text(
        run,
        request,
        budget.remaining,
        permit.cancellation,
        budget: budget,
      );
    } catch (error) {
      throw _requestError(
        error,
        timedOut: budget.timedOut,
        cancelled:
            run.cancellation.isCancelled || permit.cancellation.isCancelled,
      );
    } finally {
      budget.close();
      _release(run, permit);
    }
  }

  @override
  Future<DecisionResult> decide(
    String instanceId,
    DecisionRequest request, {
    Duration timeout = const Duration(seconds: 60),
    DecisionCancellation? cancellation,
  }) async {
    final result = await decideBatch(
      instanceId,
      DecisionBatchRequest(
        state: request.state,
        questions: {
          'council_choice': ChoiceQuestion(
            instructions: request.instructions,
            options: request.options,
          ),
        },
      ),
      timeout: timeout,
      cancellation: cancellation,
    );
    return DecisionResult.parse(
      result.rawResponse,
      request,
      expectedModel: result.model,
      elapsed: result.elapsed,
    );
  }

  @override
  Future<DecisionBatchResult> decideBatch(
    String instanceId,
    DecisionBatchRequest request, {
    Duration timeout = const Duration(seconds: 60),
    DecisionCancellation? cancellation,
    DecisionIOTrace? ioTrace,
  }) async {
    final run = _admit(instanceId);
    if (!run.supportsSystemone) {
      throw const SplashRequestException(
        '该 Splash 版本未声明原生决策接口',
        kind: DecisionFailureKind.notReady,
      );
    }
    final permit = _permit(run, cancellation);
    ioTrace?.bindOwnerCredentials(run.apiKeys);
    final budget = _SplashBudget(timeout, permit.cancellation);
    final watch = Stopwatch()..start();
    String? raw;
    try {
      await _checkedIdentity(run, budget: budget);
      final body = jsonEncode(request.toSystemone(model: run.id));
      ioTrace?.sent(body);
      final response = await sendLocalHttpRequest(
        method: 'POST',
        uri: run.endpoint.resolve('/v1/systemone'),
        headers: run.headers,
        encodedJsonBody: body,
        timeout: budget.remaining,
        maxResponseBytes: decisionMaxResponseBytes,
        cancellations: [
          run.cancellation,
          permit.cancellation,
          budget.cancellation,
        ],
      );
      raw = response.body;
      ioTrace?.received(raw, response.statusCode);
      if (response.statusCode != 200) {
        throw SplashRequestException(
          'Splash 原生决策 HTTP ${response.statusCode}',
          kind: DecisionFailureKind.failed,
          rawResponse: run.safe(raw),
        );
      }
      final result = DecisionBatchResult.parse(
        raw,
        request,
        expectedModel: run.responseModel!,
        elapsed: watch.elapsed,
      );
      await _checkedIdentity(run, budget: budget);
      budget.remaining;
      if (run.cancellation.isCancelled || permit.cancellation.isCancelled) {
        throw const SplashRequestException(
          'Splash决策已取消',
          kind: DecisionFailureKind.cancelled,
        );
      }
      return result;
    } catch (error) {
      final failure = _requestError(
        error,
        timedOut: budget.timedOut,
        cancelled:
            run.cancellation.isCancelled || permit.cancellation.isCancelled,
      );
      throw SplashRequestException(
        run.safe(failure.message),
        kind: failure.kind,
        rawResponse: failure.rawResponse == null && raw == null
            ? null
            : run.safe(failure.rawResponse ?? raw!),
      );
    } finally {
      ioTrace?.seal();
      budget.close();
      _release(run, permit);
    }
  }

  @override
  Stream<TextStreamEvent> streamText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) => createCancellableEventStream<TextStreamEvent>(
    externalCancellation: cancellation,
    pump: (emit, streamCancel, _) =>
        _streamInto(instanceId, request, timeout, streamCancel, emit),
  );

  Future<void> _streamInto(
    String instanceId,
    TextRequest request,
    Duration timeout,
    DecisionCancellation cancellation,
    void Function(TextStreamEvent) emit,
  ) async {
    final run = _admit(instanceId);
    final permit = _permit(run, cancellation);
    final budget = _SplashBudget(timeout, permit.cancellation);
    try {
      await _checkedIdentity(run, budget: budget);
      if (permit.cancellation.isCancelled) {
        throw const SplashRequestException(
          'Splash请求已取消',
          kind: DecisionFailureKind.cancelled,
        );
      }
      final decoder = TextStreamDecoder(expectedModel: run.responseModel!);
      await streamLocalSse(
        uri: run.endpoint.resolve('/v1/chat/completions'),
        headers: run.headers,
        encodedJsonBody: request.encodeChat(
          model: run.id,
          stream: true,
          splash: true,
        ),
        totalTimeout: budget.remaining,
        idleTimeout: timeout,
        maxTotalBytes: 4 * 1024 * 1024,
        requireEventStream: false,
        allowTrailingEventWithoutBlankLine: false,
        cancellations: [
          run.cancellation,
          permit.cancellation,
          budget.cancellation,
        ],
        onHttpError: (statusCode, _) =>
            throw SplashEngineException('Splash文本流失败：$statusCode'),
        onEvent: (payload) {
          budget.remaining;
          if (run.cancellation.isCancelled || permit.cancellation.isCancelled) {
            throw const SplashEngineException('Splash请求已取消');
          }
          final event = decoder.add(payload);
          if (event != null) emit(event);
        },
      );
      budget.remaining;
      if (run.cancellation.isCancelled || permit.cancellation.isCancelled) {
        throw const SplashEngineException('Splash请求已取消');
      }
      final result = decoder.finish();
      await _checkedIdentity(run, budget: budget);
      if (budget.timedOut) {
        throw const SplashRequestException(
          'Splash请求超时',
          kind: DecisionFailureKind.timedOut,
        );
      }
      if (run.cancellation.isCancelled || permit.cancellation.isCancelled) {
        throw const SplashRequestException(
          'Splash请求已取消',
          kind: DecisionFailureKind.cancelled,
        );
      }
      emit(TextStreamEvent.complete(result));
    } catch (error) {
      throw _requestError(
        error,
        timedOut: budget.timedOut,
        cancelled:
            run.cancellation.isCancelled || permit.cancellation.isCancelled,
      );
    } finally {
      budget.close();
      _release(run, permit);
    }
  }

  @override
  Future<void> stop(String instanceId) {
    final run = _runs[instanceId];
    if (run == null) {
      return Future.error(const SplashEngineException('Splash实例不存在'));
    }
    run.cancellation.cancel();
    return _serial(() async {
      await _startups.forKey(instanceId);
      if (run.status == RuntimeInstanceStatus.stopped) return;
      run.status = RuntimeInstanceStatus.stopping;
      _publish();
      try {
        run.status = RuntimeInstanceStatus.stopping;
        await _stopRun(run);
        run.status = RuntimeInstanceStatus.stopped;
        if (run.temporaryTest) _runs.remove(run.id);
      } catch (error) {
        run.status = RuntimeInstanceStatus.failed;
        run.error = run.safe('$error');
        rethrow;
      } finally {
        _publish();
      }
    });
  }

  @override
  void Function() holdStartAdmission() => _lifecycle.holdStartAdmission(
    throwIfShuttingDown: true,
    shutdownError: () => const SplashEngineException('Splash正在退出'),
  );

  void beginShutdown() => _lifecycle.beginShutdown(
    bumpEpochOnShutdown: true,
    onBegin: () {
      for (final run in _runs.values) {
        run.cancellation.cancel();
      }
    },
  );

  Future<void> _drainRuns() async {
    Object? first;
    final targets = _runs.values
        .where((run) => run.status != RuntimeInstanceStatus.stopped)
        .toList();
    await Future.wait(
      targets.map((run) async {
        try {
          run.status = RuntimeInstanceStatus.stopping;
          await _stopRun(run);
          run.status = RuntimeInstanceStatus.stopped;
          if (run.temporaryTest) _runs.remove(run.id);
        } catch (error) {
          run.status = RuntimeInstanceStatus.failed;
          run.error = run.safe('$error');
          first ??= error;
        }
      }),
    );
    _publish();
    if (first != null) throw first!;
  }

  void _cancelActivePreparations() {
    for (final shared in _modelPreparations.values.toList()) {
      shared.cancellation.cancel();
    }
  }

  @override
  Future<void> stopManaged() {
    final release = holdStartAdmission();
    return _lifecycle
        .runRecycle(() {
          for (final run in _runs.values) {
            run.cancellation.cancel();
          }
          _cancelActivePreparations();
          return _serial(() async {
            await _awaitStartupJobs();
            await _awaitPreparationJobs();
            await _drainRuns();
          });
        })
        .whenComplete(release);
  }

  @override
  Future<void> shutdown() => _lifecycle.runShutdown(() {
    beginShutdown();
    _cancelActivePreparations();
    return _serial(() async {
      await _awaitStartupJobs();
      await _awaitPreparationJobs();
      await _drainRuns();
    });
  });

  Future<void> detachLinked({required Future<void> Function() persistRemoval}) {
    final release = holdStartAdmission();
    return _serial(() async {
      if (hasLiveInstances ||
          _runs.values.any((run) => !run.requests.isEmpty)) {
        throw const SplashEngineException('Splash仍有启动/运行实例，不能解除关联');
      }
      await persistRemoval();
      beginShutdown();
    }).whenComplete(release);
  }

  Future<void> refreshInstallation() => _serial(() async {
    try {
      await _assertInstallation();
    } catch (_) {
      // Presence failures have already been recorded by the installation owner.
    }
    _publish();
  });

  Future<void> readParameters() => _serial(() async {
    final epoch = _startEpoch;
    final current = await inspectInstallation(
      _installation.root,
      io: io,
      readParameters: true,
    );
    if (_shuttingDown || epoch != _startEpoch) {
      throw const SplashEngineException('Splash 参数读取已取消');
    }
    _installation = current;
    _publish();
  });

  Future<void> close() async {
    await engineLogs.close();
    await _changes.close();
  }

  Future<void> _verifyBinding(SplashModelBinding binding) async {
    final current = await _readBinding(binding.artifactId, binding.assembly);
    if (current.nativeModel != binding.nativeModel ||
        current.assemblyModel != binding.assemblyModel ||
        current.family != binding.family ||
        current.targetFormat != binding.targetFormat ||
        current.tokenizer.path != binding.tokenizer.path ||
        current.roles.length != binding.roles.length ||
        binding.roles.entries.any((e) => current.roles[e.key] != e.value)) {
      throw const SplashEngineException('Splash 绑定路径或模型选择已变化');
    }
  }

  Future<Map<String, Object?>> _json(
    _SplashRun run,
    String path, {
    _SplashBudget? budget,
  }) async {
    final clock =
        budget ??
        _SplashBudget(const Duration(seconds: 5), DecisionCancellation());
    try {
      final response = await sendLocalHttpRequest(
        method: 'GET',
        uri: run.endpoint.resolve(path),
        headers: run.headers,
        timeout: clock.remaining,
        maxResponseBytes: 16 * 1024 * 1024,
        cancellations: [run.cancellation, clock.cancellation],
      );
      if (response.statusCode == 503) throw const _SplashLoading();
      if (response.statusCode != 200) {
        throw SplashEngineException(
          run.safe('Splash $path失败：${response.statusCode} ${response.body}'),
        );
      }
      return _object(jsonDecode(response.body), 'Splash $path');
    } on LocalHttpException catch (error) {
      if (error.kind == LocalHttpFailureKind.timedOut) {
        throw SplashRequestException(
          'Splash $path 请求超时',
          kind: DecisionFailureKind.timedOut,
        );
      }
      if (error.kind == LocalHttpFailureKind.cancelled) {
        throw clock.terminal;
      }
      throw SplashEngineException(run.safe('Splash $path失败：${error.message}'));
    } on SplashRequestException catch (error) {
      if (error.kind == DecisionFailureKind.timedOut) {
        throw SplashRequestException('Splash $path 请求超时', kind: error.kind);
      }
      rethrow;
    } finally {
      if (budget == null) clock.close();
    }
  }

  Future<void> _identity(
    _SplashRun run, {
    bool initial = false,
    _SplashBudget? budget,
  }) async {
    if (initial) {
      if (budget == null) {
        await _assertInstallation();
      } else {
        await budget.wait(_assertInstallation);
      }
    }
    final ready = await _json(run, '/ready', budget: budget);
    if (ready['status'] != 'ready') throw const _SplashLoading();
    final status = await _json(run, '/status', budget: budget);
    final instance = _object(status['instance'], 'Splash instance');
    final transport = _object(status['transport'], 'Splash transport');
    if (instance['pid'] != run.child!.pid ||
        instance['model'] != run.binding.nativeModel ||
        instance['host'] != '127.0.0.1' ||
        instance['port'] != run.endpoint.port ||
        instance['id'] is! String ||
        transport['restarts'] is! int) {
      throw const SplashEngineException('Splash响应无法绑定本应用所生模型/PID');
    }
    if (!initial &&
        (instance['id'] != run.serverId ||
            transport['restarts'] != run.transportEpoch)) {
      throw const SplashEngineException('Splash运行代次已变化');
    }
    if (status['ready'] != true ||
        transport['ready'] != true ||
        transport['recovering'] != false ||
        transport['stopped'] != false) {
      throw const _SplashLoading();
    }
    final modalities = status['input_modalities'];
    final decisionModel = status['decision_model'];
    run.textGeneration =
        status['generation'] != false &&
        !(decisionModel is Map && decisionModel['generation'] == false);
    final nativeVision =
        status['vision'] == true &&
        modalities is List &&
        modalities.contains('image');
    if (run.binding.hasVision != nativeVision ||
        !run.binding.hasVision && status['vision'] == true) {
      throw const SplashEngineException('Splash 实际加载的视觉能力与装配不符');
    }
    run.inputModalities = [
      'text',
      if (nativeVision) 'image',
      if (nativeVision && modalities.contains('pdf')) 'pdf',
    ];
    _recordNativeFeatures(run, status);
    final models = await _json(run, '/v1/models', budget: budget);
    final data = models['data'];
    if (data is! List || data.isEmpty) {
      throw const SplashEngineException('Splash模型发现无效');
    }
    final ids = data.map((row) => _object(row, 'Splash model')['id']).toSet();
    final responseModel = _object(data.first, 'Splash response model')['id'];
    if (!ids.contains(run.id) ||
        !ids.contains(run.binding.nativeModel) ||
        ![run.id, run.binding.nativeModel].contains(responseModel)) {
      throw const SplashEngineException('Splash实际模型身份不符');
    }
    run.serverId ??= instance['id'] as String;
    run.transportEpoch ??= transport['restarts'] as int;
    run.responseModel ??= responseModel as String;
    final context = status['maximum_context_tokens'];
    final http = status['http'];
    final requests = http is Map ? http['requests'] : null;
    final slots = requests is Map ? requests['capacity'] : null;
    run.inferenceConcurrency = RuntimeTelemetry.splashInferenceCapacity(status);
    run.capacity = context is int && context > 0 && slots is int && slots > 0
        ? RuntimeCapacity(contextPerSlot: context, slotCount: slots)
        : null;
  }

  Future<TextResult> _text(
    _SplashRun run,
    TextRequest request,
    Duration timeout,
    DecisionCancellation? cancellation, {
    _SplashBudget? budget,
  }) async {
    final clock =
        budget ??
        _SplashBudget(timeout, cancellation ?? DecisionCancellation());
    try {
      if (clock.cancellation.isCancelled || run.cancellation.isCancelled) {
        throw const SplashEngineException('Splash请求已取消');
      }
      final response = await sendLocalHttpRequest(
        method: 'POST',
        uri: run.endpoint.resolve('/v1/chat/completions'),
        headers: run.headers,
        encodedJsonBody: request.encodeChat(model: run.id, splash: true),
        timeout: clock.remaining,
        maxResponseBytes: 16 * 1024 * 1024,
        cancellations: [run.cancellation, clock.cancellation],
      );
      if (response.statusCode != 200) {
        throw SplashEngineException(
          run.safe('Splash文本失败：${response.statusCode} ${response.body}'),
        );
      }
      if (run.cancellation.isCancelled || clock.cancellation.isCancelled) {
        throw const SplashEngineException('Splash请求已取消');
      }
      final result = TextResult.parse(
        response.body,
        expectedModel: run.responseModel!,
      );
      await _checkedIdentity(run, budget: clock);
      if (clock.timedOut) {
        throw const SplashRequestException(
          'Splash请求超时',
          kind: DecisionFailureKind.timedOut,
        );
      }
      if (run.cancellation.isCancelled || clock.cancellation.isCancelled) {
        throw const SplashRequestException(
          'Splash请求已取消',
          kind: DecisionFailureKind.cancelled,
        );
      }
      return result;
    } catch (error) {
      throw _requestError(
        error,
        timedOut: clock.timedOut,
        cancelled:
            clock.cancellation.isCancelled || run.cancellation.isCancelled,
      );
    } finally {
      if (budget == null) clock.close();
    }
  }

  Future<bool> _groupGone(int pid, Duration budget) async {
    final deadline = DateTime.now().add(budget);
    while (await io.groupAlive(pid)) {
      if (DateTime.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return true;
  }

  Future<void> _stopRun(_SplashRun run) =>
      run.stopping.run(() => _stopRunNow(run));

  Future<void> _stopRunNow(_SplashRun run) async {
    run.cancellation.cancel();
    await run.requests.cancelAndDrainAll(
      (permit) => permit.cancellation.cancel(),
      (permit) => permit.drained.future,
    );
    final child = run.child;
    if (child != null && run.groupLive) {
      // A dead Python cannot run its native close handler. Reclaim its group.
      if (run.exit != null && run.status == RuntimeInstanceStatus.failed) {
        if (await io.groupAlive(child.pid)) {
          await io.signalOwnedGroup(child.pid, ProcessSignal.sigterm);
        } else {
          run.groupLive = false;
          await _syncUses();
          return;
        }
      } else if (run.exit == null) {
        child.kill(ProcessSignal.sigterm);
      }
      try {
        await child.exitCode.timeout(const Duration(seconds: 5));
      } catch (error) {
        if (await io.groupAlive(child.pid)) {
          await io.signalOwnedGroup(child.pid, ProcessSignal.sigterm);
        } else {
          run.groupLive = false;
          await _syncUses();
          throw SplashEngineException('Splash父进程停止失败：$error');
        }
      }
      if (!await _groupGone(child.pid, const Duration(seconds: 5))) {
        await io.signalOwnedGroup(child.pid, ProcessSignal.sigterm);
        if (!await _groupGone(child.pid, const Duration(seconds: 5))) {
          await io.signalOwnedGroup(child.pid, ProcessSignal.sigkill);
          if (!await _groupGone(child.pid, const Duration(seconds: 5))) {
            throw const SplashEngineException('Splash子进程组未正常退出；强制回收后组状态仍不完整');
          }
          // Process group is verified gone after SIGKILL; resources are freed.
        }
      }
    }
    run.groupLive = false;
    await _syncUses();
  }

  Future<void> _syncUses() => useRegistry.update(this, [
    for (final binding in _preparing) ...binding.sourceHashes.keys,
    for (final run in _runs.values)
      if (run.groupLive || run.status == RuntimeInstanceStatus.starting)
        ...run.binding.sourceHashes.keys,
  ]);

  Future<T> _serial<T>(Future<T> Function() operation) => _queue.run(operation);

  Future<SplashModelBinding> bindModel(
    String artifactId,
    Directory candidate,
  ) => _bindModelImpl(artifactId, candidate);

  Future<SplashModelBinding> prepareModelBinding(
    String artifactId, {
    Directory? previous,
    EngineLaunchConfiguration? configuration,
    DecisionCancellation? cancellation,
  }) => _prepareModelBindingImpl(
    artifactId,
    previous: previous,
    configuration: configuration,
    cancellation: cancellation,
  );

  static Future<SplashInstallation> inspectInstallation(
    Directory candidate, {
    SplashProcessIO? io,
    bool readParameters = false,
  }) => _inspectSplashInstallation(
    candidate,
    io: io,
    readParameters: readParameters,
  );
}
