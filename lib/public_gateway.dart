import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'chat_protocol.dart';
import 'generation_configuration.dart';
import 'generation_seed.dart';
import 'decision_protocol.dart';
import 'embedding_protocol.dart';
import 'engine_runtime.dart';
import 'jev_models.dart';
import 'jev_debug.dart';
import 'llama_engine.dart';
import 'model_library.dart';
import 'native_text_api.dart';
import 'omlx_engine.dart';
import 'splash_engine.dart';
import 'launch_instances.dart';
import 'public_model_names.dart';
import 'public_prefill_control.dart';
import 'public_prefill_request.dart';
import 'public_prefill_service.dart';
import 'routed_response_history.dart';
import 'prefill_operation_ledger.dart';
import 'splash_operation_client.dart';
import 'model_routers.dart';
import 'model_scenarios.dart';

/// Public business rejection with an HTTP verdict, never a silent fallback.
class PublicRequestException implements Exception {
  const PublicRequestException(this.statusCode, this.type, this.message);
  final int statusCode;
  final String type;
  final String message;
  @override
  String toString() => message;
}

class _PrefillCleanupFailure implements Exception {}

class PublicModelEntry {
  const PublicModelEntry({
    required this.publicId,
    required this.artifactId,
    this.inputModalities,
  });
  final String publicId;
  final String artifactId;
  final List<String>? inputModalities;
}

/// A resolved route binds one exact runtime instance/generation per request.
class PublicRouteTarget {
  const PublicRouteTarget({
    required this.publicId,
    required this.artifactId,
    required this.runtime,
    required this.instance,
    this.generationDefaults = const GenerationConfiguration.empty(),
    this.instancePublicId,
  });
  final String publicId;
  final String artifactId;
  final EngineRuntime runtime;
  final RuntimeInstance instance;
  final GenerationConfiguration generationDefaults;
  // Router requests use the selected instance's direct name for cache checks.
  final String? instancePublicId;
  EngineFamily get family => runtime is SplashEngine
      ? EngineFamily.splash
      : runtime is OmlxEngine
      ? EngineFamily.omlx
      : EngineFamily.llamaCpp;
}

/// Public names are allocated from model names and persisted by artifact
/// identity. Collision suffixes remain stable across restarts and never
/// expose native aliases or internal ports. Enable/disable is an explicit
/// business operation; cold, unknown or ambiguous routes are refused with
/// zero upstream contact.
class PublicModelRoutes {
  PublicModelRoutes({
    required this._library,
    required List<EngineRuntime> runtimes,
    this._runtimeSources,
    this._registryFile,
    Set<String>? instanceIds,
    LaunchInstances? instances,
    this.scenarios,
    this.modelRouters,
  }) : _runtimes = List.unmodifiable(runtimes),
       _instances = instances,
       _instanceIds = instanceIds == null
           ? null
           : Set.unmodifiable(instanceIds) {
    _librarySubscription = _library.changes.listen((_) {
      unawaited(_refreshNames());
    });
    _instanceSubscription = instances?.changes.listen((_) {
      if (!_closed) _changes.add(null);
    });
    _scenarioSubscription = scenarios?.changes.listen((_) {
      if (!_closed) _changes.add(null);
    });
    _routerSubscription = modelRouters?.changes.listen((_) {
      if (!_closed) _changes.add(null);
    });
  }

  static const _schema = 2;

  final ModelLibrary _library;
  final List<EngineRuntime> _runtimes;
  final Set<String>? _instanceIds;
  final LaunchInstances? _instances;
  final ModelScenarios? scenarios;
  final ModelRouters? modelRouters;
  StreamSubscription<void>? _instanceSubscription;
  StreamSubscription<void>? _scenarioSubscription;
  StreamSubscription<void>? _routerSubscription;
  Iterable<String> get _registeredIds =>
      _instances?.definitions.map((definition) => definition.id) ?? _enabled;
  Iterable<({String id, String name, bool router})> get _registrations sync* {
    for (final id in _registeredIds.toList()..sort()) {
      yield (id: id, name: publicIdFor(id), router: false);
    }
    if (_instances != null && scenarios != null) {
      for (final scenario in scenarios!.entries) {
        if (scenario.enabled &&
            scenario.modelName.isNotEmpty &&
            scenario.instanceId != null) {
          yield (
            id: scenario.instanceId!,
            name: scenario.modelName,
            router: false,
          );
        }
      }
    }
    for (final router in modelRouters?.entries ?? const <ModelRouter>[]) {
      yield (id: router.currentInstanceId, name: router.name, router: true);
    }
  }

  final List<EngineRuntime> Function()? _runtimeSources;
  final File? _registryFile;
  final Set<String> _enabled = {};
  final _publicIds = <String, String>{};
  final _persistedIds = <String, String>{};
  final _changes = StreamController<void>.broadcast();
  bool _loaded = false;
  Future<void>? _loading;
  Future<void> _writes = Future.value();
  late final StreamSubscription<LibraryState> _librarySubscription;
  Object? _nameStorageError;
  String? get error => _nameStorageError?.toString();

  Future<void> _refreshNames() async {
    try {
      await load();
      if (_closed) return;
      var dirty = _nameStorageError != null;
      for (final artifact in _library.state.artifacts) {
        if (_enabled.contains(artifact.id)) {
          final name = publicIdFor(artifact.id);
          if (_persistedIds[artifact.id] != name) dirty = true;
        }
      }
      if (dirty) {
        await _persist();
        _nameStorageError = null;
        if (!_closed) _changes.add(null);
      }
    } catch (error) {
      _nameStorageError = error;
      if (!_closed) _changes.add(null);
    }
  }

  bool _closed = false;

  Stream<void> get changes => _changes.stream;

  String publicIdFor(String artifactId) {
    if (_instances != null) {
      final definition = _instances.find(artifactId);
      if (definition == null) throw StateError('实例配置不存在：$artifactId');
      return definition.publicName;
    }
    final saved = _publicIds[artifactId];
    if (saved != null) return saved;
    final artifact = _library.state.artifacts
        .where((a) => a.id == artifactId)
        .singleOrNull;
    if (artifact == null) throw StateError('模型不在当前模型库中：$artifactId');
    final base = PublicModelNames.normalize(artifact.name);
    var candidate = base;
    var suffix = 2;
    while (_publicIds.containsValue(candidate)) {
      candidate = '$base-${suffix++}';
    }
    _publicIds[artifactId] = candidate;
    return candidate;
  }

  bool isEnabled(String artifactId) => _instances == null
      ? _enabled.contains(artifactId)
      : _instances.find(artifactId) != null;

  Future<void> load() {
    if (_loaded || _closed) return Future.value();
    return _loading ??= _load().whenComplete(() => _loading = null);
  }

  Future<void> _load() async {
    if (_loaded || _closed) return;
    if (_instances != null) {
      await _instances.load();
      await scenarios?.load();
      // Router configuration errors are reported on its page. Existing
      // instance and scenario routes can still serve requests.
      await modelRouters?.load().catchError((Object _) {});
      _loaded = true;
      return;
    }
    final file = _registryFile;
    if (file == null || !file.existsSync()) {
      _loaded = true;
      return;
    }
    final Object? value;
    try {
      value = jsonDecode(await file.readAsString());
    } on FormatException {
      // Keep _loaded false: the explicit failure must stay retry-visible.
      throw StateError('公开模型登记文件无效：${file.path}');
    }
    final enabled = value is Map ? value['enabled'] : null;
    if (value is! Map ||
        value['schema'] != _schema ||
        enabled is! List ||
        enabled.any((entry) => entry is! String)) {
      throw StateError('公开模型登记文件无效：${file.path}');
    }
    final ids = value['publicIds'];
    if (ids is! Map ||
        ids.entries.any(
          (e) =>
              e.key is! String ||
              e.value is! String ||
              (e.value as String).toLowerCase() != e.value ||
              !RegExp(
                r'^[\p{L}\p{N}]+(?:-[\p{L}\p{N}]+)*$',
                unicode: true,
              ).hasMatch(e.value as String),
        ) ||
        ids.values.toSet().length != ids.length) {
      throw StateError('公开模型名称登记文件无效：${file.path}');
    }
    _publicIds.clear();
    _publicIds.addAll(ids.cast<String, String>());
    _persistedIds.addAll(ids.cast<String, String>());
    _enabled.addAll(enabled.cast<String>());
    for (final id in _enabled) {
      if (_library.state.artifacts.any((a) => a.id == id)) publicIdFor(id);
    }
    _loaded = true;
  }

  Future<void> enable(String artifactId) async {
    _ensureOpen();
    await load();
    if (_instances != null) {
      if (_instances.find(artifactId) == null) throw StateError('实例配置不存在');
      return;
    }
    final artifact = _library.state.artifacts
        .where((entry) => entry.id == artifactId)
        .firstOrNull;
    if (artifact == null) {
      throw StateError('公开模型不存在于模型库：$artifactId');
    }
    if (_instanceIds == null &&
        artifact.kind != AssetKind.chat &&
        artifact.kind != AssetKind.embedding) {
      throw StateError('仅标准文本或嵌入模型可登记公开访问：$artifactId');
    }
    final publicId = publicIdFor(artifactId);
    final conflict = _enabled.any(
      (other) => other != artifactId && publicIdFor(other) == publicId,
    );
    if (conflict) {
      throw StateError('公开模型 ID 冲突：$publicId');
    }
    final changed = _enabled.add(artifactId);
    await _persist();
    if (changed) _changes.add(null);
  }

  Future<void> disable(String artifactId) async {
    _ensureOpen();
    await load();
    if (_instances != null) throw StateError('公开访问随保存实例的启动和停止管理');
    if (_enabled.remove(artifactId)) {
      await _persist();
      _changes.add(null);
    }
  }

  /// Public names with a ready instance for the requested capability.
  List<PublicModelEntry> listModels({
    RuntimeCapability requiredCapability = RuntimeCapability.textGeneration,
  }) {
    final entries = <PublicModelEntry>[];
    for (final entry in _registrations) {
      final artifactId = entry.id;
      if (entry.router && !isEnabled(artifactId)) continue;
      final ready = _readyInstances(artifactId, requiredCapability);
      if (entry.router || requiredCapability == RuntimeCapability.embeddings
          ? ready.length == 1
          : ready.isNotEmpty) {
        entries.add(
          PublicModelEntry(
            publicId: entry.name,
            artifactId: ready.first.instance.artifactId,
            inputModalities: ready.singleOrNull?.instance.inputModalities,
          ),
        );
      }
    }
    return entries;
  }

  /// Per-request resolution. Refusals happen before any upstream contact.
  PublicRouteTarget resolve(
    String publicId, {
    RuntimeCapability requiredCapability = RuntimeCapability.textGeneration,
  }) {
    _ensureOpen();
    final entry = _registrations
        .where((entry) => entry.name == publicId)
        .firstOrNull;
    if (entry == null || (!entry.router && !isEnabled(entry.id))) {
      throw const PublicRequestException(
        404,
        'model_not_found',
        '公开模型不存在或未启用公开访问',
      );
    }
    final artifactId = entry.id;
    final ready = isEnabled(artifactId)
        ? _readyInstances(artifactId, requiredCapability)
        : const [];
    if (ready.isEmpty) {
      throw const PublicRequestException(
        503,
        'model_not_ready',
        '公开模型当前没有就绪实例，客户端不得隐式加载',
      );
    }
    if (ready.length > 1) {
      throw const PublicRequestException(
        409,
        'route_conflict',
        '公开模型路由冲突：存在多个就绪实例',
      );
    }
    final hit = ready.single;
    return PublicRouteTarget(
      publicId: publicId,
      instancePublicId: entry.router ? publicIdFor(artifactId) : null,
      artifactId: hit.instance.artifactId,
      runtime: hit.runtime,
      instance: hit.instance,
      generationDefaults:
          _instances
              ?.find(hit.instance.launchInstanceId ?? '')
              ?.configuration
              .generation ??
          const GenerationConfiguration.empty(),
    );
  }

  List<({EngineRuntime runtime, RuntimeInstance instance})> _readyInstances(
    String artifactId,
    RuntimeCapability capability,
  ) {
    final found = <({EngineRuntime runtime, RuntimeInstance instance})>[];
    // Linked and source-built registrations can arrive after these routes.
    // Several catalog entries may also share one runtime pool.
    final runtimes = Set<EngineRuntime>.identity()
      ..addAll(_runtimeSources?.call() ?? _runtimes);
    for (final runtime in runtimes) {
      for (final instance in runtime.runtimeInstances) {
        if ((_instances == null
                ? instance.artifactId == artifactId
                : instance.launchInstanceId == artifactId) &&
            (_instanceIds == null
                ? !instance.temporaryTest
                : _instanceIds.contains(instance.id)) &&
            instance.status == RuntimeInstanceStatus.ready &&
            !(_instances?.isStarting(artifactId) ?? false) &&
            instance.acceptingRequests &&
            instance.hasLiveProcess &&
            instance.capabilities.contains(capability) &&
            (capability != RuntimeCapability.embeddings ||
                runtime is EmbeddingRuntime)) {
          found.add((runtime: runtime, instance: instance));
        }
      }
    }
    return found;
  }

  /// Saved instances publish applied capacity, not pending edits. Legacy routes
  /// use the sole callable runtime's observation. Ambiguous routes stay absent.
  List<Map<String, Object?>> capacityModels() {
    final entries = <Map<String, Object?>>[];
    for (final entry in _registrations) {
      final artifactId = entry.id;
      if (entry.router && !isEnabled(artifactId)) continue;
      final artifact = _library.state.artifacts
          .where(
            (artifact) =>
                artifact.id ==
                (_instances?.find(artifactId)?.artifactId ?? artifactId),
          )
          .firstOrNull;
      if (_instances == null &&
          (artifact == null ||
              (artifact.kind != AssetKind.chat &&
                  artifact.kind != AssetKind.embedding))) {
        continue;
      }
      final capability =
          (_instances == null
              ? artifact!.kind == AssetKind.embedding
              : _readyInstances(
                  artifactId,
                  RuntimeCapability.embeddings,
                ).isNotEmpty)
          ? RuntimeCapability.embeddings
          : RuntimeCapability.textGeneration;
      final ready = _readyInstances(artifactId, capability);
      if (ready.length != 1) continue;
      final capacity = ready.single.instance.capacity;
      final context = _instances == null
          ? capacity?.contextPerSlot
          : _instances.contextLengthFor(artifactId);
      if (capacity == null ||
          context == null ||
          context <= 0 ||
          capacity.slotCount <= 0) {
        continue;
      }
      final publicId = entry.name;
      entries.add({
        'key': publicId,
        'type': capability == RuntimeCapability.embeddings
            ? 'embedding'
            : 'llm',
        'source': 'ghost-model-deck',
        'loaded_instances': [
          {
            'id': publicId,
            'config': {
              'context_length': context,
              'max_concurrent_requests': capacity.slotCount,
            },
          },
        ],
      });
    }
    return entries;
  }

  Future<void> _persist() {
    final file = _registryFile;
    if (file == null) return Future.value();
    final enabled = _enabled.toList()..sort();
    final names = Map<String, String>.from(_publicIds);
    final text = jsonEncode({
      'schema': _schema,
      'enabled': enabled,
      'publicIds': names,
    });
    final operation = _writes.then((_) async {
      await file.parent.create(recursive: true);
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsString(text, flush: true);
      await temporary.rename(file.path);
      _persistedIds.clear();
      _persistedIds.addAll(names);
    });
    _writes = operation.then<void>((_) {}, onError: (Object _) {});
    return operation;
  }

  void _ensureOpen() {
    if (_closed) throw StateError('公开路由层已关闭');
    if (_nameStorageError != null) {
      throw StateError('公开模型名称保存失败：$_nameStorageError');
    }
  }

  void close() {
    _closed = true;
    unawaited(_librarySubscription.cancel());
    unawaited(_instanceSubscription?.cancel());
    unawaited(_scenarioSubscription?.cancel());
    unawaited(_routerSubscription?.cancel());
    unawaited(_changes.close());
  }
}

enum PublicGatewayState { stopped, starting, running, stopping, failed }

class _InflightRequest {
  _InflightRequest({this.ownedId});
  final String? ownedId;
  bool claimed = false;
  final cancellation = DecisionCancellation();
  final drained = Completer<void>();
}

/// An in-process owner's capability for one actual HTTP JEV call.
/// The opaque header binds the wire request; it cannot cancel another handle.
class PublicJevRequestLease {
  PublicJevRequestLease._(this._gateway, this._request);
  final PublicGatewayServer _gateway;
  final _InflightRequest _request;
  String get id => _request.ownedId!;
  bool cancel() {
    if (_request.drained.isCompleted || _request.cancellation.isCancelled) {
      return false;
    }
    _request.cancellation.cancel();
    return true;
  }

  Future<void> close() async {
    cancel();
    if (!_request.claimed) _gateway._finish(_request);
    await _request.drained.future;
  }
}

class _ParsedChat {
  const _ParsedChat({
    required this.model,
    required this.request,
    required this.stream,
  });
  final String model;
  final TextRequest request;
  final bool stream;
}

/// The public loopback text API: GET /v1/models and
/// POST /v1/chat/completions (JSON + SSE) on a fixed port. Every refusal is
/// explicit; upstream failures are never disguised as success and public
/// replies never carry credentials, native aliases or internal details.
class PublicGatewayServer {
  PublicGatewayServer({
    required this._routes,
    this.jevModels,
    this.prefillControl,
    this.prefillService,
    this.prefillServiceFactory,
    this.port = defaultPort,
    this.heartbeatInterval = const Duration(seconds: 15),
  }) : assert(prefillService == null || prefillServiceFactory == null);

  static const defaultPort = 54841;
  static const ownedRequestHeader = 'x-gmd-owned-jev-request';
  static const _bodyLimit = 1024 * 1024;

  final PublicModelRoutes _routes;
  final JevModels? jevModels;
  final PublicPrefillControl? prefillControl;
  final PublicPrefillService? prefillService;
  final Future<PublicPrefillService> Function()? prefillServiceFactory;
  PublicPrefillService? _managedPrefillService;
  PublicPrefillService? get _prefillService =>
      prefillService ?? _managedPrefillService;
  PublicPrefillControl? get _prefillControl =>
      prefillControl ?? _prefillService?.control;
  final int port;

  /// SSE comment-frame cadence. dart:io only surfaces a dead client on the
  /// next write, so streaming responses need periodic writes to notice a
  /// disconnect and cancel the upstream promptly. Tests inject a short one.
  final Duration heartbeatInterval;
  final _changes = StreamController<PublicGatewayState>.broadcast();
  final _inflight = <_InflightRequest>{};
  final _routedResponses = RoutedResponseHistory();
  HttpServer? _listener;
  Future<void>? _starting;
  Future<void>? _stopping;
  PublicGatewayState _state = PublicGatewayState.stopped;
  String? _error;
  bool _sealed = false;
  int _requestCounter = 0;

  PublicGatewayState get state => _state;
  String? get error => _error;
  Uri? get baseUrl {
    final listener = _listener;
    return listener == null
        ? null
        : Uri.parse('http://127.0.0.1:${listener.port}');
  }

  Stream<PublicGatewayState> get changes => _changes.stream;

  /// Display metadata only; requests still resolve their route at admission.
  PublicRouteTarget? readyTextModel(String publicId) {
    try {
      return _routes.resolve(publicId);
    } on PublicRequestException {
      return null;
    }
  }

  /// Display metadata only; embedding requests still resolve at admission.
  PublicRouteTarget? readyEmbeddingModel(String publicId) {
    try {
      return _routes.resolve(
        publicId,
        requiredCapability: RuntimeCapability.embeddings,
      );
    } on PublicRequestException {
      return null;
    }
  }

  List<String> get readyTextModelNames => [
    for (final model in _routes.listModels())
      if (readyTextModel(model.publicId) != null) model.publicId,
  ];

  List<String> get readyEmbeddingModelNames => [
    for (final model in _routes.listModels(
      requiredCapability: RuntimeCapability.embeddings,
    ))
      if (readyEmbeddingModel(model.publicId) != null) model.publicId,
  ];

  int get activeOwnedRequests =>
      _inflight.where((r) => r.ownedId != null).length;

  /// Register before connecting, so cancellation cannot race late admission.
  PublicJevRequestLease leaseJevRequest() {
    if (_sealed || _state != PublicGatewayState.running || jevModels == null) {
      throw StateError('JEV HTTP 服务未运行');
    }
    final random = Random.secure();
    final id = base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
    final request = _InflightRequest(ownedId: id);
    _inflight.add(request);
    return PublicJevRequestLease._(this, request);
  }

  void _finish(_InflightRequest request) {
    _inflight.remove(request);
    if (!request.drained.isCompleted) request.drained.complete();
  }

  Future<void> start() {
    if (_state == PublicGatewayState.running) {
      return Future.error(StateError('公开 API 已在运行：$baseUrl'));
    }
    if (_state == PublicGatewayState.failed) {
      return Future.error(StateError(_error ?? '公开 API 启动已失败'));
    }
    if (_state != PublicGatewayState.stopped) {
      return Future.error(StateError('公开 API 状态不允许启动：$_state'));
    }
    _sealed = false;
    _setState(PublicGatewayState.starting);
    final starting = _start();
    _starting = starting;
    return starting.whenComplete(() {
      if (identical(_starting, starting)) _starting = null;
    });
  }

  Future<void> _start() async {
    HttpServer listener;
    try {
      await _routes.load();
      await jevModels?.load();
      if (_sealed) throw StateError('公开 API 启动已取消');
      if (prefillServiceFactory != null) {
        try {
          _managedPrefillService = await prefillServiceFactory!();
        } catch (_) {
          // The ordinary gateway remains available when optional setup fails.
          _managedPrefillService = null;
        }
      }
      if (_sealed) throw StateError('公开 API 启动已取消');
      listener = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
      if (_sealed) {
        await listener.close(force: true);
        throw StateError('公开 API 启动已取消');
      }
    } on SocketException {
      Object? cleanup;
      try {
        await _closeManagedPrefill();
      } catch (error) {
        cleanup = error;
      }
      if (_sealed) {
        if (cleanup != null) throw _PrefillCleanupFailure();
        rethrow;
      }
      _error =
          '公开 API 端口 $port 被占用或不可用，不做端口漂移${cleanup == null ? '' : '；预填收尾失败'}';
      _setState(PublicGatewayState.failed);
      throw StateError(_error!);
    } catch (_) {
      Object? cleanup;
      try {
        await _closeManagedPrefill();
      } catch (error) {
        cleanup = error;
      }
      if (_sealed) {
        if (cleanup != null) throw _PrefillCleanupFailure();
        rethrow;
      }
      _error = '公开 API 启动失败${cleanup == null ? '' : '；预填收尾失败'}';
      _setState(PublicGatewayState.failed);
      rethrow;
    }
    _listener = listener;
    _setState(PublicGatewayState.running);
    listener.listen((request) {
      unawaited(_handle(request));
    });
  }

  /// Lifecycle seam: revoke admission and cancel in-flight requests before
  /// engines begin their drain. Listener teardown happens in [stop].
  void beginShutdown() {
    _sealed = true;
    for (final request in _inflight.toList()) {
      request.cancellation.cancel();
      if (request.ownedId != null && !request.claimed) _finish(request);
    }
  }

  Future<void> stop() {
    if (_state == PublicGatewayState.stopped) return Future.value();
    return _stopping ??= _stop();
  }

  Future<void> _stop() async {
    _setState(PublicGatewayState.stopping);
    beginShutdown();
    final starting = _starting;
    if (starting != null) {
      try {
        await starting;
      } on _PrefillCleanupFailure {
        _error = '预填服务收尾失败';
        _setState(PublicGatewayState.failed);
        rethrow;
      } catch (_) {}
    }
    final listener = _listener;
    _listener = null;
    await listener?.close(force: true);
    if (_inflight.isNotEmpty) {
      await Future.wait([
        for (final request in _inflight) request.drained.future,
      ]);
    }
    _routedResponses.clear();
    await _closeManagedPrefill();
    _stopping = null;
    _setState(PublicGatewayState.stopped);
  }

  Future<void> _closeManagedPrefill() async {
    final service = _managedPrefillService;
    if (service == null) return;
    try {
      await service.close();
    } finally {
      await service.ledger.close();
    }
    _managedPrefillService = null;
  }

  void close() {
    unawaited(
      stop().then<void>(
        (_) => _changes.close(),
        onError: (Object _, StackTrace _) => _changes.close(),
      ),
    );
  }

  Future<void> _handle(HttpRequest request) async {
    var inflight = _InflightRequest();
    _inflight.add(inflight);
    try {
      if (_sealed) {
        _sendError(request.response, 503, 'service_unavailable', '公开 API 正在停止');
        return;
      }
      final authority = request.headers.host ?? '';
      final authorityPort = request.headers.port;
      final boundPort = _listener?.port ?? port;
      if ((authority != '127.0.0.1' && authority != 'localhost') ||
          authorityPort != boundPort) {
        _sendError(request.response, 403, 'forbidden', '仅允许本机回环访问');
        return;
      }
      final path = request.uri.path;
      final segments = request.uri.pathSegments;
      if (_prefillControl != null &&
          segments.length >= 5 &&
          segments.take(4).join('/') == 'api/v1/inference/requests' &&
          (request.method == 'GET' && segments.length == 5 ||
              request.method == 'POST' &&
                  segments.length == 6 &&
                  segments[5] == 'cancel')) {
        final tokens = request.headers['x-gmd-operation-token'];
        if (tokens == null ||
            tokens.length != 1 ||
            tokens.single.contains(',')) {
          _sendPrefillForbidden(request.response);
          return;
        }
        try {
          final view = request.method == 'GET'
              ? await _prefillControl!.status(segments[4], tokens.single)
              : await _prefillControl!.cancel(segments[4], tokens.single);
          _sendJson(
            request.response,
            request.method == 'POST' && !view.terminal ? 202 : 200,
            _prefillControl!.toJson(view),
          );
        } on PrefillOperationForbidden {
          _sendPrefillForbidden(request.response);
        } on FormatException {
          _sendPrefillForbidden(request.response);
        } catch (_) {
          _sendJson(request.response, 503, {
            'error': {
              'code': 'prefill_capability_unconfirmed',
              'type': 'prefill_capability_unconfirmed',
              'message': '操作状态暂不可确认',
            },
          });
        }
        return;
      }
      final handles = request.headers[ownedRequestHeader];
      if (handles != null) {
        if (request.method != 'POST' ||
            path != '/v1/systemone' ||
            handles.length != 1 ||
            handles.single.contains(',')) {
          throw const JevRequestException(
            400,
            'invalid_owned_request',
            '调用句柄需要唯一的 JEV HTTP 请求',
          );
        }
        final owned = _inflight
            .where((r) => r.ownedId == handles.single)
            .firstOrNull;
        if (owned == null) {
          throw const JevRequestException(
            404,
            'unknown_owned_request',
            '调用句柄不存在或已释放',
          );
        }
        if (owned.claimed) {
          throw const JevRequestException(
            409,
            'duplicate_owned_request',
            '调用句柄已经用于另一个请求',
          );
        }
        if (owned.cancellation.isCancelled) {
          throw const JevRequestException(409, 'cancelled', '本次调用已取消');
        }
        _finish(inflight);
        inflight = owned;
        inflight.claimed = true;
      }
      if (request.method == 'GET' && path == '/v1/models') {
        final nativeModels =
            jevModels?.callableModels ?? <JevModelAvailability>[];
        final textModels = {
          for (final entry in _routes.listModels()) entry.publicId: entry,
        };
        Map<String, Object?> modalities(PublicModelEntry? entry) => {
          if (entry?.inputModalities case final List<String> modalities) ...{
            'vision': modalities.contains('image'),
            'input_modalities': modalities,
          },
        };
        _sendJson(request.response, 200, {
          'object': 'list',
          'data': [
            for (final entry in nativeModels)
              {
                ...entry.toJson(),
                'object': 'model',
                'owned_by': 'ghostmodeldeck',
                if (textModels.remove(entry.definition.name)
                    case final PublicModelEntry text) ...{
                  'text_generation': true,
                  ...modalities(text),
                },
              },
            for (final entry in textModels.values)
              {
                'id': entry.publicId,
                'object': 'model',
                'owned_by': 'ghostmodeldeck',
                ...modalities(entry),
              },
            for (final entry in _routes.listModels(
              requiredCapability: RuntimeCapability.embeddings,
            ))
              {
                'id': entry.publicId,
                'object': 'model',
                'owned_by': 'ghostmodeldeck',
                'type': 'embedding',
                'source': 'embedding',
              },
          ],
        });
        return;
      }
      if (request.method == 'GET' && path == '/api/v1/models') {
        Future<Map<String, Object?>> prefillCapability(
          Map<String, Object?> model,
        ) async {
          final type = model['type'];
          if (type != 'llm' && type != 'decision') return model;
          final mode = type == 'llm'
              ? SplashOperationPath.chat
              : SplashOperationPath.systemone;
          final capability = _prefillService == null || model['key'] is! String
              ? <String, Object?>{
                  'protocol': 'gmd-prefill/1',
                  'supported': false,
                  'mode': type == 'llm'
                      ? 'chat_max_tokens_zero'
                      : 'systemone_state',
                  'reason': 'gmd_prefill_unavailable',
                }
              : await _prefillService!.capability(mode, model['key'] as String);
          return {
            ...model,
            'capabilities': {'prefill': capability},
          };
        }

        final models = <Map<String, Object?>>[
          ..._routes.capacityModels(),
          ...?jevModels?.capacityModels(),
        ];
        _sendJson(request.response, 200, {
          'source': 'ghost-model-deck',
          'models': await Future.wait(models.map(prefillCapability)),
        });
        return;
      }
      if (request.method == 'POST' &&
          (path == '/v1/chat/completions' || path == '/v1/systemone') &&
          [
            'x-gmd-operation-token',
            'x-gmd-runtime-generation',
          ].any((header) => request.headers[header] != null)) {
        if (_prefillService == null) {
          _sendJson(request.response, 503, {
            'error': {
              'code': 'prefill_capability_unconfirmed',
              'message': '预填服务暂不可用',
            },
          });
          return;
        }
        await _trackedPrefill(request, path, inflight.cancellation);
        return;
      }
      if (request.method == 'POST' &&
          path == '/v1/systemone' &&
          jevModels != null) {
        await _systemone(request, inflight.cancellation);
        return;
      }
      if (request.method == 'POST' && path == '/v1/chat/completions') {
        await _chat(request, inflight.cancellation);
        return;
      }
      if (request.method == 'POST') {
        final endpoint = NativeTextEndpoint.values
            .where((value) => value.path == path)
            .firstOrNull;
        if (endpoint != null) {
          await _nativeText(request, endpoint, inflight.cancellation);
          return;
        }
      }
      if (request.method == 'POST' && path == '/v1/embeddings') {
        await _embeddings(request, inflight.cancellation);
        return;
      }
      _sendError(request.response, 404, 'invalid_request_error', '路径不存在');
    } on JevRequestException catch (error) {
      _sendJson(request.response, error.statusCode, error.toJson());
    } on DecisionProtocolException catch (error) {
      _sendJson(request.response, 400, {
        'error': {'code': 'invalid_input', 'message': error.message},
      });
    } on EmbeddingProtocolException catch (error) {
      _sendError(request.response, 400, 'invalid_request_error', error.message);
    } on FormatException {
      _sendJson(request.response, 400, {
        'error': {'code': 'invalid_input', 'message': '请求体不是有效 JSON'},
      });
    } on PublicRequestException catch (error) {
      _sendError(request.response, error.statusCode, error.type, error.message);
    } finally {
      _finish(inflight);
    }
  }

  Future<void> _trackedPrefill(
    HttpRequest request,
    String path,
    DecisionCancellation cancellation,
  ) async {
    String? header(String name) {
      final values = request.headers[name];
      if (values == null || values.length != 1 || values.single.contains(',')) {
        return null;
      }
      return values.single;
    }

    final id = header('idempotency-key');
    final token = header('x-gmd-operation-token');
    final generation = header('x-gmd-runtime-generation');
    if (id == null || token == null || generation == null) {
      _sendPrefillForbidden(request.response);
      return;
    }
    try {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in request) {
        bytes.add(chunk);
        if (bytes.length > _bodyLimit) {
          request.response.persistentConnection = false;
          await _sendTrackedRejection(
            request.response,
            id,
            token,
            generation,
            413,
            'invalid_prefill_request',
            '请求体超过 1MiB 上限',
          );
          await request.response.done;
          return;
        }
      }
      final value = decodeGenerationRequest(utf8.decode(bytes.takeBytes()));
      if (value is! Map || value.keys.any((key) => key is! String)) {
        throw const FormatException('请求需要 JSON 对象');
      }
      final parsed = PublicPrefillRequest.parse(
        path == '/v1/systemone'
            ? SplashOperationPath.systemone
            : SplashOperationPath.chat,
        Map<String, Object?>.from(value),
      );
      final reply = await _prefillService!.submit(
        operationId: id,
        token: token,
        generation: generation,
        request: parsed,
        cancellation: cancellation,
      );
      _sendJson(request.response, reply.status, reply.body);
    } on PrefillOperationForbidden {
      _sendPrefillForbidden(request.response);
    } on PrefillCapacityUnavailable catch (error) {
      final body = _prefillService!.control.toJson(error.operation);
      body['error'] = {
        'code': 'capacity_unavailable',
        'stage': 'admission',
        'message': '请求登记容量不足',
      };
      _sendJson(request.response, 503, body);
    } on PrefillAdmissionNotAdmitted catch (error) {
      _sendJson(
        request.response,
        409,
        _prefillService!.control.toJson(error.operation),
      );
    } on PrefillCacheBusy {
      await _sendTrackedRejection(
        request.response,
        id,
        token,
        generation,
        409,
        'prefill_context_busy',
        '同一缓存仍被占用',
      );
    } on PrefillOperationConflict {
      _sendJson(request.response, 409, {
        'error': {'code': 'idempotency_conflict', 'message': '操作身份或运行绑定冲突'},
      });
    } on PrefillOperationExpired {
      _sendJson(request.response, 409, {
        'error': {'code': 'operation_expired', 'message': '操作身份已过期'},
      });
    } on FormatException {
      await _sendTrackedRejection(
        request.response,
        id,
        token,
        generation,
        400,
        'invalid_prefill_request',
        '请求格式或参数无效',
      );
    } catch (_) {
      _sendJson(request.response, 503, {
        'error': {
          'code': 'prefill_capability_unconfirmed',
          'message': '操作状态暂不可确认',
        },
      });
    }
  }

  Future<void> _sendTrackedRejection(
    HttpResponse response,
    String id,
    String token,
    String generation,
    int status,
    String code,
    String message,
  ) async {
    try {
      final proof = await _prefillService!.refuseUnadmitted(
        id,
        token,
        generation,
      );
      if (proof.identityOnly) {
        final body = _prefillService!.control.toJson(proof);
        body['error'] = {
          'code': code,
          'stage': 'admission',
          'message': message,
        };
        _sendJson(response, status, body);
      } else {
        _sendJson(response, 409, {
          'error': {'code': 'idempotency_conflict', 'message': '操作身份已登记'},
        });
      }
    } catch (_) {
      _sendJson(response, status, {
        'error': {'code': code, 'message': message},
      });
    }
  }

  Future<void> _systemone(
    HttpRequest request,
    DecisionCancellation cancellation,
  ) async {
    final bytes = BytesBuilder(copy: false);
    final body = StreamIterator<List<int>>(request);
    final cancelled = cancellation.whenCancelled.then<bool>(
      (_) => throw const JevRequestException(409, 'cancelled', '本次调用已取消'),
    );
    try {
      while (await Future.any([body.moveNext(), cancelled])) {
        bytes.add(body.current);
        if (bytes.length > decisionMaxRequestBytes) {
          request.response.persistentConnection = false;
          // Cancelling an unread dart:io request destroys its socket. Finish
          // the bounded rejection first so clients receive the actual 413.
          _sendJson(
            request.response,
            413,
            const JevRequestException(
              413,
              'invalid_input',
              'typed 请求超出字节上限',
            ).toJson(),
          );
          await request.response.done;
          return;
        }
      }
    } finally {
      await body.cancel();
    }
    if (cancellation.isCancelled) {
      throw const JevRequestException(409, 'cancelled', '本次调用已取消');
    }
    final parsed = JevModelRequest.parse(
      jsonDecode(utf8.decode(bytes.takeBytes())),
    );
    await _jsonConnection(request, cancellation, () async {
      final result = await jevModels!.decide(
        parsed.model,
        parsed.request,
        cancellation: cancellation,
        debug: parsed.debug,
      );
      return (200, result);
    });
  }

  /// Own the accepted non-streaming connection while inference is pending.
  /// HttpResponse.done otherwise observes a disconnect only after a write;
  /// detaching lets an ordinary client's socket close cancel without sending
  /// early success headers or requiring an in-process cancellation handle.
  Future<void> _jsonConnection(
    HttpRequest request,
    DecisionCancellation cancellation,
    Future<(int, Object)> Function() operation,
  ) async {
    await _withResponseSocket(request, cancellation, (
      socket,
      peerClosed,
    ) async {
      late (int, Object) reply;
      try {
        reply = await operation();
      } on JevRequestException catch (error) {
        reply = (error.statusCode, error.toJson());
      }
      if (!peerClosed()) await _writeSocketJson(socket, reply.$1, reply.$2);
    });
  }

  Future<void> _writeSocketJson(Socket socket, int status, Object body) async {
    final bytes = utf8.encode(jsonEncode(body));
    socket.add(
      ascii.encode(
        'HTTP/1.1 $status Response\r\n'
        'Content-Type: application/json; charset=utf-8\r\n'
        'Content-Length: ${bytes.length}\r\n'
        'Connection: close\r\n\r\n',
      ),
    );
    socket.add(bytes);
    await socket.flush();
  }

  Future<void> _withResponseSocket(
    HttpRequest request,
    DecisionCancellation cancellation,
    Future<void> Function(Socket socket, bool Function() peerClosed) operation,
  ) async {
    final socket = await request.response.detachSocket(writeHeaders: false);
    var peerClosed = false;
    void disconnected() {
      peerClosed = true;
      cancellation.cancel();
    }

    final subscription = socket.listen(
      (_) {},
      onDone: disconnected,
      onError: (Object _) => disconnected(),
    );
    try {
      await operation(socket, () => peerClosed);
    } on SocketException {
      cancellation.cancel();
    } finally {
      await subscription.cancel();
      socket.destroy();
    }
  }

  Future<void> _nativeText(
    HttpRequest request,
    NativeTextEndpoint endpoint,
    DecisionCancellation cancellation, {
    Map<String, Object?>? parsedInput,
    bool requiresVision = false,
  }) async {
    late PublicRouteTarget target;
    late NativeTextCall call;
    var rememberResponse = false;
    String? previousResponseId;
    try {
      final input =
          parsedInput ?? await _readModelBody(request, endpoint: endpoint);
      if (input == null) return;
      final model = input['model'];
      if (model is! String || model.isEmpty) {
        throw const FormatException('model 需要是非空字符串');
      }
      if (input['stream'] != null && input['stream'] is! bool) {
        throw const FormatException('stream 需要是布尔值');
      }
      if (input.containsKey('id_slot')) {
        throw const FormatException('公开 API 不接受原生槽位编号');
      }
      target = _routes.resolve(model);
      if (target.runtime is! NativeTextRuntime) {
        throw const PublicRequestException(
          501,
          'unsupported_protocol',
          '所选引擎不支持此协议入口',
        );
      }
      final splash = target.runtime is SplashEngine;
      if (requiresVision &&
          (!splash ||
              target.instance.inputModalities?.contains('image') != true)) {
        throw const FormatException('当前实例未挂载视觉，无法接收图片');
      }
      final body = nativeTextBody(
        endpoint,
        input,
        target.generationDefaults,
        splash: splash,
      );
      if (endpoint == NativeTextEndpoint.responses &&
          target.instancePublicId != null) {
        rememberResponse = input['store'] != false;
        final previous = body['previous_response_id'];
        if (previous != null) {
          if (previous is! String || previous.isEmpty) {
            throw const FormatException('previous_response_id 需要是非空字符串');
          }
          final history = _routedResponses.find(model, previous);
          if (history == null) {
            throw const PublicRequestException(
              404,
              'previous_response_not_found',
              '找不到此路由的上一次响应，请重发对话历史',
            );
          }
          previousResponseId = previous;
          body.remove('previous_response_id');
          body['input'] = [
            ...history,
            ...RoutedResponseHistory.inputItems(body['input']),
          ];
          if (utf8.encode(encodeGenerationRequest(body)).length > _bodyLimit) {
            throw const PublicRequestException(
              413,
              'invalid_request_error',
              '续接请求超过 1MiB 上限',
            );
          }
        }
      }
      final seconds = splash ? body['timeout'] : null;
      if (seconds != null &&
          (seconds is! num ||
              !seconds.isFinite ||
              seconds <= 0 ||
              seconds * Duration.microsecondsPerSecond >=
                  9223372036854775808.0)) {
        throw const FormatException('timeout 需要是可表示的正有限秒数');
      }
      call = NativeTextCall(
        endpoint,
        body,
        {
          if (endpoint.isAnthropic)
            for (final name in ['anthropic-version', 'anthropic-beta'])
              if (request.headers[name] case final List<String> values)
                name: values.join(','),
        },
        seconds is num
            ? Duration(
                microseconds: (seconds * Duration.microsecondsPerSecond).ceil(),
              )
            : const Duration(seconds: 120),
      );
    } on PublicRequestException catch (error) {
      _sendJson(
        request.response,
        error.statusCode,
        endpoint.errorBody(error.statusCode, error.type, error.message),
      );
      return;
    } on FormatException catch (error) {
      _sendJson(
        request.response,
        400,
        endpoint.errorBody(400, 'invalid_request_error', error.message),
      );
      return;
    }
    await _withResponseSocket(request, cancellation, (
      socket,
      peerClosed,
    ) async {
      var started = false;
      var completed = false;
      (PrefillLegacyLease?, bool) lease = (null, false);
      (int, Object)? reply;
      try {
        if (endpoint != NativeTextEndpoint.messagesCountTokens) {
          lease = await _reserveSplashCache(target, call.body['cache_salt']);
        }
        await (target.runtime as NativeTextRuntime).runNativeText(
          target.instance.id,
          expectedGeneration: target.instance.generation,
          call: call,
          cancellation: cancellation,
          consume: (upstream, redact, permit) async {
            final status = upstream.statusCode;
            final chunks = nativeTextChunks(upstream);
            if (status == 200 &&
                upstream.headers.contentType?.mimeType == 'text/event-stream') {
              final cancelled = permit.whenCancelled.then((_) => false);
              await for (final event in nativeTextEvents(
                chunks,
                target.publicId,
                redact,
                endpoint: endpoint,
                previousResponseId: previousResponseId,
              )) {
                if (permit.isCancelled) {
                  throw const NativeTextFailure(DecisionFailureKind.cancelled);
                }
                final response = event.response;
                if (rememberResponse && response != null) {
                  _routedResponses.remember(
                    target.publicId,
                    call.body['input'],
                    response,
                  );
                }
                if (!started) {
                  started = true;
                  socket.write(
                    'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\n'
                    'Cache-Control: no-cache\r\nConnection: close\r\n\r\n',
                  );
                }
                socket.write(event.wire);
                if (!await Future.any([
                  socket.flush().then((_) => true),
                  cancelled,
                ])) {
                  throw const NativeTextFailure(DecisionFailureKind.cancelled);
                }
                completed = completed || event.terminal;
              }
              if (!started) {
                throw const NativeTextFailure(
                  DecisionFailureKind.invalidResponse,
                );
              }
            } else {
              final raw = await chunks.join();
              final Map<String, Object?> value;
              try {
                value = nativeTextReply(
                  raw,
                  target.publicId,
                  redact,
                  error: status >= 400,
                  previousResponseId: previousResponseId,
                );
              } on FormatException {
                if (status < 400) rethrow;
                reply = (
                  status,
                  endpoint.errorBody(status, 'upstream_error', '上游引擎拒绝此请求'),
                );
                return;
              }
              if (status == 200 &&
                  !switch (endpoint) {
                    NativeTextEndpoint.responses =>
                      value['object'] == 'response',
                    NativeTextEndpoint.chat =>
                      value['object'] == 'chat.completion',
                    NativeTextEndpoint.messages => value['type'] == 'message',
                    NativeTextEndpoint.messagesCountTokens =>
                      value['input_tokens'] is int,
                  }) {
                throw const NativeTextFailure(
                  DecisionFailureKind.invalidResponse,
                );
              }
              reply = (status, value);
              completed = status == 200 && value['status'] != 'failed';
              if (completed && rememberResponse) {
                _routedResponses.remember(
                  target.publicId,
                  call.body['input'],
                  value,
                );
              }
            }
          },
        );
      } on PublicRequestException catch (error) {
        reply = (
          error.statusCode,
          endpoint.errorBody(error.statusCode, error.type, error.message),
        );
      } catch (error) {
        final kind = error is DecisionCallFailure
            ? error.kind.name
            : cancellation.isCancelled
            ? 'cancelled'
            : 'failed';
        final (status, body) = _upstreamError(kind);
        final details = body['error'] as Map<String, String>;
        reply = (
          status,
          endpoint.errorBody(status, details['type']!, details['message']!),
        );
      } finally {
        await _finishSplashCache(lease, completed);
      }
      final result = reply;
      if (!peerClosed() && !started && result != null) {
        await _writeSocketJson(socket, result.$1, result.$2);
      }
    });
  }

  Future<void> _chat(
    HttpRequest request,
    DecisionCancellation cancellation,
  ) async {
    final input = await _readModelBody(request);
    if (input == null) return;
    final messages = input['messages'];
    final media =
        messages is List &&
        messages.any((message) {
          final content = message is Map ? message['content'] : null;
          return content is List &&
              content.any(
                (part) =>
                    part is Map &&
                    (part['type'] == 'image_url' || part['type'] == 'file'),
              );
        });
    final tools =
        const {
          'tools',
          'tool_choice',
          'parallel_tool_calls',
          'functions',
          'function_call',
        }.any(input.containsKey) ||
        messages is List &&
            messages.any(
              (message) =>
                  message is Map &&
                  (message.containsKey('tool_calls') ||
                      message.containsKey('function_call') ||
                      message['role'] == 'tool' ||
                      message['role'] == 'function'),
            );
    if (media || tools) {
      await _nativeText(
        request,
        NativeTextEndpoint.chat,
        cancellation,
        parsedInput: input,
        requiresVision: media,
      );
      return;
    }
    var parsed = _parseChat(input);
    final target = _routes.resolve(parsed.model);
    try {
      final effective = parsed.request.withDefaults(target.generationDefaults);
      if (target.family == EngineFamily.omlx &&
          effective.parameters.values.keys.any(
            (key) => !{'max_tokens', 'temperature', 'top_p'}.contains(key),
          )) {
        throw const FormatException(
          '当前 oMLX 仅支持 max_tokens、temperature 和 top_p 生成参数',
        );
      }
      effective.parameters.nativeValues(splash: target.runtime is SplashEngine);
      parsed = _ParsedChat(
        model: parsed.model,
        request: effective,
        stream: parsed.stream,
      );
    } on FormatException catch (error) {
      throw PublicRequestException(400, 'invalid_request_error', error.message);
    } on TextProtocolException catch (error) {
      throw PublicRequestException(400, 'invalid_request_error', error.message);
    }
    final lease = await _reserveSplashCache(
      target,
      parsed.request.parameters.values['cache_salt'],
    );
    var releaseConfirmed = false;
    try {
      if (parsed.stream) {
        unawaited(
          request.response.done.then(
            (_) => cancellation.cancel(),
            onError: (Object _) => cancellation.cancel(),
          ),
        );
        await _chatStream(
          request,
          parsed,
          target,
          cancellation,
          onNativeComplete: () => releaseConfirmed = true,
        );
      } else {
        await _chatOnce(
          request,
          parsed,
          target,
          cancellation,
          onNativeComplete: () => releaseConfirmed = true,
        );
      }
    } finally {
      await _finishSplashCache(lease, releaseConfirmed);
    }
  }

  Future<(PrefillLegacyLease?, bool)> _reserveSplashCache(
    PublicRouteTarget target,
    Object? salt,
  ) async {
    PrefillLegacyLease? lease;
    var protocolConfirmed = false;
    if (_prefillService?.enabled == true &&
        target.runtime is SplashEngine &&
        salt is String &&
        salt.isNotEmpty) {
      var definitelyUnsupported = false;
      try {
        final runtime = await _prefillService!.resolve(
          SplashOperationPath.chat,
          target.instancePublicId ?? target.publicId,
        );
        if (runtime is SplashPublicPrefillRuntime &&
            identical(runtime.engine, target.runtime) &&
            runtime.instance.id == target.instance.id &&
            runtime.instance.generation == target.instance.generation &&
            await runtime.isCurrent() &&
            runtime.identity.capabilities.declared) {
          protocolConfirmed =
              runtime.supportsPrefill(SplashOperationPath.chat) ||
              runtime.supportsPrefill(SplashOperationPath.systemone);
          definitelyUnsupported = !protocolConfirmed;
        }
      } on SplashPrefillEndpointMissing catch (missing) {
        // The engine identity was rechecked after the endpoint returned 404.
        definitelyUnsupported =
            missing.instanceId == target.instance.id &&
            missing.generation == target.instance.generation;
      } catch (_) {
        // An unconfirmed protocol retains the reservation conservatively.
      }
      try {
        final owner = SplashPublicPrefillRuntime.ownerFor(target.instance);
        if (definitelyUnsupported) {
          await _prefillService!.ledger.assertNoTracked(
            owner: owner,
            cacheSalt: salt,
          );
        } else {
          lease = await _prefillService!.ledger.reserveLegacy(
            owner: owner,
            cacheSalt: salt,
          );
        }
      } on PrefillCacheBusy {
        throw const PublicRequestException(
          409,
          'prefill_context_busy',
          '同一缓存仍被占用',
        );
      } on PrefillLegacyCapacityUnavailable {
        throw const PublicRequestException(
          503,
          'capacity_unavailable',
          '请求登记容量不足',
        );
      }
    }
    return (lease, protocolConfirmed);
  }

  Future<void> _finishSplashCache(
    (PrefillLegacyLease?, bool) reservation,
    bool completed,
  ) async {
    final (lease, protocolConfirmed) = reservation;
    if (lease == null) return;
    try {
      await _prefillService!.ledger.finishLegacy(
        lease,
        released: protocolConfirmed && completed,
      );
    } catch (_) {
      _error = '普通请求缓存占用记录无法更新，释放状态未确认';
      _changes.add(_state);
    }
  }

  Future<void> _embeddings(
    HttpRequest request,
    DecisionCancellation cancellation,
  ) async {
    final builder = BytesBuilder(copy: false);
    final body = StreamIterator<List<int>>(request);
    final cancelled = cancellation.whenCancelled.then<bool>(
      (_) => throw const PublicRequestException(409, 'cancelled', '本次调用已取消'),
    );
    try {
      while (await Future.any([body.moveNext(), cancelled])) {
        builder.add(body.current);
        if (builder.length > _bodyLimit) {
          request.response.persistentConnection = false;
          _sendError(
            request.response,
            413,
            'invalid_request_error',
            '请求体超过 1MiB 上限',
          );
          await request.response.done;
          return;
        }
      }
    } finally {
      await body.cancel();
    }
    if (cancellation.isCancelled) {
      throw const PublicRequestException(409, 'cancelled', '本次调用已取消');
    }
    final decoded = jsonDecode(utf8.decode(builder.takeBytes()));
    if (decoded is! Map) {
      throw const EmbeddingProtocolException('请求体需要是 JSON 对象');
    }
    final parsed = EmbeddingRequest.fromJson(
      Map<String, Object?>.from(decoded),
    );
    final target = _routes.resolve(
      parsed.model,
      requiredCapability: RuntimeCapability.embeddings,
    );
    final runtime = target.runtime;
    if (runtime is! EmbeddingRuntime) {
      throw const PublicRequestException(
        503,
        'model_not_ready',
        '嵌入运行实例当前不可调用',
      );
    }
    await _jsonConnection(request, cancellation, () async {
      try {
        final result = await runtime.generateEmbeddings(
          target.instance.id,
          parsed,
          cancellation: cancellation,
        );
        return (
          200,
          sealDebugJson({
            ...result.toJson(),
            'model': target.publicId,
          }, projection: JevDebugProjection.embeddingResponse),
        );
      } on DecisionCallFailure catch (error) {
        return _upstreamError(error.kind.name);
      } on LlamaEngineException {
        // Identity failures retain their original error and cleanup in the
        // engine. The public connection must still receive an HTTP verdict.
        return _upstreamError('failed');
      } on EmbeddingProtocolException {
        return _upstreamError('invalidResponse');
      }
    });
  }

  Future<Map<String, Object?>?> _readModelBody(
    HttpRequest request, {
    NativeTextEndpoint? endpoint,
  }) async {
    final builder = BytesBuilder(copy: false);
    final body = StreamIterator<List<int>>(request);
    try {
      while (await body.moveNext()) {
        builder.add(body.current);
        if (builder.length > _bodyLimit) {
          request.response.persistentConnection = false;
          // Cancelling an unread dart:io request destroys its socket. Finish
          // the bounded rejection first so clients receive the actual 413.
          const message = '请求体超过 1MiB 上限';
          _sendJson(
            request.response,
            413,
            endpoint?.errorBody(413, 'invalid_request_error', message) ??
                {
                  'error': {
                    'type': 'invalid_request_error',
                    'message': message,
                  },
                },
          );
          await request.response.done;
          return null;
        }
      }
    } finally {
      await body.cancel();
    }
    final Object? decoded;
    try {
      decoded = decodeGenerationRequest(utf8.decode(builder.takeBytes()));
    } on FormatException {
      throw const PublicRequestException(
        400,
        'invalid_request_error',
        '请求体不是有效 JSON',
      );
    }
    if (decoded is! Map) {
      throw const PublicRequestException(
        400,
        'invalid_request_error',
        '请求体需要是 JSON 对象',
      );
    }
    return Map<String, Object?>.from(decoded);
  }

  _ParsedChat _parseChat(Map<String, Object?> decoded) {
    if (decoded['seed'] is String) {
      throw const PublicRequestException(
        400,
        'invalid_request_error',
        'seed 需要是 JSON 整数',
      );
    }
    const allowed = {
      'model',
      'messages',
      'stream',
      ...GenerationConfiguration.acceptedKeys,
    };
    for (final key in decoded.keys) {
      if (!allowed.contains(key)) {
        throw PublicRequestException(
          400,
          'invalid_request_error',
          '不支持的字段：$key',
        );
      }
    }
    final model = decoded['model'];
    if (model is! String || model.isEmpty) {
      throw const PublicRequestException(
        400,
        'invalid_request_error',
        'model 需要是非空字符串',
      );
    }
    final messages = decoded['messages'];
    if (messages is! List || messages.isEmpty) {
      throw const PublicRequestException(
        400,
        'invalid_request_error',
        'messages 需要是非空数组',
      );
    }
    final typed = <TextMessage>[];
    try {
      for (final entry in messages) {
        if (entry is! Map) {
          throw const PublicRequestException(
            400,
            'invalid_request_error',
            '消息需要是对象',
          );
        }
        for (final key in entry.keys) {
          if (key != 'role' && key != 'content') {
            throw PublicRequestException(
              400,
              'invalid_request_error',
              '不支持的消息字段：$key',
            );
          }
        }
        final role = entry['role'];
        final content = entry['content'];
        if (role is! String) {
          throw const PublicRequestException(
            400,
            'invalid_request_error',
            '消息 role 需要是字符串',
          );
        }
        if (content is List) {
          throw const PublicRequestException(
            400,
            'invalid_request_error',
            '暂不支持多模态消息内容',
          );
        }
        if (content is! String) {
          throw const PublicRequestException(
            400,
            'invalid_request_error',
            '消息 content 需要是字符串',
          );
        }
        typed.add(TextMessage(role: role, content: content));
      }
      final stream = decoded['stream'];
      if (stream != null && stream is! bool) {
        throw const PublicRequestException(
          400,
          'invalid_request_error',
          'stream 需要是布尔值',
        );
      }
      return _ParsedChat(
        model: model,
        request: TextRequest.messages(
          messages: typed,
          parameters: GenerationConfiguration.fromJson({
            for (final key in GenerationConfiguration.acceptedKeys)
              if (decoded.containsKey(key)) key: decoded[key],
          }),
        ),
        stream: (stream as bool?) ?? false,
      );
    } on TextProtocolException catch (error) {
      throw PublicRequestException(400, 'invalid_request_error', error.message);
    } on FormatException catch (error) {
      throw PublicRequestException(400, 'invalid_request_error', error.message);
    }
  }

  Duration? _splashRequestTimeout(
    _ParsedChat parsed,
    PublicRouteTarget target,
  ) {
    if (target.family != EngineFamily.splash) return null;
    final seconds = parsed.request.parameters.values['timeout'];
    return seconds is num
        ? Duration(
            microseconds: (seconds * Duration.microsecondsPerSecond).round(),
          )
        : null;
  }

  Future<void> _chatOnce(
    HttpRequest request,
    _ParsedChat parsed,
    PublicRouteTarget target,
    DecisionCancellation cancellation, {
    void Function()? onNativeComplete,
  }) async {
    await _jsonConnection(request, cancellation, () async {
      try {
        final timeout = _splashRequestTimeout(parsed, target);
        final result = await (timeout == null
            ? target.runtime.generateText(
                target.instance.id,
                parsed.request,
                cancellation: cancellation,
              )
            : target.runtime.generateText(
                target.instance.id,
                parsed.request,
                timeout: timeout,
                cancellation: cancellation,
              ));
        onNativeComplete?.call();
        return (
          200,
          sealDebugJson({
            'id': _nextCompletionId(),
            'object': 'chat.completion',
            'created': _nowSeconds(),
            'model': target.publicId,
            'choices': [
              {
                'index': 0,
                'message': {'role': 'assistant', 'content': result.text},
                'finish_reason': result.finishReason,
              },
            ],
            'usage': result.usage,
          }, projection: JevDebugProjection.llmResponse),
        );
      } on DecisionCallFailure catch (error) {
        return _upstreamError(error.kind.name, textError: error.message);
      } on OmlxRequestException catch (error) {
        return _upstreamError(error.kind.name, textError: error.message);
      }
    });
  }

  Future<void> _chatStream(
    HttpRequest request,
    _ParsedChat parsed,
    PublicRouteTarget target,
    DecisionCancellation cancellation, {
    void Function()? onNativeComplete,
  }) async {
    final response = request.response;
    var started = false;
    StreamSubscription<TextStreamEvent>? subscription;
    Timer? heartbeat;
    try {
      final finished = Completer<void>();
      final timeout = _splashRequestTimeout(parsed, target);
      final events = timeout == null
          ? target.runtime.streamText(
              target.instance.id,
              parsed.request,
              cancellation: cancellation,
            )
          : target.runtime.streamText(
              target.instance.id,
              parsed.request,
              timeout: timeout,
              cancellation: cancellation,
            );
      subscription = events.listen(
        (event) {
          if (finished.isCompleted) return;
          try {
            final result = event.result;
            if (result != null) {
              onNativeComplete?.call();
              final write = started ? _writeSseFrame : _writeSseChunk;
              started = true;
              write(response, target.publicId, {
                'index': 0,
                'delta': <String, Object?>{},
                'finish_reason': result.finishReason,
              }, usage: result.usage);
              response.write('data: [DONE]\n\n');
            } else if (event.delta.isNotEmpty) {
              final first = !started;
              final write = first ? _writeSseChunk : _writeSseFrame;
              started = true;
              write(response, target.publicId, {
                'index': 0,
                'delta': {
                  if (first) 'role': 'assistant',
                  'content': event.delta,
                },
                'finish_reason': null,
              });
            }
          } catch (error, stack) {
            if (!finished.isCompleted) {
              finished.completeError(error, stack);
            }
          }
        },
        onError: (Object error) {
          if (!finished.isCompleted) finished.completeError(error);
        },
        onDone: () {
          if (!finished.isCompleted) finished.complete();
        },
      );
      if (heartbeatInterval > Duration.zero) {
        heartbeat = Timer.periodic(heartbeatInterval, (_) {
          // The first actual frame owns SSE headers. Earlier failures must
          // still be able to select their truthful JSON status and headers.
          if (!started || finished.isCompleted) return;
          try {
            // SSE comment frame: a dead client only surfaces on a write, at
            // which point response.done completes and cancels the upstream.
            response.write(': keep-alive\n\n');
          } catch (_) {
            // The peer is already gone.
          }
        });
      }
      await finished.future;
      await response.close();
    } catch (error) {
      if (!started) {
        // Headers are unsent until the first frame: reply truthfully.
        if (error is DecisionCallFailure) {
          _sendUpstreamError(response, error.kind.name, error.message);
        } else if (error is OmlxRequestException) {
          _sendUpstreamError(response, error.kind.name, error.message);
        } else if (error is HttpException) {
          // The client went away before the first frame.
          try {
            await response.close();
          } catch (_) {}
        } else {
          _sendError(response, 502, 'upstream_error', '上游引擎请求失败');
        }
      } else {
        // Mid-stream failure: drop the connection, never fabricate DONE.
        try {
          await response.close();
        } catch (_) {
          // The peer is already gone.
        }
      }
    } finally {
      heartbeat?.cancel();
      await subscription?.cancel();
    }
  }

  void _writeSseChunk(
    HttpResponse response,
    String publicId,
    Map<String, Object?> choice, {
    Map<String, Object?>? usage,
  }) {
    response
      ..headers.contentType = ContentType('text', 'event-stream')
      ..bufferOutput = false;
    response.write(
      'data: ${jsonEncode(sealDebugJson({
        'id': _nextCompletionId(),
        'object': 'chat.completion.chunk',
        'created': _nowSeconds(),
        'model': publicId,
        'choices': [choice],
        'usage': ?usage,
      }, projection: JevDebugProjection.llmResponse))}\n\n',
    );
  }

  void _writeSseFrame(
    HttpResponse response,
    String publicId,
    Map<String, Object?> choice, {
    Map<String, Object?>? usage,
  }) {
    // Headers are only mutable before the first frame commits them.
    response.write(
      'data: ${jsonEncode(sealDebugJson({
        'id': _nextCompletionId(),
        'object': 'chat.completion.chunk',
        'created': _nowSeconds(),
        'model': publicId,
        'choices': [choice],
        'usage': ?usage,
      }, projection: JevDebugProjection.llmResponse))}\n\n',
    );
  }

  (int, Map<String, Object?>) _upstreamError(String kind, {String? textError}) {
    // Only known local protocol errors may affect the public message. Never
    // expose an arbitrary engine error or raw response through the gateway.
    final emptyText =
        textError == TextProtocolException.emptyTextMessage ||
        textError == 'oMLX 响应无效：${TextProtocolException.emptyTextMessage}';
    final (status, type, message) = switch (kind) {
      'notReady' => (503, 'model_not_ready', '模型实例未就绪'),
      'cancelled' => (499, 'cancelled', '请求已取消'),
      'timedOut' || 'timeout' => (504, 'upstream_timeout', '上游生成超时'),
      'invalidResponse' => (
        502,
        'upstream_invalid_response',
        emptyText
            ? '上游引擎未返回非空正文；如果启用了思考，请检查输出 token 上限或关闭思考后重试。'
            : '上游引擎返回的响应无效或不完整',
      ),
      _ => (502, 'upstream_error', '上游引擎请求失败'),
    };
    return (
      status,
      {
        'error': {'message': message, 'type': type},
      },
    );
  }

  void _sendUpstreamError(
    HttpResponse response,
    String kind,
    String textError,
  ) {
    final (status, body) = _upstreamError(kind, textError: textError);
    _sendJson(response, status, body);
  }

  String _nextCompletionId() => 'chatcmpl-gmd-${++_requestCounter}';

  int _nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  void _sendJson(HttpResponse response, int status, Object body) {
    try {
      response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      unawaited(response.close().catchError((Object _) {}));
    } catch (_) {
      // The peer disconnected before the reply could be written.
    }
  }

  void _sendError(
    HttpResponse response,
    int status,
    String type,
    String message,
  ) {
    _sendJson(response, status, {
      'error': {'message': message, 'type': type},
    });
  }

  void _sendPrefillForbidden(HttpResponse response) {
    _sendJson(response, 403, {
      'error': {
        'code': 'operation_forbidden',
        'type': 'operation_forbidden',
        'message': '操作不可查询或凭证无效',
      },
    });
  }

  void _setState(PublicGatewayState state) {
    _state = state;
    _changes.add(state);
  }
}
