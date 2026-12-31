import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../gateway/chat_protocol.dart';
import '../platform/ephemeral_port_allocator.dart';
import '../storage/model_io_worker.dart';
import '../storage/model_library.dart';
import 'engine_launch_configuration.dart';
import 'engine_logs.dart';
import 'engine_parameter_recognition.dart';
import 'engine_runtime.dart';
import 'llama_engine.dart';
import 'omni_engine_models.dart';
import 'omni_encoders.dart';
import 'omni_memory_guard.dart';
import 'omni_relay.dart';
import 'runtime_monitor.dart';

/// Lightweight lifecycle adapter over OmniRelay (implemented in omni_relay.dart).
abstract interface class OmniRelayHandle {
  Future<Uri> start();
  Future<void> close();
}

typedef OmniRelayFactory = OmniRelayHandle Function({
  required Uri upstream,
  required OmniLaunchOptions options,
  required void Function(Map<String, Object?> event) onEvent,
});

class _OmniRelayAdapter implements OmniRelayHandle {
  _OmniRelayAdapter(this._relay);
  final OmniRelay _relay;
  @override
  Future<Uri> start() => _relay.start();
  @override
  Future<void> close() => _relay.close();
}

OmniRelayHandle _defaultOmniRelayFactory({
  required Uri upstream,
  required OmniLaunchOptions options,
  required void Function(Map<String, Object?> event) onEvent,
}) => _OmniRelayAdapter(
  OmniRelay(upstream: upstream, options: options, onEvent: onEvent),
);

typedef OmniHttpResponse = ({int statusCode, String body});

class OmniEngineState {
  const OmniEngineState({
    this.installation = LlamaInstallationStatus.absent,
    this.error,
  });
  final LlamaInstallationStatus installation;
  final String? error;
}

class OmniEngineException implements Exception {
  const OmniEngineException(this.message);
  final String message;
  @override
  String toString() => message;
}

class _ManagedOmniProcess {
  _ManagedOmniProcess({
    required this.id,
    required this.artifactId,
    required this.options,
    required this.assets,
    required this.port,
    required this.portReservation,
    required this.privateTmpDir,
    required this.outputDir,
    required this.generation,
    required this.executablePath,
    required this.mainModelPath,
    required List<String> serverArguments,
    this.launchInstanceId,
    this.launchRevision,
  }) : serverArguments = List.unmodifiable(serverArguments);

  final String id;
  final String artifactId;
  final OmniLaunchOptions options;
  final OmniAssetLayout assets;
  final int port;
  final PortReservation portReservation;
  final Directory privateTmpDir;
  final Directory outputDir;
  final int generation;
  final String executablePath;
  final String mainModelPath;
  final List<String> serverArguments;
  EngineLaunchCommand? launchCommand;
  final String? launchInstanceId;
  final int? launchRevision;

  EngineChild? child;
  OmniMemoryGuard? memoryGuard;
  OmniRelayHandle? relay;
  Uri? relayUri;
  RuntimeInstanceStatus status = RuntimeInstanceStatus.starting;
  String? startupProgress = '正在启动 llama-omni-server…';
  String? error;
  OmniSessionObservation? session;
  List<OmniFrameMetric> cachedFrames = const [];
  String? cachedMetricsDir;
  final Set<String> staleMetricsDirs = <String>{};
  DateTime? sessionClosedAt;
  bool stopping = false;
  bool initCancelled = false;
  DecisionCancellation? startupCancellation;
  Completer<void>? exited;
  Future<void>? stopFuture;
  String? tmpCanonical;
  String? outputCanonical;

  bool get hasLiveProcess =>
      child != null &&
      status != RuntimeInstanceStatus.stopped &&
      status != RuntimeInstanceStatus.failed;

  RuntimeInstance toSnapshot() => RuntimeInstance(
    id: id,
    artifactId: artifactId,
    status: status,
    generation: generation,
    activeRequests: 0,
    // Omni does not serve OpenAI gateway requests; clients connect via WS /backend.
    acceptingRequests: false,
    hasLiveProcess: hasLiveProcess,
    capabilities: const {},
    error: error,
    startupProgress: startupProgress,
    capacity: RuntimeCapacity(
      contextPerSlot: options.contextSize,
      slotCount: 1,
    ),
    inferenceConcurrency: 1,
    launchInstanceId: launchInstanceId,
    launchRevision: launchRevision,
  );
}

/// Runtime owner for OpenBMB/llama.cpp-omni (`llama-omni-server`).
class OmniEngine
    implements EngineRuntime, RuntimeMonitorSource, EngineLogSource {
  OmniEngine({
    required this.library,
    required this.linkedInstallation,
    required this.installationId,
    EngineProcessIO? io,
    this.sourceBuild,
    this.runtimeRoot,
    this.encoders = const {},
    this.relayFactory,
    this.metricsReader = const OmniMetricsReader(),
    this.healthTimeout = const Duration(seconds: 60),
    this.healthPollInterval = const Duration(milliseconds: 250),
    this.initTimeout = const Duration(minutes: 5),
    this.stopGracePeriod = const Duration(seconds: 5),
    this.httpClientFactory,
    EphemeralPortAllocator? portAllocator,
  }) : io = io ?? NativeEngineProcessIO(),
       _portAllocator = portAllocator ?? EphemeralPortAllocator.instance {
    _observedVersion = linkedInstallation.version;
    _binarySha256 = linkedInstallation.sha256;
    _recognition = _buildRecognition(linkedInstallation);
  }

  final ModelLibrary library;
  final LinkedLlamaInstallation linkedInstallation;
  final String installationId;
  final EngineProcessIO io;
  final Map<String, Object?>? sourceBuild;
  final Directory? runtimeRoot;
  final Map<OmniEncoder,OmniEncoderDownload> encoders;
  final OmniRelayFactory? relayFactory;
  final OmniMetricsReader metricsReader;
  final Duration healthTimeout;
  final Duration healthPollInterval;
  final Duration initTimeout;
  final Duration stopGracePeriod;
  final HttpClient Function()? httpClientFactory;
  final EphemeralPortAllocator _portAllocator;

  final _changes = StreamController<OmniEngineState>.broadcast();
  final _logs = EngineLogBuffer();
  final _processes = <String, _ManagedOmniProcess>{};
  final _holds = <Object>{};

  OmniEngineState _state = const OmniEngineState();
  String? _observedVersion;
  String? _binarySha256;
  EngineParameterRecognition _recognition =
      EngineParameterRecognition.builtIn(family: EngineFamily.llamaCppOmni);
  int _nextGeneration = 1;
  bool _shuttingDown = false;
  bool _closed = false;

  EngineFamily get family => EngineFamily.llamaCppOmni;
  Stream<OmniEngineState> get changes => _changes.stream;
  OmniEngineState get state => _state;
  String? get observedVersion => _observedVersion;
  String? get binarySha256 => _binarySha256;
  EngineParameterRecognition get parameterRecognition => _recognition;
  bool get hasLiveInstances =>
      _processes.values.any((process) => process.hasLiveProcess);

  @override
  EngineLogBuffer get engineLogs => _logs;

  @override
  List<RuntimeInstance> get runtimeInstances =>
      List.unmodifiable(_processes.values.map((p) => p.toSnapshot()));

  EngineLaunchCommand previewLaunch(
    String artifactId, {
    EngineLaunchConfiguration? configuration,
  }) {
    final asset = library.state.artifacts
        .where((a) => a.id == artifactId)
        .firstOrNull;
    if (asset == null || asset.files.isEmpty) {
      throw const OmniEngineException('请选择有效的 Omni GGUF 主模型文件');
    }
    final config = configuration ??
        EngineLaunchConfiguration(family: EngineFamily.llamaCppOmni);
    return config.command(
      executable: linkedInstallation.path,
      modelPath: asset.files.first.path,
      hasLesLayout: asset.hasLesLayout,
      recognition: _recognition,
    );
  }

  String? actualVersionFor(String runId) =>
      _processes.containsKey(runId) ? _observedVersion : null;

  EngineLaunchCommand? actualCommandFor(String runId) {
    final process = _processes[runId];
    if (process == null) return null;
    return process.launchCommand ??
        EngineLaunchCommand(
          executable: process.executablePath,
          arguments: process.serverArguments,
        );
  }

  /// Returns the loopback relay WebSocket URI when active for an instance.
  Uri? relayUriFor(String launchInstanceId) {
    for (final process in _processes.values) {
      if (process.launchInstanceId == launchInstanceId &&
          process.hasLiveProcess) {
        return process.relayUri;
      }
    }
    return null;
  }

  /// Returns the native loopback HTTP port when active for an instance.
  int? portFor(String launchInstanceId) {
    for (final process in _processes.values) {
      if (process.launchInstanceId == launchInstanceId &&
          process.hasLiveProcess) {
        return process.port;
      }
    }
    return null;
  }

  /// Returns the native loopback URI map for display in instance/monitor views.
  List<String> endpointUrlsFor(String launchInstanceId) {
    final port = portFor(launchInstanceId);
    if (port == null) return OmniDefaults.nativeEndpoints;
    final relay = relayUriFor(launchInstanceId);
    return [
      'GET http://127.0.0.1:$port/health',
      'GET http://127.0.0.1:$port/live',
      'POST http://127.0.0.1:$port/v1/stream/omni_init',
      relay != null ? 'WS $relay（转发）' : 'WS ws://127.0.0.1:$port/backend',
    ];
  }

  EngineParameterRecognition _buildRecognition(
    LinkedLlamaInstallation installation,
  ) {
    final help = installation.helpOutput;
    if (help != null && help.trim().isNotEmpty) {
      return EngineParameterRecognition.fromHelp(
        help,
        family: EngineFamily.llamaCppOmni,
        version: installation.version,
        executablePath: installation.path,
        contentFingerprint: installation.sha256,
      );
    }
    return EngineParameterRecognition.builtIn(
      family: EngineFamily.llamaCppOmni,
      version: installation.version,
      executablePath: installation.path,
      contentFingerprint: installation.sha256,
    );
  }

  void _publish() {
    if (!_changes.isClosed) _changes.add(_state);
  }

  void _setState(OmniEngineState next) {
    _state = next;
    _publish();
  }

  void beginShutdown() {
    _shuttingDown = true;
  }

  Future<void> refreshInstallation() async {
    try {
      final binary = File(linkedInstallation.path);
      if (await FileSystemEntity.type(binary.path, followLinks: false) !=
          FileSystemEntityType.file) {
        _setState(
          const OmniEngineState(
            installation: LlamaInstallationStatus.failed,
            error: 'llama-omni-server 可执行文件缺失或不是普通文件',
          ),
        );
        return;
      }
      final canonical = await binary.resolveSymbolicLinks();
      if (canonical != linkedInstallation.path) {
        _setState(
          const OmniEngineState(
            installation: LlamaInstallationStatus.failed,
            error: 'llama-omni-server 路径发生变化',
          ),
        );
        return;
      }
      final mode = (await binary.stat()).mode;
      if (mode & 0x49 == 0) {
        _setState(
          const OmniEngineState(
            installation: LlamaInstallationStatus.failed,
            error: 'llama-omni-server 缺少可执行权限',
          ),
        );
        return;
      }
      final parent = binary.parent;
      await for (final entry in parent.list(followLinks: false)) {
        if (!entry.path.endsWith('.dylib') &&
            !entry.path.endsWith('.metallib')) {
          continue;
        }
        final depCanonical = await entry.resolveSymbolicLinks();
        if (!depCanonical.startsWith('${parent.path}/') ||
            !await File(depCanonical).exists()) {
          _setState(
            const OmniEngineState(
              installation: LlamaInstallationStatus.failed,
              error: 'Omni 运行依赖动态库越界或失效',
            ),
          );
          return;
        }
      }
      final sha = await sha256FileInIsolate(canonical);
      final expected = linkedInstallation.fingerprints[canonical];
      if (expected == null || expected.isEmpty) {
        _setState(
          const OmniEngineState(
            installation: LlamaInstallationStatus.failed,
            error: 'llama-omni-server 缺少可信文件指纹，已拒绝运行',
          ),
        );
        return;
      }
      if (sha != expected) {
        _setState(
          const OmniEngineState(
            installation: LlamaInstallationStatus.failed,
            error: 'llama-omni-server 文件指纹校验失败，已拒绝运行',
          ),
        );
        return;
      }
      final expectedRuntime = sourceBuild?['runtime_sha256'];
      if (expectedRuntime is Map) {
        for (final entry in expectedRuntime.entries) {
          final rel = entry.key;
          final expectedHash = entry.value;
          if (rel is! String || expectedHash is! String) continue;
          final depFile = File('${parent.path}/$rel');
          if (await FileSystemEntity.type(depFile.path, followLinks: false) !=
                  FileSystemEntityType.file &&
              await FileSystemEntity.type(depFile.path, followLinks: false) !=
                  FileSystemEntityType.link) {
            _setState(
              OmniEngineState(
                installation: LlamaInstallationStatus.failed,
                error: 'Omni 运行依赖缺失：$rel',
              ),
            );
            return;
          }
          final depCanonical = await depFile.resolveSymbolicLinks();
          if (!depCanonical.startsWith('${parent.path}/')) {
            _setState(
              OmniEngineState(
                installation: LlamaInstallationStatus.failed,
                error: 'Omni 运行依赖越界：$rel',
              ),
            );
            return;
          }
          final actualHash = await sha256FileInIsolate(depCanonical);
          if (actualHash != expectedHash) {
            _setState(
              OmniEngineState(
                installation: LlamaInstallationStatus.failed,
                error: 'Omni 运行依赖指纹校验失败：$rel',
              ),
            );
            return;
          }
        }
      }
      _binarySha256 = sha;
      _setState(
        const OmniEngineState(installation: LlamaInstallationStatus.installed),
      );
    } catch (error) {
      _setState(
        OmniEngineState(
          installation: LlamaInstallationStatus.failed,
          error: 'Omni 安装核验失败：$error',
        ),
      );
    }
  }

  Future<void> readParameters() async {
    final inspected = await inspectLinkedOmni(File(linkedInstallation.path), io);
    _observedVersion = inspected.version;
    _recognition = _buildRecognition(inspected);
    _publish();
  }

  Future<void> detachLinked({
    required Future<void> Function() persistRemoval,
  }) async {
    if (hasLiveInstances) {
      throw const OmniEngineException('请先停止该 Omni 引擎的模型实例');
    }
    await persistRemoval();
    _setState(const OmniEngineState(installation: LlamaInstallationStatus.absent));
  }

  @override
  void Function() holdStartAdmission() {
    final token = Object();
    _holds.add(token);
    return () => _holds.remove(token);
  }

  @override
  Future<RuntimeInstance> startRuntime(String artifactId) =>
      startWithConfiguration(
        artifactId,
        EngineLaunchConfiguration(family: EngineFamily.llamaCppOmni),
      );

  Future<RuntimeInstance> startWithConfiguration(
    String artifactId,
    EngineLaunchConfiguration configuration, {
    String? launchInstanceId,
    int? launchRevision,
    DecisionCancellation? cancellation,
  }) async {
    if (_closed || _shuttingDown) {
      throw const OmniEngineException('Omni 引擎已关闭');
    }
    if (_holds.isNotEmpty) {
      throw const OmniEngineException('引擎总开关已关闭');
    }
    if (configuration.family != EngineFamily.llamaCppOmni) {
      throw const OmniEngineException('启动配置与 Omni 引擎不匹配');
    }
    await refreshInstallation();
    if (_state.installation != LlamaInstallationStatus.installed) {
      throw OmniEngineException(_state.error ?? 'Omni 引擎未就绪');
    }
    final asset = library.state.artifacts
        .where((a) => a.id == artifactId)
        .firstOrNull;
    if (asset == null || asset.format != 'GGUF' || asset.files.isEmpty) {
      throw const OmniEngineException('请选择有效的 Omni GGUF 主模型文件');
    }
    final mainModelPath = asset.files.first.path;
    if (await FileSystemEntity.type(mainModelPath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const OmniEngineException('Omni 主模型文件不存在或不是普通文件');
    }

    final baseOptions = OmniLaunchOptions.fromConfiguration(
      configuration,
      hasLesLayout: asset.hasLesLayout,
    );
    // Validate command generation against the single shared contract before reserving resources.
    configuration.command(
      executable: linkedInstallation.path,
      modelPath: mainModelPath,
      hasLesLayout: asset.hasLesLayout,
      recognition: _recognition,
    );
    var assets = await OmniAssetLayout.inspect(mainModelPath);
    final managed = <OmniEncoder, File>{};
    final isO55 =
        asset.ggufName == 'MiniCPM-o5-release' ||
        RegExp(
          r'MiniCPM-o-5[_.]5(?:-|[.])',
          caseSensitive: false,
        ).hasMatch(File(mainModelPath).uri.pathSegments.last);
    if (isO55 && encoders.isNotEmpty) {
      for (final entry in encoders.entries) {
        final file = await entry.value.verified();
        if (file != null) managed[entry.key] = file;
      }
      assets = OmniAssetLayout(
        modelDirectory: assets.modelDirectory,
        present: {
          ...assets.present,
          for (final key in managed.keys) key.name: true,
        },
      );
      final missingEncoders = OmniEncoder.values.where(
        (e) => assets.present[e.name] != true,
      );
      if (missingEncoders.isNotEmpty) {
        throw OmniEngineException(
          '请先在引擎管理 → llama.cpp-omni · 官方主线中下载或修复${missingEncoders.map((e) => e.label).join('、')}',
        );
      }
    }
    final missing = assets.missingFor(baseOptions);
    if (missing.isNotEmpty) {
      throw OmniEngineException(
        'Omni 主模型旁缺少必需资产目录：${missing.join('、')}',
      );
    }

    final cancelToken = cancellation ?? DecisionCancellation();
    if (cancelToken.isCancelled) {
      throw const OmniEngineException('Omni 实例启动已取消');
    }

    final id = _newInstanceId();
    final portReservation = await _portAllocator.reserve();
    Directory? privateTmpDir;
    Directory? outputDir;
    _ManagedOmniProcess? process;
    try {
      final baseRoot = runtimeRoot ?? Directory.systemTemp;
      await baseRoot.create(recursive: true);
      final baseCanonical = await baseRoot.resolveSymbolicLinks();
      privateTmpDir = await Directory(baseCanonical).createTemp('gmd-omni-tmp-');
      outputDir = await Directory(baseCanonical).createTemp('gmd-omni-out-');
      final tmpCanonical = await privateTmpDir.resolveSymbolicLinks();
      final outCanonical = await outputDir.resolveSymbolicLinks();

      // The native server resolves media relative to -m. Bind an immutable
      // per-run view without writing into the user's model directory.
      var launchPath = mainModelPath;
      if (managed.isNotEmpty) {
        final view = await Directory('$tmpCanonical/model').create();
        launchPath =
            '${view.path}/${File(mainModelPath).uri.pathSegments.last}';
        await Link(launchPath).create(mainModelPath);
        for (final name in OmniDefaults.requiredSiblingDirectories) {
          final source =
              managed.entries
                  .where((e) => e.key.name == name)
                  .firstOrNull
                  ?.value
                  .parent
                  .path ??
              '${assets.modelDirectory}/$name';
          if (assets.present[name] == true) {
            await Link('${view.path}/$name').create(source);
          }
        }
      }
      final launchCommand = configuration.command(
        executable: linkedInstallation.path,
        modelPath: launchPath,
        hasLesLayout: asset.hasLesLayout,
        port: portReservation.port,
        recognition: _recognition,
      );
      final args = launchCommand.arguments;
      final options = baseOptions.withEffectiveArguments(args);

      process = _ManagedOmniProcess(
        id: id,
        artifactId: artifactId,
        options: options,
        assets: assets,
        port: portReservation.port,
        portReservation: portReservation,
        privateTmpDir: privateTmpDir,
        outputDir: outputDir,
        generation: _nextGeneration++,
        executablePath: linkedInstallation.path,
        mainModelPath: mainModelPath,
        serverArguments: args,
        launchInstanceId: launchInstanceId,
        launchRevision: launchRevision,
      )
        ..launchCommand = launchCommand
        ..tmpCanonical = tmpCanonical
        ..outputCanonical = outCanonical
        ..startupCancellation = cancelToken;
      _processes[id] = process;
      _publish();

      final guarded = configuration.formValues['--omni-memory-guard'] != 'false';
      final child = io is EnvironmentEngineProcessIO
          ? await (io as EnvironmentEngineProcessIO).startWithEnvironment(
              linkedInstallation.path,
              args,
              environment: {
                'TMPDIR': tmpCanonical,
                if (!guarded && options.moeSlotBank > 0)
                  ...OmniDefaults.realtimeEnvironment,
                if (guarded && options.moeSlotBank > 0) ...{
                  'LLAMA_MOE_LOOKAHEAD_PREFETCH': '0',
                  'LLAMA_PREFETCH_LIMIT': '0',
                  'LLAMA_MOE_F_NOCACHE': '1',
                },
              },
            )
          : await io.start(linkedInstallation.path, args);
      process.child = child;
      final exited = Completer<void>();
      process.exited = exited;
      unawaited(
        child.exitCode.then(
          (code) {
            if (!exited.isCompleted) exited.complete();
            if (!process!.stopping &&
                process.status != RuntimeInstanceStatus.stopped) {
              process.error ??= 'llama-omni-server 已退出（exitCode=$code）';
              unawaited(_stopProcess(process, markFailed: true));
            }
          },
          onError: (Object error) {
            if (!exited.isCompleted) exited.complete();
          },
        ),
      );

      if (guarded && io is NativeEngineProcessIO) {
        final owned = process;
        owned.memoryGuard = OmniMemoryGuard(child.pid, (message) {
          if (exited.isCompleted || owned.stopping) return;
          owned.error ??= message;
          child.kill(ProcessSignal.sigkill);
          unawaited(_stopProcess(owned, markFailed: true));
        })..start();
      }

      void onLogLine(String line) {
        final updated = OmniSessionObservation.applyLogLine(
          process!.session,
          _redactOmniLog(line),
        );
        if (updated != null && updated != process.session) {
          process.session = updated;
          _publish();
        }
      }

      _logs.capture(
        child.stdout,
        engine: installationId,
        instance: id,
        channel: 'stdout',
        onLine: onLogLine,
      );
      _logs.capture(
        child.stderr,
        engine: installationId,
        instance: id,
        channel: 'stderr',
        onLine: onLogLine,
      );

      process.startupProgress = '等待 /health 就绪…';
      _publish();
      await _waitForHealth(process, cancelToken);

      process.status = RuntimeInstanceStatus.initializing;
      process.startupProgress = '正在初始化 Omni（omni_init）…';
      _publish();
      await _runOmniInit(process, cancelToken);

      if (cancelToken.isCancelled || process.stopping || _shuttingDown) {
        throw const OmniEngineException('Omni 实例启动已取消');
      }

      {
        process.startupProgress = '正在启动本地 WS /backend 转发…';
        _publish();
        final factory = relayFactory ?? _defaultOmniRelayFactory;
        final relay = factory(
          upstream: Uri.parse('ws://127.0.0.1:${process.port}/backend'),
          options: options,
          onEvent: (event) => _handleRelayEvent(process!.id, event),
        );
        process.relay = relay;
        final relayUri = await relay.start();
        if (cancelToken.isCancelled || process.stopping || _shuttingDown) {
          await relay.close();
          process.relay = null;
          throw const OmniEngineException('Omni 实例启动已取消');
        }
        process.relayUri = relayUri;
      }

      process.status = RuntimeInstanceStatus.ready;
      process.startupProgress = null;
      process.startupCancellation = null;
      _publish();
      return process.toSnapshot();
    } catch (error) {
      if (process != null) {
        process.error ??= '$error';
        process.startupProgress = null;
        process.startupCancellation = null;
        await _stopProcess(process, markFailed: !cancelToken.isCancelled);
        if (process.error != '$error') {
          throw OmniEngineException(process.error!);
        }
      } else {
        portReservation.release();
        if (privateTmpDir != null) await _safeDeleteDir(privateTmpDir);
        if (outputDir != null) await _safeDeleteDir(outputDir);
      }
      rethrow;
    }
  }

  void _handleRelayEvent(String instanceId, Map<String, Object?> event) {
    final process = _processes[instanceId];
    if (process == null) return;
    if (event['type'] == 'session.closed') {
      if (process.cachedMetricsDir case final dir?) {
        process.staleMetricsDirs.add(dir);
      }
      process.cachedFrames = const [];
      process.cachedMetricsDir = null;
      process.sessionClosedAt = DateTime.now();
    } else if (event['type'] == 'session.init') {
      process.sessionClosedAt = null;
    }
    final updated = OmniSessionObservation.applyRelayEvent(
      process.session,
      event,
    );
    if (updated != null && updated != process.session) {
      process.session = updated;
      _publish();
    }
  }

  static final _sensitiveLogPattern = RegExp(
    r'"(?:text|transcript|content|prompt|audio|pcm|data|image|frame|delta)"\s*:\s*"[^"]*"',
    caseSensitive: false,
  );
  static final _base64PayloadPattern = RegExp(r'[A-Za-z0-9+/=]{128,}');
  static final _dataUriPattern = RegExp(r'data:[a-zA-Z0-9/+.-]+;base64,[^\s"]+');

  static String _redactOmniLog(String line) {
    var safe = line.replaceAll(_dataUriPattern, '<redacted-data-uri>');
    safe = safe.replaceAllMapped(
      _sensitiveLogPattern,
      (m) => '${m.group(0)!.split(':').first}:"<redacted>"',
    );
    safe = safe.replaceAll(_base64PayloadPattern, '<redacted-payload>');
    return safe;
  }

  Future<void> _waitForHealth(
    _ManagedOmniProcess process,
    DecisionCancellation cancellation,
  ) async {
    final deadline = DateTime.now().add(healthTimeout);
    final uri = Uri.parse('http://127.0.0.1:${process.port}/health');
    while (true) {
      if (cancellation.isCancelled || process.stopping || _shuttingDown) {
        throw const OmniEngineException('Omni 实例启动已取消');
      }
      if (process.exited?.isCompleted == true) {
        throw OmniEngineException(process.error ?? 'llama-omni-server 启动时意外退出');
      }
      if (DateTime.now().isAfter(deadline)) {
        throw const OmniEngineException('等待 Omni /health 就绪超时');
      }
      try {
        final response = await _httpRequest(
          'GET',
          uri,
          cancellation: cancellation,
          timeout: const Duration(seconds: 3),
        );
        if (response.statusCode == 200) {
          final decoded = jsonDecode(response.body);
          if (decoded is Map &&
              decoded['engine'] == 'comni' &&
              decoded['status'] == 'ok') {
            return;
          }
        }
      } catch (_) {
        if (cancellation.isCancelled || process.stopping) {
          throw const OmniEngineException('Omni 实例启动已取消');
        }
      }
      await Future<void>.delayed(healthPollInterval);
    }
  }

  Future<void> _runOmniInit(
    _ManagedOmniProcess process,
    DecisionCancellation cancellation,
  ) async {
    final uri = Uri.parse('http://127.0.0.1:${process.port}/v1/stream/omni_init');
    final payload = jsonEncode(
      process.options.toInitPayload(outputDirectory: process.outputCanonical!),
    );
    final OmniHttpResponse response;
    try {
      response = await _httpRequest(
        'POST',
        uri,
        body: payload,
        cancellation: cancellation,
        timeout: initTimeout,
      );
    } catch (error) {
      if (cancellation.isCancelled || process.stopping || _shuttingDown) {
        throw const OmniEngineException('Omni 初始化已取消');
      }
      throw OmniEngineException('Omni 初始化请求失败：$error');
    }
    if (response.statusCode != 200) {
      throw OmniEngineException(
        'Omni 初始化失败（HTTP ${response.statusCode}）',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException {
      throw const OmniEngineException('Omni 初始化返回无效 JSON');
    }
    if (decoded is! Map || decoded['success'] != true) {
      final message = decoded is Map ? decoded['error'] : null;
      throw OmniEngineException(
        message is String && message.isNotEmpty
            ? 'Omni 初始化未成功：$message'
            : 'Omni 初始化未返回 success=true',
      );
    }
  }

  Future<OmniHttpResponse> _httpRequest(
    String method,
    Uri uri, {
    String? body,
    required DecisionCancellation cancellation,
    required Duration timeout,
  }) async {
    if (cancellation.isCancelled) {
      throw const HttpException('请求已取消');
    }
    final client = httpClientFactory?.call() ??
        (HttpClient()..connectionTimeout = const Duration(seconds: 2));
    // ignore: close_sinks -- closed via request.close() or activeRequest?.abort()
    HttpClientRequest? activeRequest;
    final unlink = cancellation.listen(() {
      activeRequest?.abort(const HttpException('请求已取消'));
      client.close(force: true);
    });
    try {
      return await (() async {
        final request = activeRequest = await (method == 'POST'
            ? client.postUrl(uri)
            : client.getUrl(uri));
        if (cancellation.isCancelled) {
          request.abort(const HttpException('请求已取消'));
          throw const HttpException('请求已取消');
        }
        if (body != null) {
          request.headers.contentType = ContentType.json;
          request.write(body);
        }
        final response = await request.close();
        final text = await response.transform(utf8.decoder).join();
        return (statusCode: response.statusCode, body: text);
      })().timeout(timeout);
    } finally {
      unlink();
      client.close(force: true);
    }
  }

  @override
  Future<RuntimeTelemetry> readTelemetry(
    String instanceId, {
    required DecisionCancellation cancellation,
  }) async {
    final process = _processes[instanceId];
    if (process == null) {
      throw const OmniEngineException('Omni 实例不存在');
    }
    OmniLiveStatus? live;
    String? liveError;
    try {
      final liveResult = await _httpRequest(
        'GET',
        Uri.parse('http://127.0.0.1:${process.port}/live'),
        cancellation: cancellation,
        timeout: const Duration(seconds: 3),
      );
      if (liveResult.statusCode == 200 || liveResult.statusCode == 503) {
        live = OmniLiveStatus.parse(
          liveResult.body,
          httpStatus: liveResult.statusCode,
        );
      } else {
        liveError = 'Omni /live HTTP ${liveResult.statusCode}';
      }
    } catch (error) {
      liveError = '$error';
    }

    // Read per-frame metrics independently of /live.
    List<OmniFrameMetric> frames = const [];
    String? metricsDir;
    String? metricsError;
    var idleCleared = false;
    final child = process.child;
    if (live?.sessions == 0) {
      if (process.cachedFrames.isNotEmpty || process.sessionClosedAt != null) {
        idleCleared = true;
      }
      if (process.cachedMetricsDir case final dir?) {
        process.staleMetricsDirs.add(dir);
      }
      process.cachedFrames = const [];
      process.cachedMetricsDir = null;
      if (process.session?.relayConnected != true) {
        process.session = null;
      }
    } else if (child != null) {
      final read = await metricsReader.readLatest(
        privateTmpDir: process.privateTmpDir,
        pid: child.pid,
      );
      metricsError = read.error;
      final isStaleClosedDir =
          read.sessionDirName != null &&
          process.staleMetricsDirs.contains(read.sessionDirName) &&
          process.sessionClosedAt != null;
      if (isStaleClosedDir) {
        frames = const [];
        metricsDir = null;
        idleCleared = true;
      } else {
        metricsDir = read.sessionDirName;
        if (read.frames.isNotEmpty) {
          if (read.sessionDirName != null) {
            process.staleMetricsDirs.remove(read.sessionDirName);
          }
          frames = read.frames;
          process.cachedFrames = frames;
          process.cachedMetricsDir = metricsDir;
        } else if (read.error == null && live?.sessions != 0) {
          frames = process.cachedFrames;
          metricsDir ??= process.cachedMetricsDir;
        }
      }
    }

    return RuntimeTelemetry(
      omni: OmniTelemetry(
        launchOptions: process.options,
        live: live,
        liveError: liveError,
        frames: frames,
        metricsError: metricsError,
        metricsSessionDir: metricsDir,
        idleCleared: idleCleared,
        session: process.session,
        assets: process.assets,
        port: process.port,
        relayUri: process.relayUri,
      ),
      notice: 'Omni 不提供 /slots、/metrics 或 OpenAI 文本端点；不估算吞吐速度。',
    );
  }

  @override
  Future<void> stop(String instanceId) async {
    final process = _processes[instanceId];
    if (process == null) return;
    await _stopProcess(process, markFailed: false);
    _processes.remove(instanceId);
    _publish();
  }

  Future<void> _stopProcess(
    _ManagedOmniProcess process, {
    required bool markFailed,
  }) {
    final existing = process.stopFuture;
    if (existing != null) return existing;
    process.stopping = true;
    process.memoryGuard?.close();
    process.startupCancellation?.cancel();
    if (process.status != RuntimeInstanceStatus.failed &&
        process.status != RuntimeInstanceStatus.stopped) {
      process.status = RuntimeInstanceStatus.stopping;
      _publish();
    }
    final future = () async {
      final relay = process.relay;
      process.relay = null;
      process.relayUri = null;
      if (relay != null) {
        try {
          await relay.close();
        } catch (_) {
          // Continue cleaning up the engine process even if relay close throws.
        }
      }
      final child = process.child;
      final exited = process.exited;
      if (child != null && exited != null && !exited.isCompleted) {
        child.kill(ProcessSignal.sigterm);
        try {
          await exited.future.timeout(stopGracePeriod);
        } on TimeoutException {
          child.kill(ProcessSignal.sigkill);
          await exited.future.timeout(
            const Duration(seconds: 5),
            onTimeout: () {},
          );
        }
      }
      process.portReservation.release();
      await _safeDeleteDir(process.privateTmpDir, expectedCanonical: process.tmpCanonical);
      await _safeDeleteDir(process.outputDir, expectedCanonical: process.outputCanonical);
      process.status = markFailed
          ? RuntimeInstanceStatus.failed
          : RuntimeInstanceStatus.stopped;
      process.startupProgress = null;
      _publish();
    }();
    process.stopFuture = future;
    return future;
  }

  Future<void> _safeDeleteDir(
    Directory dir, {
    String? expectedCanonical,
  }) async {
    try {
      if (await FileSystemEntity.type(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return;
      }
      if (expectedCanonical != null) {
        final actual = await dir.resolveSymbolicLinks();
        if (actual != expectedCanonical) return;
      }
      await dir.delete(recursive: true);
    } on PathNotFoundException {
      // Already removed.
    } on FileSystemException {
      // Best-effort cleanup of app-owned temp dir.
    }
  }

  @override
  Future<void> stopManaged() async {
    for (final process in _processes.values.toList()) {
      await _stopProcess(process, markFailed: false);
      _processes.remove(process.id);
    }
    _publish();
  }

  @override
  Future<void> shutdown() async {
    _shuttingDown = true;
    _closed = true;
    await stopManaged();
    await _logs.close();
    await _changes.close();
  }

  void close() {
    unawaited(shutdown());
  }

  @override
  Future<TextResult> generateText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) => Future.error(
    UnsupportedError('llama.cpp-omni 不支持普通 OpenAI 文本端点，请使用 WS /backend'),
  );

  @override
  Stream<TextStreamEvent> streamText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) => Stream.error(
    UnsupportedError('llama.cpp-omni 不支持普通 OpenAI 文本端点，请使用 WS /backend'),
  );

  String _newInstanceId() =>
      'omni-${List.generate(8, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
}
