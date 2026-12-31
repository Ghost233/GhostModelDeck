part of 'llama_engine.dart';

class LlamaRelease {
  const LlamaRelease({
    required this.tag,
    required this.commit,
    required this.url,
    required this.sha256,
    required this.sizeBytes,
    this.artifactTag,
    this.expectedBuild,
    this.supportsSystemone = true,
    this.expectedBinaryVersion,
    this.expectedPlatform = 'Darwin arm64',
    this.installationVersionTimeout = const Duration(seconds: 10),
  });

  /// Curated release label, not an observed binary semantic version.
  final String tag;
  final String? artifactTag;
  final int? expectedBuild;

  /// Expected protocol compatibility only; never evidence of readiness.
  final bool supportsSystemone;
  final String? expectedBinaryVersion;
  final String expectedPlatform;

  /// Budget only for the managed installation's native identity command.
  /// Not a model startup, capability, request, or cancellation budget.
  final Duration installationVersionTimeout;
  String get archiveRoot => 'llama-${artifactTag ?? tag}';
  int get buildNumber {
    if (expectedBuild != null) return expectedBuild!;
    final legacy = RegExp(r'^b([0-9]+)$').firstMatch(tag);
    if (legacy == null) {
      throw const LlamaEngineException('语义发行标签必须声明实际构建号');
    }
    return int.parse(legacy.group(1)!);
  }

  final String commit;
  final Uri url;

  /// Curated managed archive digest, never the linked/extracted executable hash.
  final String sha256;
  String get targetPlatform => 'Darwin arm64';
  final int sizeBytes;
}

class LinkedLlamaInstallation {
  LinkedLlamaInstallation({
    required this.path,
    required this.version,
    required Map<String, String> fingerprints,
    this.helpOutput,
    this.familyOverride,
  }) : fingerprints = Map.unmodifiable(fingerprints);
  final String path;
  final String version;
  final Map<String, String> fingerprints;
  final String? helpOutput;
  final EngineFamily? familyOverride;
  EngineFamily get family =>
      familyOverride ??
      (version.startsWith('ghost-ane-embed ')
          ? EngineFamily.ghostAneEmbed
          : EngineFamily.llamaCpp);
  String? get sha256 => fingerprints[path];
}

class LlamaRemovalPlan {
  LlamaRemovalPlan._(
    this._owner,
    this.rootPath,
    this._inventory,
    this._markerSha256,
    List<String> files,
    this.sizeBytes,
  ) : files = List.unmodifiable(files);
  final Object _owner;
  final String rootPath;
  final String _inventory;
  final String _markerSha256;
  final List<String> files;
  final int sizeBytes;
}

Future<LinkedLlamaInstallation> inspectLinkedLlama(
  File executable,
  EngineProcessIO io,
) async {
  final path = await executable.resolveSymbolicLinks();
  final file = File(path);
  if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file ||
      (await file.stat()).mode & 0x49 == 0) {
    throw const LlamaEngineException('请选择可执行的本机 llama-server');
  }
  await for (final dependency in file.parent.list(followLinks: false)) {
    if (!dependency.path.endsWith('.dylib') &&
        !dependency.path.endsWith('.metallib')) {
      continue;
    }
    final canonical = await dependency.resolveSymbolicLinks();
    if (!canonical.startsWith('${file.parent.path}/') ||
        !await File(canonical).exists()) {
      throw const LlamaEngineException('关联引擎依赖路径越界或失效');
    }
  }

  final architecture = await io.run('/usr/bin/file', [
    '-b',
    path,
  ], timeout: const Duration(seconds: 10));
  if (architecture.exitCode != 0 ||
      !architecture.stdout.contains('Mach-O') ||
      !architecture.stdout.contains('arm64')) {
    throw const LlamaEngineException('关联引擎需要 macOS arm64 executable');
  }
  var observed = '未知版本';
  var flags = '';
  try {
    final version = await io.run(path, [
      '--version',
    ], timeout: const Duration(seconds: 10));
    if (version.exitCode == 0) {
      observed = '${version.stdout}\n${version.stderr}'.trim();
    }
    final help = await io.run(path, [
      '--help',
    ], timeout: const Duration(seconds: 10));
    if (help.exitCode == 0) flags = '${help.stdout}\n${help.stderr}';
  } catch (_) {
    // Version/help are optional metadata; the real launch reports failures.
  }
  return LinkedLlamaInstallation(
    path: path,
    version: observed,
    fingerprints: const {},
    helpOutput: flags,
  );
}

final officialLlamaRelease = LlamaRelease(
  tag: 'b11381',
  artifactTag: 'b11381',
  expectedBuild: 11381,
  expectedBinaryVersion: '0.5.0-dev',
  commit: '836d57176dc699a726c55418e4f96b8ca628e1bf',
  url: Uri.parse(
    'https://github.com/ggml-org/llama.cpp/releases/download/b11381/llama-b11381-bin-macos-arm64.tar.gz',
  ),
  sha256: 'ea92f83904a1a1d76752581acbb87c7099ae1a3ac37cc6a634b1648d707dc341',
  sizeBytes: 11925693,
);

final standardLlamaRelease = LlamaRelease(
  tag: 'v0.5.0',
  artifactTag: 'b11146',
  expectedBuild: 11146,
  expectedBinaryVersion: '0.5.0-dev',
  supportsSystemone: false,
  installationVersionTimeout: const Duration(seconds: 60),
  commit: '7fe450e19305b828c199d602c23a8337aaa1f03b',
  url: Uri.parse(
    'https://github.com/ggml-org/llama.cpp/releases/download/b11146/llama-b11146-bin-macos-arm64.tar.gz',
  ),
  sha256: '1ad3f9eff80edb9dbef4259ad564d1720612ef7eea48fa4afed0e54f5f3d5711',
  sizeBytes: 11189714,
);

final embeddingLlamaRelease = LlamaRelease(
  tag: 'b11457',
  artifactTag: 'b11457',
  expectedBuild: 11457,
  expectedBinaryVersion: '0.6.0-dev',
  supportsSystemone: false,
  installationVersionTimeout: const Duration(seconds: 60),
  commit: '5ad1c5da0ad7f6176256b823925aad19134f0263',
  url: Uri.parse(
    'https://github.com/ggml-org/llama.cpp/releases/download/b11457/llama-b11457-bin-macos-arm64.tar.gz',
  ),
  sha256: 'e234070cbde0c8b0d30f79fa08ff8246abe22c72acb752619349b8d9c46f7839',
  sizeBytes: 12007659,
);

final mainlineLlamaRelease = LlamaRelease(
  tag: 'v0.9.0',
  artifactTag: 'b12110',
  expectedBuild: 12110,
  supportsSystemone: true,
  installationVersionTimeout: const Duration(seconds: 60),
  commit: 'cd959bae99ff4bed22bef2604f45241c09bbb8c8',
  url: Uri.parse(
    'https://github.com/ggml-org/llama.cpp/releases/download/b12110/llama-b12110-bin-macos-arm64.tar.gz',
  ),
  sha256: '4f5b8de12e0b9516658ca6a5764c6ffb3d7c659c3dd538556b1413c7b4050662',
  sizeBytes: 16650691,
);

/// Facts parsed from successful native output; never inferred from a tag.
class LlamaBinaryVersion {
  const LlamaBinaryVersion(
    this.semanticVersion,
    this.build,
    this.commit,
    this.platform,
  );
  final String semanticVersion;
  final int build;
  final String commit;
  final String platform;
  static LlamaBinaryVersion? parse(String? output) {
    if (output == null) return null;
    final match = RegExp(
      r'version: ([^\s]+) \(build ([0-9]+), commit ([0-9a-f]+)\)',
    ).firstMatch(output);
    final platform = RegExp(r'for (Darwin arm64)\b').firstMatch(output);
    if (match == null || platform == null) return null;
    return LlamaBinaryVersion(
      match.group(1)!,
      int.parse(match.group(2)!),
      match.group(3)!,
      platform.group(1)!,
    );
  }
}

class EngineCommandResult {
  const EngineCommandResult(this.exitCode, this.stdout, this.stderr);
  final int exitCode;
  final String stdout;
  final String stderr;
}

abstract interface class EngineProcessIO {
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  });
  Future<EngineChild> start(String executable, List<String> arguments);
}

abstract interface class EnvironmentEngineProcessIO implements EngineProcessIO {
  Future<EngineChild> startWithEnvironment(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  });
}

abstract interface class EngineChild {
  int get pid;
  Future<int> get exitCode;
  Stream<List<int>> get stdout;
  Stream<List<int>> get stderr;
  bool kill(ProcessSignal signal);
}

class NativeEngineProcessIO implements EnvironmentEngineProcessIO {
  @override
  Future<EngineChild> start(String executable, List<String> arguments) =>
      startWithEnvironment(executable, arguments);

  @override
  Future<EngineChild> startWithEnvironment(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  }) async {
    final merged = environment == null
        ? restrictedEngineEnvironment()
        : {...restrictedEngineEnvironment(), ...environment};
    final handle = await startManagedProcess(
      executable,
      arguments,
      environment: merged,
      includeParentEnvironment: false,
      runInShell: false,
    );
    return _NativeChild(handle.process, handle.environment);
  }

  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    late EngineChild spawned;
    final result = await runManagedProcessWithStarter(
      () async {
        final child = await start(executable, arguments);
        spawned = child;
        return (
          pid: child.pid,
          exitCode: child.exitCode,
          stdout: child.stdout,
          stderr: child.stderr,
          stdin: null,
          kill: child.kill,
        );
      },
      timeout: timeout,
      gracePeriod: const Duration(seconds: 2),
      killTimeout: null,
      drainTimeout: const Duration(seconds: 2),
      allowMalformedUtf8: true,
      signalProcess: (_, signal) => spawned.kill(signal),
    );
    return EngineCommandResult(result.exitCode, result.stdout, result.stderr);
  }
}

class _NativeChild implements EngineChild {
  _NativeChild(this.process, this.environment);
  final Process process;
  final Map<String, String> environment;
  @override
  int get pid => process.pid;
  @override
  Future<int> get exitCode => process.exitCode;
  @override
  Stream<List<int>> get stdout => process.stdout;
  @override
  Stream<List<int>> get stderr => process.stderr;
  @override
  bool kill(ProcessSignal signal) => process.kill(signal);
}

/// Legacy installations earn capabilities by requests. Source installations use
/// their declared protocol support; every actual response remains validated.
enum LlamaCapability {
  choiceProbability,
  scoreProbability,
  noulScalar,
  textGeneration,
  embeddings,
}

LlamaCapability capabilityForPrimitive(DecisionPrimitive type) =>
    switch (type) {
      DecisionPrimitive.choice => LlamaCapability.choiceProbability,
      DecisionPrimitive.score => LlamaCapability.scoreProbability,
      DecisionPrimitive.noul => LlamaCapability.noulScalar,
    };

enum LlamaInstanceStatus { starting, ready, stopping, stopped, failed }

class LlamaInstance implements DecisionInstance {
  const LlamaInstance({
    required this.id,
    required this.asset,
    required this.endpoint,
    required this.status,
    this.pid,
    this.installationId,
    this.engineServiceId,
    this.processEnvironment,
    this.launchCommand,
    this.binaryVersion,
    this.binarySha256,
    this.generation = 0,
    this.activeRequests = 0,
    this.acceptingRequests = false,
    this.hasLiveProcess = false,
    this.properties = const {},
    this.lastResult,
    this.lastTextResult,
    this.lastBatchResult,
    this.typedEvidence = const {},
    this.capabilities = const {},
    this.error,
    this.decisionEndpoint,
    this.decisionSourceIdentity,
    this.decisionPid,
  });
  @override
  final String id;
  @override
  final LibraryArtifact asset;
  @override
  final Uri endpoint;
  final Uri? decisionEndpoint;
  @override
  final Map<String, Object?>? decisionSourceIdentity;
  final int? decisionPid;
  @override
  int? get maxDecisionConcurrentRequests =>
      RuntimeCapacity.fromLlamaProperties(properties)?.slotCount;
  @override
  final int? pid;
  final String? installationId;

  /// Assigned only after our process starts. Not a PID or model identifier.
  final String? engineServiceId;

  /// Exact restricted native launch environment; unknown for other I/O seams.
  final Map<String, String>? processEnvironment;

  /// Immutable command passed to this instance's successfully created process.
  @override
  final EngineLaunchCommand? launchCommand;

  /// Validated launch snapshots; not claims about a later on-disk replacement.
  final LlamaBinaryVersion? binaryVersion;
  @override
  final String? binarySha256;
  String get modelInferenceInstanceId => id;

  /// Observed, identity-checked native alias; null before props succeeds.
  @override
  String? get nativeAlias =>
      status == LlamaInstanceStatus.ready && properties['model_alias'] == id
      ? id
      : null;
  @override
  final int generation;
  final int activeRequests;
  final bool acceptingRequests;
  final bool hasLiveProcess;
  final LlamaInstanceStatus status;
  final Map<String, dynamic> properties;
  final DecisionResult? lastResult;
  final TextResult? lastTextResult;
  final DecisionBatchResult? lastBatchResult;
  final Map<DecisionPrimitive, DecisionBatchResult> typedEvidence;
  final Set<LlamaCapability> capabilities;
  @override
  bool get decisionReady =>
      status == LlamaInstanceStatus.ready &&
      acceptingRequests &&
      hasLiveProcess;
  @override
  RuntimeCapacity? get capacity =>
      RuntimeCapacity.fromLlamaProperties(properties);
  @override
  Set<RuntimeCapability> get decisionCapabilities => {
    if (capabilities.contains(LlamaCapability.choiceProbability))
      RuntimeCapability.choiceProbability,
    if (capabilities.contains(LlamaCapability.scoreProbability))
      RuntimeCapability.scoreProbability,
    if (capabilities.contains(LlamaCapability.noulScalar))
      RuntimeCapability.noulScalar,
  };
  final String? error;
}

Future<List<String>> _llamaApiKeys(List<String> arguments) async {
  final keys = <String>[];
  for (var index = 0; index < arguments.length; index++) {
    final argument = arguments[index];
    final separator = argument.indexOf('=');
    final name = (separator < 0 ? argument : argument.substring(0, separator))
        .replaceAll('_', '-');
    if (name != '--api-key' && name != '--api-key-file') continue;
    final String value;
    if (separator >= 0) {
      value = argument.substring(separator + 1);
    } else if (index + 1 < arguments.length) {
      value = arguments[++index];
    } else {
      continue; // Native argument validation reports the missing value.
    }
    if (name == '--api-key-file') {
      keys.addAll(
        (await File(value).readAsString())
            .split('\n')
            .where((line) => line.isNotEmpty && !line.startsWith('#')),
      );
      continue;
    }
    // Match llama.cpp's CSV contract, including quoted commas and doubled quotes.
    var field = '';
    var quoted = false;
    for (var offset = 0; offset < value.length; offset++) {
      final character = value[offset];
      if (character == '"') {
        if (!quoted) {
          if (field.isEmpty) {
            quoted = true;
          } else {
            field += character;
          }
        } else if (offset + 1 < value.length && value[offset + 1] == '"') {
          field += '"';
          offset++;
        } else {
          quoted = false;
        }
      } else if (character == ',' && !quoted) {
        if (field.isNotEmpty) keys.add(field);
        field = '';
      } else {
        field += character;
      }
    }
    if (field.isNotEmpty) keys.add(field);
  }
  return keys;
}

String _safeLlama(String value, List<String> apiKeys) =>
    sealDebugJson({
          'credentials': [
            for (final key in apiKeys) {'api_key': key},
          ],
          'message': value,
        })['message']
        as String;

class _Running {
  _Running(
    this.instance,
    this.child,
    this.startupCancellation,
    List<String> apiKeys, {
    required this.resolvedModelPath,
  }) : apiKeys = List.unmodifiable(apiKeys);
  final List<String> apiKeys;
  final String resolvedModelPath;
  Map<String, String> get headers => {
    if (apiKeys.isNotEmpty)
      HttpHeaders.authorizationHeader: 'Bearer ${apiKeys.first}',
  };
  String safe(String value) => _safeLlama(value, apiKeys);
  LlamaInstance instance;
  DrafterCheck? actualDrafter;
  final EngineChild child;
  int? exitCode;
  bool get hasLiveOwnedProcess => exitCode == null;
  bool stopping = false;
  final _logBuffer = BoundedTailBuffer(4096);
  String get log => _logBuffer.toString();
  void appendLogBytes(List<int> bytes) => _logBuffer.addBytes(bytes);
  final startedAt = DateTime.now();
  final startupMemory = LlamaStartupMemory();
  static final _textPreparationLine = RegExp(
    r'^ghost-ane-embed: gemma gguf text preparation: bucket_tokens=(\d+) step=(\d+)/(\d+)$',
  );
  static final _specialization = RegExp(
    r'^ghost-ane-embed: coreai prepare: specializing bucket=([1-9]\d*) bytes=[1-9]\d*$',
  );
  static final _specialized = RegExp(
    r'^ghost-ane-embed: coreai ready: bucket=([1-9]\d*) state=cached bytes=\d+ compile_ms=\d+$',
  );
  int? _lastSpecializedBucket;
  bool specializing = false;
  ({int tokens, int step, int total})? _textPreparation;
  String? get textPreparationProgress {
    final progress = _textPreparation;
    if (progress == null) {
      return specializing ? 'Core AI 设备编译 · 64 tokens' : null;
    }
    final phase = specializing ? 'Core AI 设备编译' : '准备模型';
    return '$phase · 第 ${progress.step + 1}/${progress.total + 1} 档 · ${progress.tokens} tokens';
  }

  bool observeTextPreparation(String line) {
    // Native step numbers count only the buckets after the primary graph.
    final current = _textPreparation?.tokens ?? 64;
    if (specializing &&
        _specialized.firstMatch(line)?[1] == current.toString()) {
      specializing = false;
      return true;
    }
    if (_lastSpecializedBucket != current &&
        _specialization.firstMatch(line)?[1] == current.toString()) {
      _lastSpecializedBucket = current;
      specializing = true;
      return true;
    }
    final match = _textPreparationLine.firstMatch(line);
    if (match == null) return false;
    final tokens = int.tryParse(match[1]!);
    final step = int.tryParse(match[2]!);
    final total = int.tryParse(match[3]!);
    final previous = _textPreparation;
    if (tokens == null ||
        tokens <= (previous?.tokens ?? 0) ||
        step == null ||
        step != (previous?.step ?? 0) + 1 ||
        total == null ||
        total < step ||
        (previous != null && total != previous.total)) {
      return false;
    }
    specializing = false;
    _textPreparation = (tokens: tokens, step: step, total: total);
    return true;
  }

  final active = RequestPermitPool<RequestPermit>();
  final DecisionCancellation startupCancellation;
}

enum LlamaInstallationStatus { absent, installing, installed, failed }

class LlamaEngineState {
  const LlamaEngineState({
    this.installation = LlamaInstallationStatus.absent,
    this.version,
    this.error,
    this.instances = const [],
  });
  final LlamaInstallationStatus installation;
  final String? version;
  final String? error;
  final List<LlamaInstance> instances;
}

class LlamaEngineException implements Exception {
  const LlamaEngineException(this.message);
  final String message;
  @override
  String toString() => message;
}

class LlamaRequestException extends LlamaEngineException
    implements DecisionCallFailure {
  const LlamaRequestException(
    super.message, {
    required this.kind,
    this.rawResponse,
  });
  @override
  final DecisionFailureKind kind;
  @override
  final String? rawResponse;
}

class _InstanceIdentityException extends LlamaEngineException {
  const _InstanceIdentityException(super.message);
}
