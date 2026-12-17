import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'council.dart';
import 'decision_protocol.dart';
import '../engines/decision_runtime.dart';
import '../engines/engine_catalog.dart';
import '../engines/engine_launch_configuration.dart';
import '../engines/engine_runtime.dart';
import '../engines/llama_engine.dart';
import 'jev_debug.dart';
import '../storage/model_library.dart';
import 'public_model_names.dart';
import '../engines/launch_instances.dart';
import 'model_scenarios.dart';
import 'model_routers.dart';

enum JevModelSource { council, native }

class JevRequestException extends DecisionProtocolException {
  const JevRequestException(
    this.statusCode,
    this.code,
    super.message, {
    this.debug,
  });
  final int statusCode;
  final String code;
  final Map<String, Object?>? debug;
  Map<String, Object> toJson() => {
    'error': {'code': code, 'message': message},
    'debug': ?debug,
  };
}

/// Stable identity of a local model/engine combination, never a runtime alias.
class JevModelBinding {
  const JevModelBinding({
    required this.artifactId,
    required this.engineId,
    this.instanceId,
  });
  final String artifactId;
  final String engineId;
  final String? instanceId;
  String get id =>
      instanceId == null ? '$engineId/$artifactId' : 'instance:$instanceId';
  Map<String, Object> toJson() => {
    'artifact_id': artifactId,
    'engine_id': engineId,
    'instance_id': ?instanceId,
  };
}

class JevModelDefinition {
  JevModelDefinition.council({
    required this.name,
    String? id,
    required List<JevModelBinding> seats,
    required this.timeout,
  }) : id = id ?? _newIdentity(),
       source = JevModelSource.council,
       bindings = List.unmodifiable(seats) {
    _validate();
  }
  JevModelDefinition.native({
    required this.name,
    required JevModelBinding binding,
    this.timeout = const Duration(seconds: 60),
  }) : id = binding.id,
       source = JevModelSource.native,
       bindings = List.unmodifiable([binding]) {
    _validate();
  }
  final String name;
  final String id;
  final JevModelSource source;
  final List<JevModelBinding> bindings;
  final Duration timeout;
  void _validate() {
    if (id.trim().isEmpty) throw const DecisionProtocolException('委员会身份不能为空');
    if (name.trim().isEmpty || name != name.trim()) {
      throw const DecisionProtocolException('调用名必须是非空且无首尾空白的名称');
    }
    if (bindings.isEmpty ||
        bindings.map((b) => b.id).toSet().length != bindings.length) {
      throw const DecisionProtocolException('需要至少一个席位，且同一模型与引擎不能重复占席');
    }
    if (timeout <= Duration.zero) {
      throw const DecisionProtocolException('整轮超时预算必须大于零');
    }
  }

  Map<String, Object> toJson() => {
    'name': name,
    if (source == JevModelSource.council) 'id': id,
    'source': source.name,
    'bindings': [for (final b in bindings) b.toJson()],
    'timeout_us': timeout.inMicroseconds,
  };

  static String _newIdentity() {
    final random = Random.secure();
    return 'council-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
  }
}

class JevModelAvailability {
  const JevModelAvailability(
    this.definition,
    this.reason, {
    required this.available,
    this.missingReason,
  });
  final JevModelDefinition definition;
  final String? reason;
  final bool available;
  final String? missingReason;
  Map<String, Object> toJson() => {
    'id': definition.name,
    'source': definition.source.name,
  };
}

/// Filesystem boundary for reading and atomically replacing the registry.
abstract interface class JevRegistryIO {
  Future<String?> read(File file);
  Future<void> write(File file, String contents);
}

class NativeJevRegistryIO implements JevRegistryIO {
  @override
  Future<String?> read(File file) async =>
      await file.exists() ? await file.readAsString() : null;

  @override
  Future<void> write(File file, String contents) async {
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(contents, flush: true);
    await temporary.rename(file.path);
  }
}

/// Holds configuration identity only; inference and cancellation stay public.
class JevEvaluationLock {
  JevEvaluationLock._({
    required this.identity,
    required this._isCurrent,
    required this._release,
  });

  final Map<String, Object?> identity;
  final bool Function() _isCurrent;
  final void Function() _release;
  bool _released = false;

  bool get isCurrent => !_released && _isCurrent();

  void release() {
    if (_released) return;
    _released = true;
    _release();
  }
}

/// One named-model registry for desktop, HTTP and MCP on the same running graph.
class JevModels {
  JevModels({
    required this.controller,
    this.registryFile,
    this.publicNames,
    this.instances,
    this.modelRouters,
    JevRegistryIO? registryIO,
  }) : registryIO = registryIO ?? NativeJevRegistryIO() {
    _subscription = controller.catalog.changes.listen((_) => _publish());
    _instanceSubscription = instances?.changes.listen((_) => _publish());
    _scenarioSubscription = controller.scenarios.changes.listen(
      (_) => _publish(),
    );
    _routerSubscription = modelRouters?.changes.listen((_) => _publish());
  }
  final CouncilController controller;
  final File? registryFile;
  final PublicModelNames? publicNames;
  final LaunchInstances? instances;
  final ModelRouters? modelRouters;
  final JevRegistryIO registryIO;
  final _changes = StreamController<void>.broadcast();
  late final StreamSubscription<EngineCatalogState> _subscription;
  StreamSubscription<void>? _instanceSubscription;
  StreamSubscription<void>? _scenarioSubscription;
  StreamSubscription<void>? _routerSubscription;
  List<JevModelDefinition> _definitions = const [];
  bool _loaded = false;
  Future<void>? _loading;
  Future<void> _operations = Future.value();
  bool _sealed = false;
  ({Object error, StackTrace stack})? _storageFailure;
  Future<void>? _shutdown;
  Future<void>? _close;
  final Map<String, JevEvaluationLock> _evaluationLocks = {};
  Stream<void> get changes => _changes.stream;
  List<JevModelDefinition> get definitions => _definitions;
  Iterable<JevModelDefinition> get allDefinitions sync* {
    yield* _definitions;
    yield* _instanceModels;
    yield* _scenarioModels;
    yield* _routerModels;
  }

  Iterable<JevModelDefinition> get _routerModels sync* {
    final routers = modelRouters?.entries;
    if (routers == null || routers.isEmpty) return;
    final byInstance = {
      for (final model in _instanceModels)
        model.bindings.single.instanceId: model,
    };
    for (final router in routers) {
      final model = byInstance[router.currentInstanceId];
      if (model != null) {
        yield JevModelDefinition.native(
          name: router.name,
          binding: model.bindings.single,
          timeout: model.timeout,
        );
      }
    }
  }

  JevModelDefinition? definitionFor(String name) =>
      allDefinitions.where((model) => model.name == name).firstOrNull;
  Iterable<JevModelDefinition> get _instanceModels sync* {
    for (final definition in instances?.definitions ?? <LaunchInstance>[]) {
      final actual = instances!
          .runsFor(definition.id)
          .where(
            (run) =>
                run.hasLiveProcess &&
                run.capabilities.contains(RuntimeCapability.choiceProbability),
          )
          .firstOrNull;
      final running = actual != null;
      final engine =
          (running ? instances!.runningOrigin(definition.id) : null) ??
          controller.catalog.state.entries
              .where(
                (e) =>
                    e.id == definition.engineId &&
                    (e.family == EngineFamily.llamaCpp ||
                        e.family == EngineFamily.splash),
              )
              .firstOrNull;
      if (engine != null &&
          (engine.family == EngineFamily.llamaCpp ||
              engine.family == EngineFamily.splash) &&
          (running ||
              (engine.family == EngineFamily.splash
                  ? engine.splashInstallation?.supportsSystemone == true
                  : controller.catalog
                        .providerFor(engine.id)
                        .supportsSystemone))) {
        yield JevModelDefinition.native(
          name: definition.publicName,
          timeout: Duration(seconds: definition.jevRequestTimeoutSeconds),
          binding: JevModelBinding(
            artifactId: actual?.artifactId ?? definition.artifactId,
            engineId: engine.id,
            instanceId: definition.id,
          ),
        );
      }
    }
  }

  Iterable<JevModelDefinition> get _scenarioModels sync* {
    for (final scenario in controller.scenarios.entries) {
      if (!scenario.enabled || scenario.modelName.isEmpty) continue;
      if (scenario.councilId != null) {
        final council = _definitions
            .where(
              (model) =>
                  model.source == JevModelSource.council &&
                  model.id == scenario.councilId,
            )
            .firstOrNull;
        if (council != null) {
          yield JevModelDefinition.council(
            id: council.id,
            name: scenario.modelName,
            seats: council.bindings,
            timeout: council.timeout,
          );
        }
        continue;
      }
      final source = _instanceModels
          .where(
            (model) => model.bindings.single.instanceId == scenario.instanceId,
          )
          .firstOrNull;
      if (source != null) {
        yield JevModelDefinition.native(
          name: scenario.modelName,
          binding: source.bindings.single,
          timeout: source.timeout,
        );
      }
    }
  }

  bool isEvaluationLocked(String name) {
    if (_evaluationLocks.containsKey(name)) return true;
    final stored = _definitions
        .where(
          (model) =>
              model.name == name && model.source == JevModelSource.council,
        )
        .firstOrNull;
    if (stored == null) return false;
    for (final lockedName in _evaluationLocks.keys) {
      final selected = definitionFor(lockedName);
      if (selected != null &&
          selected.source == JevModelSource.council &&
          selected.id == stored.id) {
        return true;
      }
    }
    return false;
  }

  Future<JevEvaluationLock> lockForEvaluation(String name) async {
    if (controller.scenarios.isSaving) {
      throw const DecisionProtocolException('场景配置正在保存，请稍后开始评测');
    }
    late JevEvaluationLock selection;
    await _serial(() async {
      await _restore();
      if (controller.scenarios.isSaving) {
        throw const DecisionProtocolException('场景配置正在保存，请稍后开始评测');
      }
      if (isEvaluationLocked(name)) {
        throw const DecisionProtocolException('模型正在参与评测');
      }
      final snapshot = _evaluationIdentity(name);
      if (snapshot == null) {
        throw const DecisionProtocolException('模型未就绪，不能开始评测');
      }
      final signature = jsonEncode(snapshot);
      selection = JevEvaluationLock._(
        identity: sealDebugJson(snapshot, projection: JevDebugProjection.debug),
        isCurrent: () => jsonEncode(_evaluationIdentity(name)) == signature,
        release: () {
          if (identical(_evaluationLocks[name], selection)) {
            _evaluationLocks.remove(name);
            _publish();
          }
        },
      );
      _evaluationLocks[name] = selection;
      _publish();
    });
    return selection;
  }

  Map<String, Object?>? _evaluationIdentity(String name) {
    final definition = definitionFor(name);
    if (definition == null || !_availability(definition).available) return null;
    return {
      'model': definition.name,
      'source': definition.source.name,
      'configuration': definition.toJson(),
      'bindings': [
        for (final binding in definition.bindings) _evaluationBinding(binding),
      ],
    };
  }

  Map<String, Object?> _evaluationBinding(JevModelBinding binding) {
    CouncilSeat? seat;
    try {
      seat = _resolve(binding);
    } on JevRequestException {
      // A partially ready council is publicly callable. This is availability
      // at selection time, never a claim about which seats answered a request.
    }
    final instance = seat?.instance;
    final asset =
        instance?.asset ??
        controller.catalog.library.state.artifacts
            .where((a) => a.id == binding.artifactId)
            .firstOrNull;
    final engine =
        seat?.engine ??
        controller.catalog.state.entries
            .where((e) => e.id == binding.engineId)
            .firstOrNull;
    final command = instance?.launchCommand;
    final runtimeInstance = seat == null
        ? null
        : controller.catalog
              .runtimeFor(seat.engine.id)
              .runtimeInstances
              .where((run) => run.id == instance?.id)
              .singleOrNull;
    final arguments = command?.arguments;
    return {
      'binding': binding.toJson(),
      'available_at_selection': instance != null,
      'asset': asset == null
          ? null
          : {
              'id': asset.id,
              'name': asset.name,
              'architecture': asset.architecture,
              'format': asset.format,
              'quantization': asset.quantization,
              'repository': asset.repoId,
              'revision': asset.revision,
              'source_verified': asset.sourceVerified,
              'files': [
                for (final file in asset.files)
                  {
                    'path': file.path,
                    'bytes': file.sizeBytes,
                    'sha256': file.sha256,
                  },
              ],
            },
      'engine': engine == null
          ? null
          : {
              'id': engine.id,
              'name': engine.name,
              'source': engine.source.name,
              'version': engine.version,
              'path': engine.path,
              'sha256': instance?.binarySha256 ?? engine.sha256,
            },
      'instance': instance == null
          ? null
          : {
              'id': instance.id,
              'generation': instance.generation,
              if (runtimeInstance?.launchInstanceId != null) ...{
                'launch_instance_id': runtimeInstance!.launchInstanceId,
                'launch_revision': runtimeInstance.launchRevision,
              },
              'endpoint': instance.endpoint.toString(),
              'native_alias': instance.nativeAlias,
              'decision_source': instance.decisionSourceIdentity,
            },
      'launch_configuration': command == null
          ? null
          : {
              'executable': command.executable,
              'arguments': arguments,
              // Seed known credentials before projecting argument copies.
              if (arguments != null)
                for (var i = 0; i + 1 < arguments.length; i++)
                  if (arguments[i] == '--api-key') 'api_key': arguments[i + 1],
            },
    };
  }

  List<JevModelBinding> get availableBindings => instances != null
      ? List.unmodifiable([
          for (final definition in instances!.definitions)
            JevModelBinding(
              artifactId: definition.artifactId,
              engineId: definition.engineId,
              instanceId: definition.id,
            ),
        ])
      : List.unmodifiable([
          for (final engine in controller.catalog.state.entries)
            if (engine.family == EngineFamily.llamaCpp)
              for (final asset in controller.catalog.library.state.artifacts)
                if ((asset.hasStartluxReadout &&
                        controller.catalog.providerFor(engine.id).sourceBuild ==
                            null) ||
                    (controller.catalog
                            .providerFor(engine.id)
                            .declaresSystemone &&
                        asset.format == 'GGUF' &&
                        [
                          AssetKind.chat,
                          AssetKind.decision,
                        ].contains(asset.kind)) ||
                    (asset.kind == AssetKind.decision &&
                        controller.catalog
                            .providerFor(engine.id)
                            .supportsSystemone))
                  JevModelBinding(artifactId: asset.id, engineId: engine.id),
        ]);

  String bindingLabel(JevModelBinding binding) {
    if (binding.instanceId != null) {
      final definition = instances?.find(binding.instanceId!);
      if (definition != null) {
        final engine = controller.catalog.state.entries
            .where((entry) => entry.id == definition.engineId)
            .firstOrNull;
        final asset = controller.catalog.library.state.artifacts
            .where((asset) => asset.id == definition.artifactId)
            .firstOrNull;
        return '${definition.name} · ${asset?.name ?? '模型缺失'} · ${engine?.name ?? '引擎缺失'}';
      }
    }
    final asset = controller.catalog.library.state.artifacts
        .where((a) => a.id == binding.artifactId)
        .firstOrNull;
    final engine = controller.catalog.state.entries
        .where((e) => e.id == binding.engineId)
        .firstOrNull;
    return '${asset?.name ?? binding.artifactId} · ${engine?.name ?? binding.engineId}';
  }

  List<JevModelAvailability> get configuredModels => List.unmodifiable([
    for (final definition in _definitions) _availability(definition),
  ]);
  List<JevModelAvailability> get callableModels => List.unmodifiable(
    allDefinitions.map(_availability).where((model) => model.available),
  );

  List<JevModelAvailability> get discoverableScenarios => [
    for (final scenario in controller.scenarios.entries)
      if (scenario.enabled && scenario.modelName.isNotEmpty)
        for (final model in callableModels)
          if (model.definition.name == scenario.modelName) model,
  ];

  List<JevModelAvailability> get discoverableModels => [
    ...discoverableScenarios,
    ..._routerModels.map(_availability).where((model) => model.available),
  ];

  String get scenarioInstructions => [
    '默认发现返回已启用且可用的场景和具备决策能力的模型路由。',
    '场景文字由用户定义，不用于能力判断。已知有效模型名字可以直接调用。',
    for (final scenario in controller.scenarios.entries)
      '${scenario.displayName}：model=${scenario.modelName.isEmpty ? '未配置' : scenario.modelName}；'
          '${scenario.enabled ? '启用' : '关闭'}；上下文='
          '${scenarioContextLength(scenario) ?? '未指定'}',
  ].join('\n');

  int? scenarioContextLength(ModelScenario scenario) {
    if (scenario.instanceId != null) {
      return instances?.contextLengthFor(scenario.instanceId!);
    }
    final council = _definitions
        .where(
          (model) =>
              model.source == JevModelSource.council &&
              model.id == scenario.councilId,
        )
        .firstOrNull;
    return council == null ? null : _configuredContext(council);
  }

  List<({String label, int? before, int? after})> previewContextChange(
    String instanceId,
    EngineLaunchConfiguration configuration, {
    int? Function()? resolvedContext,
  }) {
    final instance = instances?.find(instanceId);
    if (instance == null) return const [];
    final context = resolvedContext == null
        ? configuration.contextLength
        : resolvedContext();
    final councils = _definitions.where(
      (model) =>
          model.source == JevModelSource.council &&
          model.bindings.any((binding) => binding.instanceId == instanceId),
    );
    return [
      (
        label: '实例 ${instance.name}',
        before: instances!.contextLengthFor(instanceId),
        after: context,
      ),
      for (final council in councils)
        (
          label: '委员会 ${council.name}',
          before: _configuredContext(council),
          after: _configuredContext(
            council,
            editedInstanceId: instanceId,
            context: context,
          ),
        ),
      for (final scenario in controller.scenarios.entries)
        if (scenario.instanceId == instanceId ||
            councils.any((model) => model.id == scenario.councilId))
          (
            label: '场景 ${scenario.displayName}（${scenario.modelName}）',
            before: scenarioContextLength(scenario),
            after: scenario.instanceId == instanceId
                ? context
                : _configuredContext(
                    councils.singleWhere(
                      (model) => model.id == scenario.councilId,
                    ),
                    editedInstanceId: instanceId,
                    context: context,
                  ),
          ),
    ];
  }

  int? _configuredContext(
    JevModelDefinition definition, {
    String? editedInstanceId,
    int? context,
  }) {
    if (instances == null) return null;
    final contexts = [
      for (final binding in definition.bindings)
        binding.instanceId != null && binding.instanceId == editedInstanceId
            ? context
            : binding.instanceId == null
            ? null
            : instances!.contextLengthFor(binding.instanceId!),
    ];
    if (contexts.isEmpty || contexts.any((value) => value == null)) return null;
    return contexts.whereType<int>().reduce(min);
  }

  /// Current, identity-bound capacity of callable decision routes. Virtual
  /// councils share their seats' processes; their capacities are never added.
  List<Map<String, Object?>> capacityModels() {
    final models = <Map<String, Object?>>[];
    for (final availability in callableModels) {
      final definition = availability.definition;
      final configuredContext = _configuredContext(definition);
      if (instances != null && configuredContext == null) continue;
      final capacities = <RuntimeCapacity>[];
      for (final binding in definition.bindings) {
        try {
          final seat = _resolve(binding);
          final capacity = seat.instance.capacity;
          final concurrency = seat.instance.maxDecisionConcurrentRequests;
          if (capacity == null || concurrency == null) {
            capacities.clear();
            break;
          }
          capacities.add(
            RuntimeCapacity(
              contextPerSlot: capacity.contextPerSlot,
              slotCount: concurrency,
            ),
          );
        } on JevRequestException {
          // Public councils can consult their currently ready subset.
        }
      }
      if (capacities.isEmpty) continue;
      final context =
          configuredContext ??
          capacities
              .map((c) => c.contextPerSlot)
              .reduce((a, b) => a < b ? a : b);
      final concurrency = capacities
          .map((c) => c.slotCount)
          .reduce((a, b) => a < b ? a : b);
      models.add({
        'key': definition.name,
        'type': 'decision',
        'source': 'ghost-model-deck',
        'virtual': definition.source == JevModelSource.council,
        'loaded_instances': [
          {
            'id': definition.name,
            'config': {
              'context_length': context,
              'max_concurrent_requests': concurrency,
            },
          },
        ],
      });
    }
    return models;
  }

  String? bindingReason(JevModelBinding binding) {
    try {
      _resolve(binding);
      return null;
    } on JevRequestException catch (error) {
      return error.message;
    }
  }

  String? bindingMissingReason(JevModelBinding binding) {
    if (binding.instanceId == null || instances == null) return null;
    final definition = instances!.find(binding.instanceId!);
    if (definition == null) return '实例配置已删除';
    return instances!.missingReason(definition);
  }

  JevModelAvailability _availability(JevModelDefinition definition) {
    final reasons = <String>[];
    final missing = <String>[];
    var ready = 0;
    for (final binding in definition.bindings) {
      final resourceError = bindingMissingReason(binding);
      if (resourceError != null) {
        missing.add('${bindingLabel(binding)}：$resourceError');
      }
      final reason = bindingReason(binding);
      if (reason == null) {
        ready++;
      } else {
        reasons.add('${bindingLabel(binding)}：$reason');
      }
    }
    return JevModelAvailability(
      definition,
      reasons.isEmpty ? null : reasons.join('；'),
      available: ready > 0,
      missingReason: missing.isEmpty ? null : missing.join('；'),
    );
  }

  CouncilSeat _resolve(JevModelBinding binding) {
    if (binding.instanceId != null && instances != null) {
      final definition = instances!.find(binding.instanceId!);
      if (definition == null) {
        throw const JevRequestException(503, 'model_not_ready', '实例配置已删除');
      }
      if (instances!.isStarting(binding.instanceId!)) {
        throw const JevRequestException(503, 'model_not_ready', '实例正在启动');
      }
      final found = <CouncilSeat>[];
      for (final runtime
          in controller.catalog.runtimes.whereType<DecisionRuntime>()) {
        for (final run in runtime.runtimeInstances.where(
          (run) =>
              run.launchInstanceId == definition.id &&
              run.status == RuntimeInstanceStatus.ready &&
              run.acceptingRequests &&
              run.hasLiveProcess &&
              run.capabilities.contains(RuntimeCapability.choiceProbability),
        )) {
          final origin = instances!.runningOrigin(definition.id);
          final observation = runtime.decisionInstances
              .where(
                (instance) => instance.id == run.id && instance.decisionReady,
              )
              .singleOrNull;
          if (origin != null && observation != null) {
            found.add(CouncilSeat(engine: origin, instance: observation));
          }
        }
      }
      if (found.length == 1) return found.single;
      throw JevRequestException(
        found.isEmpty ? 503 : 409,
        found.isEmpty ? 'model_not_ready' : 'route_conflict',
        found.isEmpty ? '所选实例没有就绪的原生决策运行；不会自动启动成员' : '所选实例存在多个运行资源',
      );
    }
    final ready = controller.availableSeats
        .where(
          (seat) =>
              seat.engine.id == binding.engineId &&
              seat.instance.asset.id == binding.artifactId,
        )
        .toList();
    if (ready.isEmpty) {
      throw const JevRequestException(
        503,
        'model_not_ready',
        '没有就绪的 JEV 实例；配置不会自动加载模型',
      );
    }
    if (ready.length != 1) {
      throw const JevRequestException(
        409,
        'route_conflict',
        '绑定歧义：存在多个就绪 JEV 实例',
      );
    }
    return ready.single;
  }

  Future<void> load() {
    if (_sealed || controller.isShuttingDown) {
      return Future.error(StateError('应用正在退出'));
    }
    return _restore();
  }

  Future<void> _restore() {
    if (_loaded) return Future.value();
    return _loading ??= _load()
        .then<void>(
          (_) {
            _storageFailure = null;
          },
          onError: (Object error, StackTrace stack) {
            _storageFailure = (error: error, stack: stack);
            Error.throwWithStackTrace(error, stack);
          },
        )
        .whenComplete(() => _loading = null);
  }

  Future<void> _load() async {
    await instances?.load();
    await controller.scenarios.load();
    final file = registryFile;
    final contents = file == null ? null : await registryIO.read(file);
    if (contents == null) {
      _loaded = true;
      return;
    }
    try {
      final value = jsonDecode(contents);
      if (value is! Map || value['schema'] != 1 || value['models'] is! List) {
        throw const FormatException('登记格式无效');
      }
      final models = <JevModelDefinition>[];
      for (final entry in value['models'] as List) {
        if (entry is! Map ||
            entry['name'] is! String ||
            entry['bindings'] is! List ||
            entry['timeout_us'] is! int) {
          throw const FormatException('配置格式无效');
        }
        final bindings = <JevModelBinding>[];
        for (final binding in entry['bindings'] as List) {
          if (binding is! Map ||
              binding['artifact_id'] is! String ||
              binding['engine_id'] is! String ||
              (instances != null &&
                  (binding['instance_id'] is! String ||
                      (binding['instance_id'] as String).isEmpty))) {
            throw const FormatException('绑定格式无效');
          }
          bindings.add(
            JevModelBinding(
              artifactId: binding['artifact_id'] as String,
              engineId: binding['engine_id'] as String,
              instanceId: binding['instance_id'] as String?,
            ),
          );
        }
        models.add(switch (entry['source']) {
          'council' => JevModelDefinition.council(
            name: entry['name'] as String,
            id: entry['id'] == null
                ? 'legacy:${entry['name']}'
                : entry['id'] is String
                ? entry['id'] as String
                : throw const FormatException('委员会身份格式无效'),
            seats: bindings,
            timeout: Duration(microseconds: entry['timeout_us'] as int),
          ),
          'native'
              when instances == null &&
                  bindings.length == 1 &&
                  entry['timeout_us'] > 0 =>
            JevModelDefinition.native(
              name: entry['name'] as String,
              binding: bindings.single,
              timeout: Duration(microseconds: entry['timeout_us'] as int),
            ),
          _ => throw const FormatException('模型来源无效'),
        });
      }
      if (models.map((m) => m.name).toSet().length != models.length) {
        throw const FormatException('调用名重复');
      }
      final councilIds = models
          .where((model) => model.source == JevModelSource.council)
          .map((model) => model.id)
          .toList();
      if (councilIds.toSet().length != councilIds.length) {
        throw const FormatException('委员会身份重复');
      }
      publicNames?.claimAll({
        for (final model in models) 'jev:${model.name}': model.name,
      });
      _definitions = List.unmodifiable(models);
      _loaded = true;
      _publish();
    } on FormatException catch (error) {
      throw DecisionProtocolException('JEV 模型登记文件无效：${error.message}');
    }
  }

  Future<Map<String, Object?>> decide(
    String name,
    DecisionBatchRequest request, {
    DecisionCancellation? cancellation,
    bool debug = false,
  }) async {
    await load();
    await modelRouters?.load().catchError((Object _) {});
    if (controller.isShuttingDown) {
      throw const JevRequestException(503, 'service_stopping', '应用正在退出');
    }
    final definition = definitionFor(name);
    if (definition == null) {
      if (modelRouters?.find(name) != null) {
        throw const JevRequestException(
          503,
          'model_not_ready',
          '所选实例没有就绪的决策能力',
        );
      }
      throw const JevRequestException(404, 'model_not_found', '调用模型名不存在');
    }
    if (definition.source == JevModelSource.council) {
      final watch = Stopwatch()..start();
      final traces = <String, DecisionIOTrace>{};
      final seats = <CouncilSeat>[];
      final selectedMembers = <String, CouncilSeat>{};
      final memberErrors = <String, String>{};
      final unavailable = <Map<String, Object>>[];
      for (final binding in definition.bindings) {
        try {
          final seat = _resolve(binding);
          seats.add(seat);
          selectedMembers[binding.id] = seat;
          if (debug) traces[seat.id] = DecisionIOTrace();
        } on JevRequestException catch (error) {
          memberErrors[binding.id] = error.message;
          if (debug) {
            unavailable.add({
              'binding': binding.toJson(),
              'error': error.toJson()['error']!,
            });
          }
        }
      }
      CouncilBatchConsultation? receivedResult;
      Map<String, Object?>? snapshot(Map<String, Object?> converted) {
        if (!debug) return null;
        for (final trace in traces.values) {
          trace.seal();
        }
        return sealDebugJson(
          {
            'model': definition.name,
            'source': 'council',
            'configuration': definition.toJson(),
            'input': request.toSystemone(model: definition.name),
            'unavailable_seats': unavailable,
            'seats': [
              for (final binding in definition.bindings)
                _debugSeat(binding, receivedResult!, traces, unavailable),
            ],
            'valid_seats': [
              for (final opinion in receivedResult!.seats)
                if (opinion.status == CouncilSeatStatus.ok)
                  JevModelBinding(
                    artifactId: opinion.seat.instance.asset.id,
                    engineId: opinion.seat.engine.id,
                  ).id,
            ],
            'council': receivedResult.toJson(),
            'converted_result': converted,
            'elapsed_us': watch.elapsedMicroseconds,
          },
          projection: JevDebugProjection.debug,
          ioTraces: [
            for (final opinion in receivedResult.seats)
              if (traces[opinion.seat.id] case final trace?)
                (trace: trace, typedResponse: opinion.batchResult != null),
          ],
        );
      }

      try {
        receivedResult = await controller.consultBatch(
          request,
          timeout: definition.timeout,
          cancellation: cancellation,
          seats: seats,
          ioTraces: debug ? traces : null,
        );
        if (cancellation?.isCancelled == true) {
          throw const JevRequestException(409, 'cancelled', '本次决策已取消');
        }
        if (controller.isShuttingDown) {
          throw const JevRequestException(503, 'service_stopping', '应用正在退出');
        }
        if (receivedResult.status == CouncilStatus.failed) {
          if (receivedResult.seats.any(
            (s) => s.status == CouncilSeatStatus.timedOut,
          )) {
            throw const JevRequestException(
              504,
              'timed_out',
              '整轮咨询已截止，没有完整成功席位',
            );
          }
          throw const JevRequestException(
            502,
            'no_successful_seats',
            '没有完整成功席位',
          );
        }
        final converted = receivedResult.standardResult(definition.name);
        final members = <Map<String, Object?>>[];
        if (instances != null) {
          for (final binding in definition.bindings) {
            final seat = selectedMembers[binding.id];
            final opinion = receivedResult.seats
                .where((opinion) => opinion.seat.id == seat?.id)
                .firstOrNull;
            members.add({
              'instance_id': binding.instanceId,
              'status': switch (opinion?.status) {
                null || CouncilSeatStatus.notReady => 'not_ready',
                CouncilSeatStatus.timedOut => 'timed_out',
                CouncilSeatStatus.invalidResponse => 'invalid_response',
                final status => status.name,
              },
              if (opinion?.error != null || memberErrors[binding.id] != null)
                'error': opinion?.error ?? memberErrors[binding.id],
            });
          }
        }
        return {
          ...converted,
          if (instances != null)
            'council': {
              'status': members.every((member) => member['status'] == 'ok')
                  ? 'ok'
                  : 'partial',
              'members': members,
            },
          if (debug) 'debug': snapshot(converted),
        };
      } on JevRequestException catch (error) {
        throw JevRequestException(
          error.statusCode,
          error.code,
          error.message,
          debug: snapshot(error.toJson()),
        );
      }
    }
    final watch = Stopwatch()..start();
    final ioTrace = debug ? DecisionIOTrace() : null;
    CouncilSeat? seat;
    DecisionBatchResult? receivedResult;
    Map<String, Object?>? snapshot(
      Map<String, Object?> converted, {
      JevRequestException? error,
    }) {
      if (!debug) return null;
      ioTrace!.seal();
      return sealDebugJson(
        {
          'model': definition.name,
          'source': 'native',
          'configuration': definition.toJson(),
          'input': request.toSystemone(model: definition.name),
          'native': {
            'binding': definition.bindings.single.toJson(),
            'instance_id': seat?.instance.id,
            'generation': seat?.instance.generation,
            'status': error?.code ?? 'ok',
            'error': error?.toJson()['error'],
            ...ioTrace.toJson(),
            'result': receivedResult?.toJson(),
          },
          'converted_result': converted,
          'elapsed_us': watch.elapsedMicroseconds,
        },
        projection: JevDebugProjection.debug,
        ioTraces: [(trace: ioTrace, typedResponse: receivedResult != null)],
      );
    }

    JevRequestException finishError(JevRequestException error) {
      if (cancellation?.isCancelled == true) {
        error = const JevRequestException(409, 'cancelled', '本次决策已取消');
      } else if (controller.isShuttingDown) {
        error = const JevRequestException(503, 'service_stopping', '应用正在退出');
      }
      final evidence = snapshot(error.toJson(), error: error);
      final safeMessage = evidence == null
          ? error.message
          : ((evidence['converted_result'] as Map)['error'] as Map)['message']
                as String;
      return JevRequestException(
        error.statusCode,
        error.code,
        safeMessage,
        debug: evidence,
      );
    }

    final removeCancellation = debug
        ? cancellation?.listen(ioTrace!.seal)
        : null;
    try {
      seat = _resolve(definition.bindings.single);
      if (request.questions.values.any(
        (q) => !seat!.instance.decisionCapabilities.contains(switch (q.type) {
          DecisionPrimitive.choice => RuntimeCapability.choiceProbability,
          DecisionPrimitive.score => RuntimeCapability.scoreProbability,
          DecisionPrimitive.noul => RuntimeCapability.noulScalar,
        }),
      )) {
        throw const JevRequestException(
          409,
          'capability_mismatch',
          '所选原生实例没有本次请求需要的题型能力',
        );
      }
      receivedResult =
          await (controller.catalog.runtimeFor(
            seat.engine.id,
          ) as DecisionRuntime).decideBatch(
            seat.instance.id,
            request,
            timeout: definition.timeout,
            cancellation: cancellation,
            ioTrace: ioTrace,
          );
      // Deliver the engine's queued result notification before committing output.
      await Future<void>.value();
      if (cancellation?.isCancelled == true) {
        throw const JevRequestException(409, 'cancelled', '本次决策已取消');
      }
      if (controller.isShuttingDown) {
        throw const JevRequestException(503, 'service_stopping', '应用正在退出');
      }
      final converted = receivedResult.toJson(publicModel: definition.name);
      return {...converted, if (debug) 'debug': snapshot(converted)};
    } on JevRequestException catch (error) {
      throw finishError(error);
    } on DecisionCallFailure catch (error) {
      throw finishError(
        JevRequestException(
          switch (error.kind) {
            DecisionFailureKind.timedOut => 504,
            DecisionFailureKind.cancelled => 409,
            DecisionFailureKind.notReady => 503,
            _ => 502,
          },
          switch (error.kind) {
            DecisionFailureKind.timedOut => 'timed_out',
            DecisionFailureKind.cancelled => 'cancelled',
            DecisionFailureKind.notReady => 'model_not_ready',
            DecisionFailureKind.invalidResponse => 'invalid_response',
            _ => 'engine_error',
          },
          error.message,
        ),
      );
    } on LlamaEngineException catch (error) {
      throw finishError(
        JevRequestException(502, 'engine_error', error.message),
      );
    } on FormatException {
      throw finishError(
        const JevRequestException(502, 'invalid_response', '引擎响应不是有效 JSON'),
      );
    } finally {
      removeCancellation?.call();
      ioTrace?.seal();
    }
  }

  Map<String, Object?> _debugSeat(
    JevModelBinding binding,
    CouncilBatchConsultation result,
    Map<String, DecisionIOTrace> traces,
    List<Map<String, Object>> unavailable,
  ) {
    final opinion = result.seats
        .where(
          (s) =>
              s.seat.engine.id == binding.engineId &&
              s.seat.instance.asset.id == binding.artifactId &&
              (binding.instanceId == null ||
                  instances == null ||
                  instances!
                      .runsFor(binding.instanceId!)
                      .any((r) => r.id == s.seat.instance.id)),
        )
        .firstOrNull;
    if (opinion == null) {
      final matched = unavailable.where((s) {
        final b = s['binding'] as Map;
        return b['artifact_id'] == binding.artifactId &&
            b['engine_id'] == binding.engineId &&
            b['instance_id'] == binding.instanceId;
      }).firstOrNull;
      return {
        'binding': binding.toJson(),
        'instance_id': null,
        'generation': null,
        'status': 'not_ready',
        'error': matched?['error'],
        'dispatched': false,
        'request': null,
        'request_body': null,
        'raw_response': null,
        'http_status': null,
        'elapsed_us': 0,
        'result': null,
      };
    }
    return {
      'binding': binding.toJson(),
      'instance_id': opinion.seat.instance.id,
      'generation': opinion.seat.instance.generation,
      'status': opinion.toJson()['status'],
      'error': opinion.error,
      ...traces[opinion.seat.id]!.toJson(),
      'result': opinion.batchResult?.toJson(),
    };
  }

  Future<void> save(
    JevModelDefinition definition, {
    String? replacing,
  }) => _serial(() async {
    await _restore();
    if (instances != null && definition.source == JevModelSource.native) {
      throw const DecisionProtocolException('原生模型使用实例自身的调用名，请在实例管理中修改');
    }
    if (isEvaluationLocked(definition.name) ||
        replacing != null && isEvaluationLocked(replacing)) {
      throw const DecisionProtocolException('模型正在参与评测，配置与调用名已锁定');
    }
    if (replacing != null && !_definitions.any((m) => m.name == replacing)) {
      throw const DecisionProtocolException('待编辑的模型配置不存在');
    }
    if (definition.source == JevModelSource.council) {
      final previous = _definitions
          .where((model) => model.name == replacing)
          .firstOrNull;
      if (previous != null) {
        definition = JevModelDefinition.council(
          id: previous.id,
          name: definition.name,
          seats: definition.bindings,
          timeout: definition.timeout,
        );
      }
      if (_definitions.any(
        (model) => model.name != replacing && model.id == definition.id,
      )) {
        throw const DecisionProtocolException('委员会身份已存在');
      }
    }
    if (_definitions.any(
      (m) => m.name == definition.name && m.name != replacing,
    )) {
      throw DecisionProtocolException(
        '调用名已存在，委员会与原生模型必须使用唯一名称${publicNames == null ? '' : '；建议 ${publicNames!.suggest(definition.name)}'}',
      );
    }
    final registered = {
      ...availableBindings.map((binding) => binding.id),
      if (replacing != null)
        ..._definitions
            .singleWhere((model) => model.name == replacing)
            .bindings
            .map((binding) => binding.id),
    };
    if (definition.bindings.any((b) => !registered.contains(b.id))) {
      throw const DecisionProtocolException('席位必须绑定已登记的本机 JEV 模型与兼容引擎');
    }
    final owner = 'jev:${definition.name}';
    publicNames?.claim(owner, definition.name);
    try {
      await _store([
        for (final m in _definitions)
          if (m.name != replacing) m,
        definition,
      ]);
    } catch (_) {
      if (replacing != definition.name) {
        publicNames?.release(owner, definition.name);
      }
      rethrow;
    }
    if (replacing != null && replacing != definition.name) {
      publicNames?.release('jev:$replacing', replacing);
    }
  });

  Future<void> delete(String name) => _serial(() async {
    await _restore();
    if (isEvaluationLocked(name)) {
      throw const DecisionProtocolException('模型正在参与评测，配置与调用名已锁定');
    }
    if (!_definitions.any((m) => m.name == name)) {
      throw const DecisionProtocolException('模型配置不存在');
    }
    await _store([
      for (final m in _definitions)
        if (m.name != name) m,
    ]);
    publicNames?.release('jev:$name', name);
  });

  Future<void> _store(List<JevModelDefinition> models) async {
    final file = registryFile;
    if (file != null) {
      try {
        await registryIO.write(
          file,
          jsonEncode({
            'schema': 1,
            'models': [for (final m in models) m.toJson()],
          }),
        );
        _storageFailure = null;
      } catch (error, stack) {
        _storageFailure = (error: error, stack: stack);
        rethrow;
      }
    }
    _definitions = List.unmodifiable(models);
    _publish();
  }

  Future<void> _serial(Future<void> Function() action) {
    if (_sealed || controller.isShuttingDown) {
      return Future.error(StateError('应用正在退出'));
    }
    final future = _operations.then((_) => action());
    _operations = future.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return future;
  }

  void _publish() {
    if (!_changes.isClosed) _changes.add(null);
  }

  Future<void> shutdown() {
    _sealed = true;
    return _shutdown ??= _drain();
  }

  Future<void> _drain() async {
    await _operations;
    await _loading;
    final failure = _storageFailure;
    if (failure != null) {
      Error.throwWithStackTrace(failure.error, failure.stack);
    }
  }

  Future<void> close() => _close ??= _closeResources();

  Future<void> _closeResources() async {
    try {
      await shutdown();
    } finally {
      for (final definition in _definitions) {
        publicNames?.release('jev:${definition.name}', definition.name);
      }
      await _subscription.cancel();
      await _instanceSubscription?.cancel();
      await _scenarioSubscription?.cancel();
      await _routerSubscription?.cancel();
      await _changes.close();
    }
  }
}

/// Current typed input boundary shared by HTTP, MCP and the desktop form.
/// JSON task contents are retained in the immutable production request.
class JevModelRequest {
  const JevModelRequest(this.model, this.request, this.debug);
  final String model;
  final DecisionBatchRequest request;
  final bool debug;

  static JevModelRequest parse(Object? value) {
    if (value is! Map) throw const DecisionProtocolException('请求需要是 JSON 对象');
    final model = value['model'];
    if (model is! String || model.trim().isEmpty) {
      throw const DecisionProtocolException('model 需要是非空字符串');
    }
    _fields(value, const {
      'model',
      'state',
      'questions',
      'stream',
      'debug',
      'images',
    });
    if (value['state'] == null || value['questions'] is! Map) {
      throw const DecisionProtocolException(
        'state 需要是非 null JSON，questions 需要是对象',
      );
    }
    if (value.containsKey('debug') && value['debug'] is! bool ||
        value.containsKey('stream') && value['stream'] is! bool) {
      throw const DecisionProtocolException('debug 与 stream 需要是布尔值');
    }
    final questions = <String, DecisionQuestion>{};
    for (final entry in (value['questions'] as Map).entries) {
      final question = entry.value;
      if (entry.key is! String ||
          question is! Map ||
          question['instructions'] == null) {
        throw const DecisionProtocolException(
          '题目需要非空 ID、题型与非 null instructions',
        );
      }
      _fields(question, const {'type', 'instructions', 'criteria'});
      final instructions = question['instructions'] as Object;
      final criteria = question['criteria'];
      questions[entry.key as String] = switch (question['type']) {
        'choice' => ChoiceQuestion(
          instructions: instructions,
          options: _descriptions(criteria),
        ),
        'score' when criteria is List => ScoreQuestion(
          instructions: instructions,
          levels: criteria.cast<Object?>(),
        ),
        'noul' => NoulQuestion.fromCriteria(
          instructions: instructions,
          criteria: criteria,
          hasCriteria: question.containsKey('criteria'),
        ),
        _ => throw const DecisionProtocolException('未知题型或 criteria 形状无效'),
      };
    }
    return JevModelRequest(
      model,
      DecisionBatchRequest(
        state: value['state'] as Object,
        questions: questions,
        stream: value['stream'] == true,
        extensions: {
          if (value.containsKey('images')) 'images': value['images'],
        },
      ),
      value['debug'] == true,
    );
  }

  static JevModelRequest single(Map<String, dynamic> value) {
    _fields(value, const {
      'model',
      'state',
      'options',
      'instructions',
      'debug',
    });
    final raw = value['options'];
    if (raw is! List) throw const DecisionProtocolException('options 需要是候选项数组');
    final options = <String, Object?>{};
    for (final option in raw) {
      if (option is! Map ||
          option['id'] is! String ||
          !option.containsKey('text') ||
          options.containsKey(option['id'])) {
        throw const DecisionProtocolException('候选 ID 必须是唯一字符串，text 必须存在');
      }
      _fields(option, const {'id', 'text'});
      options[option['id'] as String] = option['text'];
    }
    return parse({
      'model': value['model'],
      'state': value['state'],
      'debug': value.containsKey('debug') ? value['debug'] : false,
      'questions': {
        'council_choice': {
          'type': 'choice',
          'instructions': value.containsKey('instructions')
              ? value['instructions']
              : '根据上下文，从候选项中选择最合适的一项。',
          'criteria': options,
        },
      },
    });
  }
}

void _fields(Map value, Set<String> allowed) {
  for (final key in value.keys) {
    if (!allowed.contains(key)) {
      throw DecisionProtocolException('包含不支持的字段：$key');
    }
  }
}

Map<String, Object?> _descriptions(Object? value) {
  if (value is! Map || value.keys.any((k) => k is! String)) {
    throw const DecisionProtocolException(
      'choice criteria 需要是 ID 到 JSON 描述的对象',
    );
  }
  return Map<String, Object?>.from(value);
}
