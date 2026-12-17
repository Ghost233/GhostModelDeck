part of 'splash_engine.dart';

class SplashEngineException implements Exception {
  const SplashEngineException(this.message);
  final String message;
  @override
  String toString() => message;
}

class SplashRequestException extends SplashEngineException
    implements DecisionCallFailure {
  const SplashRequestException(
    super.message, {
    required this.kind,
    this.rawResponse,
  });
  @override
  final DecisionFailureKind kind;
  @override
  final String? rawResponse;
}

enum SplashInstallationKind { source, packaged }

class SplashInstallation {
  SplashInstallation({
    required this.kind,
    required this.root,
    required this.python,
    required this.moduleRoot,
    required this.nativeBinary,
    required this.observedVersion,
    required this.pythonVersion,
    required this.pythonPrefix,
    required this.help,
    this.helpError,
    this.verified = false,
    this.supportsSystemone = false,
    required Map<String, String> fingerprints,
  }) : fingerprints = Map.unmodifiable(fingerprints);

  final SplashInstallationKind kind;
  final Directory root;
  final File python;
  final Directory moduleRoot;
  final File nativeBinary;
  final String observedVersion;
  final String pythonVersion;
  final String pythonPrefix;
  final bool supportsSystemone;
  final String help;
  final String? helpError;
  // Current I/O observation only; never restored from JSON.
  final bool verified;
  final Map<String, String> fingerprints;

  EngineParameterRecognition get recognition => helpError != null
      ? EngineParameterRecognition.builtIn(
          family: EngineFamily.splash,
          version: observedVersion,
          executablePath: python.path,
          contentFingerprint: sha256
              .convert(utf8.encode(jsonEncode(fingerprints)))
              .toString(),
          notice: helpError,
        )
      : EngineParameterRecognition.fromHelp(
          help,
          family: EngineFamily.splash,
          version: observedVersion,
          executablePath: python.path,
          contentFingerprint: sha256
              .convert(utf8.encode(jsonEncode(fingerprints)))
              .toString(),
        );

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    'root': root.path,
    'python': python.path,
    'module_root': moduleRoot.path,
    'native_binary': nativeBinary.path,
    'observed_version': observedVersion,
    'python_version': pythonVersion,
    'python_prefix': pythonPrefix,
    'supports_systemone': supportsSystemone,
    'help': help,
    'help_error': helpError,
    'fingerprints': fingerprints,
  };

  factory SplashInstallation.fromJson(Object? value) {
    final row = _object(value, 'Splash installation');
    if (row.containsKey('supports_systemone') &&
        row['supports_systemone'] is! bool) {
      throw const FormatException('Splash 原生接口声明无效');
    }
    final kind = switch (row['kind']) {
      'source' => SplashInstallationKind.source,
      'packaged' => SplashInstallationKind.packaged,
      _ => throw const FormatException('Splash installation kind无效'),
    };
    final hashes = _hashes(row['fingerprints'], allowEmpty: true);
    final root = _path(row['root']);
    final python = _path(row['python']);
    final native = _path(row['native_binary']);
    if (_path(row['module_root']) != root ||
        python !=
            '$root/${kind == SplashInstallationKind.source ? '.venv/bin/python' : 'python/bin/python3'}' ||
        native !=
            '$root/${kind == SplashInstallationKind.source ? 'build/splash' : 'engine/splash'}') {
      throw const FormatException('Splash source/Python/native身份不完整或路径不符');
    }
    return SplashInstallation(
      kind: kind,
      root: Directory(_path(row['root'])),
      python: File(_path(row['python'])),
      moduleRoot: Directory(_path(row['module_root'])),
      nativeBinary: File(native),
      observedVersion: _string(row['observed_version']),
      pythonVersion: _string(row['python_version']),
      pythonPrefix: _path(row['python_prefix']),
      supportsSystemone: row['supports_systemone'] == true,
      help: _string(row['help'], empty: true),
      helpError: row['help_error'] == null ? null : _string(row['help_error']),
      fingerprints: hashes,
    );
  }
}

class SplashModelBinding {
  SplashModelBinding({
    required this.artifactId,
    required this.assembly,
    required this.tokenizer,
    required this.nativeModel,
    String? assemblyModel,
    required this.family,
    required this.targetFormat,
    required Map<String, String> sourceHashes,
    required Map<String, int> sourceSizes,
    required Map<String, String> roles,
  }) : assemblyModel = assemblyModel ?? nativeModel,
       sourceHashes = Map.unmodifiable(sourceHashes),
       sourceSizes = Map.unmodifiable(sourceSizes),
       roles = Map.unmodifiable(roles);

  final String artifactId;
  final Directory assembly;
  final Directory tokenizer;
  final String nativeModel;
  final String assemblyModel;
  final String family;
  final String targetFormat;
  final Map<String, String> sourceHashes;
  final Map<String, int> sourceSizes;
  final Map<String, String> roles;
  bool get hasVision => roles.keys.any((role) => role.startsWith('vision/'));

  Map<String, Object?> toJson() => {
    'artifact_id': artifactId,
    'assembly': assembly.path,
    'tokenizer': tokenizer.path,
    'native_model': nativeModel,
    'assembly_model': assemblyModel,
    'family': family,
    'target_format': targetFormat,
    'source_hashes': sourceHashes,
    'source_sizes': sourceSizes,
    'roles': roles,
  };

  factory SplashModelBinding.fromJson(Object? value) {
    final row = _object(value, 'Splash binding');
    final format = _string(row['target_format']);
    if (!['gguf', 'mlx-affine'].contains(format)) {
      throw const FormatException('Splash target format无效');
    }
    final hashes = _hashes(row['source_hashes']);
    final sizes = <String, int>{};
    for (final entry in _object(row['source_sizes'], 'Splash sizes').entries) {
      if (!hashes.containsKey(entry.key) ||
          entry.value is! int ||
          (entry.value as int) < 0) {
        throw const FormatException('Splash source size无效');
      }
      sizes[entry.key] = entry.value as int;
    }
    if (sizes.length != hashes.length) {
      throw const FormatException('Splash source sizes不完整');
    }
    final roles = <String, String>{};
    for (final entry in _object(row['roles'], 'Splash roles').entries) {
      if (entry.key.startsWith('/') || entry.key.split('/').contains('..')) {
        throw const FormatException('Splash role无效');
      }
      final path = _path(entry.value);
      if (!hashes.containsKey(path)) {
        throw const FormatException('Splash role身份缺失');
      }
      roles[entry.key] = path;
    }
    if (!roles.containsKey('model.json') ||
        (roles.keys.any((p) => p.startsWith('draft/')) &&
            (!roles.containsKey('draft/config.json') ||
                !roles.keys.any(
                  (p) =>
                      p.startsWith('draft/') &&
                      (p.endsWith('.safetensors') || p.endsWith('.gguf')),
                ))) ||
        !roles.containsKey('config.json') ||
        !roles.keys.any((p) => p.startsWith('target/')) ||
        !roles.keys.any((p) => p.startsWith('tokenizer/'))) {
      throw const FormatException('Splash binding不完整');
    }
    return SplashModelBinding(
      artifactId: _string(row['artifact_id']),
      assembly: Directory(_path(row['assembly'])),
      tokenizer: Directory(_path(row['tokenizer'])),
      nativeModel: _string(row['native_model']),
      assemblyModel: _string(row['assembly_model'] ?? row['native_model']),
      family: _string(row['family']),
      targetFormat: format,
      sourceHashes: hashes,
      sourceSizes: sizes,
      roles: roles,
    );
  }
}

abstract interface class SplashProcessIO implements EngineProcessIO {
  Future<bool> groupAlive(int ownedParentPid);
  Future<void> signalOwnedGroup(int ownedParentPid, ProcessSignal signal);
}

class NativeSplashProcessIO extends NativeEngineProcessIO
    implements SplashProcessIO {
  final _groups = OwnedProcessGroupRegistry();

  @override
  Future<EngineChild> start(String executable, List<String> arguments) async {
    final child = await super.start(executable, arguments);
    if (arguments.any(
      (argument) =>
          argument.startsWith('# Ghost Model Deck Splash owned group\n'),
    )) {
      _groups.track(child.pid);
    }
    return child;
  }

  @override
  Future<bool> groupAlive(int ownedParentPid) async {
    try {
      return await _groups.isAlive(ownedParentPid);
    } on StateError catch (error) {
      throw SplashEngineException(error.message);
    }
  }

  @override
  Future<void> signalOwnedGroup(
    int ownedParentPid,
    ProcessSignal signal,
  ) async {
    try {
      await _groups.signal(ownedParentPid, signal);
    } on StateError catch (error) {
      throw SplashEngineException(error.message);
    }
  }
}

class SplashEngineState {
  SplashEngineState({
    required this.installation,
    required this.recognition,
    required List<RuntimeInstance> instances,
    this.error,
  }) : instances = List.unmodifiable(instances);
  final LlamaInstallationStatus installation;
  final EngineParameterRecognition recognition;
  final List<RuntimeInstance> instances;
  final String? error;
}

List<String> _splashApiKeys(List<String> arguments) {
  final keys = <String>[];
  for (var index = 0; index < arguments.length; index++) {
    final argument = arguments[index];
    final separator = argument.indexOf('=');
    final name = separator < 0 ? argument : argument.substring(0, separator);
    // argparse accepts an unambiguous long-option prefix.
    if (!name.startsWith('--') ||
        name.length <= 2 ||
        !'--api-key'.startsWith(name)) {
      continue;
    }
    if (separator >= 0) {
      keys.add(argument.substring(separator + 1));
    } else if (index + 1 < arguments.length) {
      keys.add(arguments[++index]);
    }
  }
  return List.unmodifiable(keys);
}

class _SharedSplashPreparation {
  _SharedSplashPreparation(this.future, this.cancellation);
  final Future<SplashModelBinding> future;
  final DecisionCancellation cancellation;
  int waiters = 0;
}

class _SplashRun {
  _SplashRun(
    this.id,
    this.binding,
    this.command,
    this.generation,
    this.endpoint,
    this.version,
    this.asset,
    this.supportsSystemone,
    this.binarySha256,
    this.recognition,
  ) : apiKeys = _splashApiKeys(command.arguments);
  final EngineParameterRecognition recognition;
  final List<String> apiKeys;
  String? get apiKey => apiKeys.lastOrNull;
  Map<String, String> get headers => {
    if (apiKey != null) HttpHeaders.authorizationHeader: 'Bearer $apiKey',
  };
  String safe(String value) =>
      sealDebugJson({
            'credentials': [
              for (final key in apiKeys) {'api_key': key},
            ],
            'message': value,
          })['message']
          as String;
  DrafterCheck? actualDrafter;
  String? compactStatus;
  bool temporaryTest = false;
  String? launchInstanceId;
  int? launchRevision;
  final String id;
  final LibraryArtifact asset;
  final bool supportsSystemone;
  final String? binarySha256;
  RuntimeCapacity? capacity;
  bool textGeneration = true;
  int? inferenceConcurrency;
  List<String>? inputModalities;
  final SplashModelBinding binding;
  final EngineLaunchCommand command;
  final int generation;
  final Uri endpoint;
  final String version;
  EngineChild? child;
  int? exit;
  String? serverId;
  int? transportEpoch;
  String? responseModel;
  String? error;
  RuntimeInstanceStatus status = RuntimeInstanceStatus.starting;
  bool groupLive = false;
  final cancellation = DecisionCancellation();
  final requests = RequestPermitPool<RequestPermit>();
  final stderr = BoundedTailBuffer(65536);
  final stopping = SingleFlightOperation(cacheSuccess: false);

  void appendStderr(List<int> bytes) => stderr.addBytes(bytes);

  RuntimeInstance snapshot() => RuntimeInstance(
    id: id,
    artifactId: binding.artifactId,
    status: status,
    generation: generation,
    activeRequests: requests.length,
    acceptingRequests:
        status == RuntimeInstanceStatus.ready && !cancellation.isCancelled,
    hasLiveProcess: groupLive,
    temporaryTest: temporaryTest,
    launchInstanceId: launchInstanceId,
    launchRevision: launchRevision,
    capacity: status == RuntimeInstanceStatus.ready ? capacity : null,
    inferenceConcurrency: inferenceConcurrency,
    inputModalities: status == RuntimeInstanceStatus.ready
        ? inputModalities
        : null,
    capabilities: status == RuntimeInstanceStatus.ready
        ? {
            if (textGeneration) RuntimeCapability.textGeneration,
            if (supportsSystemone) ...{
              RuntimeCapability.choiceProbability,
              RuntimeCapability.scoreProbability,
              RuntimeCapability.noulScalar,
            },
          }
        : {},
    error: error == null ? null : safe(error!),
  );
}

class _SplashDecisionInstance implements DecisionInstance {
  _SplashDecisionInstance(this.run);
  final _SplashRun run;
  @override
  String get id => run.id;
  @override
  LibraryArtifact get asset => run.asset;
  @override
  Uri get endpoint => run.endpoint;
  @override
  int? get pid => run.child?.pid;
  @override
  int get generation => run.generation;
  @override
  bool get decisionReady =>
      run.snapshot().acceptingRequests &&
      run.supportsSystemone &&
      run.groupLive;
  @override
  Set<RuntimeCapability> get decisionCapabilities =>
      run.snapshot().capabilities;
  @override
  RuntimeCapacity? get capacity => run.capacity;
  @override
  int? get maxDecisionConcurrentRequests => run.capacity?.slotCount;
  @override
  String? get binarySha256 => run.binarySha256;
  @override
  String? get nativeAlias => run.responseModel;
  @override
  Map<String, Object?> get decisionSourceIdentity => {
    'kind': 'native_systemone',
    'family': 'splash',
    'native_model': run.binding.nativeModel,
    'endpoint': run.endpoint.resolve('/v1/systemone').toString(),
  };
  @override
  EngineLaunchCommand get launchCommand => run.command;
}

class _SplashBudget {
  _SplashBudget(Duration limit, this.cancellation)
    : _inner = RequestBudget(
        limit > Duration.zero ? limit : Duration.zero,
        cancellation: cancellation,
      );

  final RequestBudget _inner;
  final DecisionCancellation cancellation;

  bool get timedOut => _inner.timedOut;

  Duration get remaining {
    try {
      return _inner.remaining;
    } on LocalHttpException {
      throw terminal;
    }
  }

  SplashRequestException get terminal => SplashRequestException(
    timedOut ? 'Splash请求超时' : 'Splash请求已取消',
    kind: timedOut
        ? DecisionFailureKind.timedOut
        : DecisionFailureKind.cancelled,
  );

  Future<T> wait<T>(Future<T> Function() operation) async {
    try {
      return await _inner.wait(operation);
    } on LocalHttpException {
      throw terminal;
    } on TimeoutException {
      throw terminal;
    } catch (error) {
      if (cancellation.isCancelled) throw terminal;
      rethrow;
    }
  }

  void close() => _inner.close();
}

class _SplashLoading implements Exception {
  const _SplashLoading();
}

Map<String, Object?> _object(Object? value, String label) {
  if (value is! Map || value.keys.any((key) => key is! String)) {
    throw FormatException('$label对象无效');
  }
  return Map<String, Object?>.from(value);
}

String _string(Object? value, {bool empty = false}) {
  if (value is! String || (!empty && value.isEmpty)) {
    throw const FormatException('Splash字符串无效');
  }
  return value;
}

String _path(Object? value) {
  final path = _string(value);
  if (!path.startsWith('/') || path.contains('\u0000')) {
    throw const FormatException('Splash路径无效');
  }
  return path;
}

Map<String, String> _hashes(Object? value, {bool allowEmpty = false}) {
  final result = <String, String>{};
  for (final entry in _object(value, 'Splash hashes').entries) {
    final hash = _string(entry.value);
    if (!RegExp(r'^(?:[a-f0-9]{40}|[a-f0-9]{64})$').hasMatch(hash)) {
      throw const FormatException('Splash内容指纹无效');
    }
    result[_path(entry.key)] = hash;
  }
  if (result.isEmpty && !allowEmpty) throw const FormatException('Splash身份为空');
  return result;
}

SplashRequestException _requestError(
  Object error, {
  bool timedOut = false,
  bool cancelled = false,
}) {
  if (error is SplashRequestException) return error;
  if (error is LocalHttpException) {
    if (timedOut || error.kind == LocalHttpFailureKind.timedOut) {
      return const SplashRequestException(
        'Splash请求超时',
        kind: DecisionFailureKind.timedOut,
      );
    }
    if (cancelled || error.kind == LocalHttpFailureKind.cancelled) {
      return const SplashRequestException(
        'Splash请求已取消',
        kind: DecisionFailureKind.cancelled,
      );
    }
    return SplashRequestException(
      error.message,
      kind:
          error.kind == LocalHttpFailureKind.responseTooLarge ||
              error.kind == LocalHttpFailureKind.invalidUtf8 ||
              error.kind == LocalHttpFailureKind.invalidContentType
          ? DecisionFailureKind.invalidResponse
          : DecisionFailureKind.failed,
    );
  }
  if (timedOut || error is TimeoutException) {
    return const SplashRequestException(
      'Splash请求超时',
      kind: DecisionFailureKind.timedOut,
    );
  }
  if (cancelled) {
    return const SplashRequestException(
      'Splash请求已取消',
      kind: DecisionFailureKind.cancelled,
    );
  }
  return SplashRequestException(
    '$error',
    kind:
        error is TextProtocolException ||
            error is DecisionProtocolException ||
            error is FormatException
        ? DecisionFailureKind.invalidResponse
        : DecisionFailureKind.failed,
  );
}
