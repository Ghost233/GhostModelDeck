part of 'omlx_engine.dart';

class OmlxException implements Exception {
  const OmlxException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum OmlxInstallationStatus { notInstalled, installing, installed, failed }

/// Observed installer identity, not a model capability or Ready assertion.
class OmlxRuntimeIdentity {
  const OmlxRuntimeIdentity({required this.python, required this.architecture});
  final String python;
  final String architecture;
}

class OmlxReceipt {
  const OmlxReceipt({
    required this.bundleManifestSha256,
    required this.entries,
    required this.sizeBytes,
    required this.runtimeIdentity,
    this.dmgSha256,
    this.parameterRecognition,
    this.releaseLabel = '0.7.0',
    this.build = '2987',
  });
  final String releaseLabel;
  final String build;
  final String bundleManifestSha256;
  final int entries;
  final int sizeBytes;
  final String? dmgSha256;
  final OmlxRuntimeIdentity runtimeIdentity;
  // Current inspection only; help observations are never installation identity
  // or persisted rules. The receipt is published after validation and cleanup.
  final EngineParameterRecognition? parameterRecognition;
  Map<String, Object?> toJson() => {
    'release': releaseLabel,
    'build': build,
    'bundleManifestSha256': bundleManifestSha256,
    'entries': entries,
    'sizeBytes': sizeBytes,
    'dmgSha256': dmgSha256,
    'python': runtimeIdentity.python,
    'architecture': runtimeIdentity.architecture,
  };
  static OmlxReceipt fromJson(Object? value) {
    if (value is! Map ||
        value['release'] is! String ||
        value['build'] is! String ||
        (value['build'] as String).isEmpty ||
        value['bundleManifestSha256'] is! String ||
        !RegExp(r'^[a-f0-9]{64}$')
            .hasMatch(value['bundleManifestSha256'] as String) ||
        value['entries'] is! int ||
        (value['entries'] as int) <= 0 ||
        value['sizeBytes'] is! int ||
        (value['sizeBytes'] as int) <= 0 ||
        value['python'] is! String ||
        value['architecture'] != 'arm64' ||
        (value['dmgSha256'] != null && value['dmgSha256'] is! String)) {
      throw const OmlxException('oMLX 安装收据无效');
    }
    return OmlxReceipt(
      releaseLabel: value['release'] as String,
      build: value['build'] as String,
      bundleManifestSha256: value['bundleManifestSha256'] as String,
      entries: value['entries'] as int,
      sizeBytes: value['sizeBytes'] as int,
      runtimeIdentity: OmlxRuntimeIdentity(
        python: value['python'] as String,
        architecture: 'arm64',
      ),
      dmgSha256: value['dmgSha256'] as String?,
    );
  }
}

class OmlxState {
  const OmlxState({
    required this.status,
    this.receipt,
    this.error,
    this.residualDirectory,
    this.ownedDevice,
  });
  final OmlxInstallationStatus status;
  final OmlxReceipt? receipt;
  final String? error;

  /// Retained on cleanup failure. Never advertised as removable/installed.
  final String? residualDirectory;
  final String? ownedDevice;
}

class OmlxRemovalPlan {
  OmlxRemovalPlan._(this._owner, this.receipt, this.bundlePath, this._snapshot);
  final Object _owner;
  final OmlxReceipt receipt;
  final String bundlePath;
  final String _snapshot;
  int get sizeBytes => receipt.sizeBytes;
}

/// Injectable adapters are only process and artifact HTTP I/O, not business rules.
abstract interface class OmlxProcessIO {
  Future<ProcessResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
    String? workingDirectory,
    Map<String, String> environment = const {},
    String? input,
  });
  Future<void> download(Uri url, File destination);
}

abstract interface class OmlxProgressiveDownload {
  Future<void> downloadWithProgress(
    Uri url,
    File destination, {
    required DecisionCancellation cancellation,
    required void Function(int bytes) onProgress,
  });
}

class NativeOmlxProcessIO implements OmlxProcessIO, OmlxProgressiveDownload {
  @override
  Future<ProcessResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
    String? workingDirectory,
    Map<String, String> environment = const {},
    String? input,
  }) async {
    try {
      final result = await runManagedProcess(
        executable,
        arguments,
        timeout: timeout,
        workingDirectory: workingDirectory,
        environment: {
          'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
          'LC_ALL': 'C',
          ...environment,
        },
        includeParentEnvironment: false,
        stdinText: input,
        gracePeriod: Duration.zero,
        killTimeout: null,
        drainTimeout: const Duration(seconds: 2),
        allowMalformedUtf8: true,
      );
      return ProcessResult(
        result.pid,
        result.exitCode,
        result.stdout,
        result.stderr,
      );
    } catch (_) {
      // A failed stdin write/close or decode owns the child just as a timeout does.
      // Kill and collect before the installation operation can release admission.
      throw const OmlxException('oMLX 原生检查失败或超时，子进程已回收');
    }
  }

  @override
  Future<void> download(Uri url, File destination) => downloadWithProgress(
    url,
    destination,
    cancellation: DecisionCancellation(),
    onProgress: (_) {},
  );

  @override
  Future<void> downloadWithProgress(
    Uri url,
    File destination, {
    required DecisionCancellation cancellation,
    required void Function(int bytes) onProgress,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 60);
    final remove = cancellation.listen(() => client.close(force: true));
    try {
      if (cancellation.isCancelled) throw const OmlxException('oMLX 下载已取消');
      final request = await client.getUrl(url);
      final response = await request.close().timeout(
        const Duration(seconds: 60),
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw const OmlxException('oMLX 官方分发下载失败');
      }
      final sink = destination.openWrite();
      try {
        var received = 0;
        final clock = Stopwatch()..start();
        await for (final bytes in response.timeout(
          const Duration(seconds: 60),
        )) {
          if (cancellation.isCancelled) throw const OmlxException('oMLX 下载已取消');
          received += bytes.length;
          sink.add(bytes);
          if (received == bytes.length || clock.elapsedMilliseconds >= 100) {
            onProgress(received);
            clock.reset();
          }
        }
        await sink.flush();
        onProgress(received);
      } finally {
        await sink.close();
      }
    } finally {
      remove();
      client.close(force: true);
    }
  }
}

class _Manifest {
  const _Manifest(this.digest, this.entries, this.bytes);
  final String digest;
  final int entries;
  final int bytes;
}

/// Injectable seam for launching the owned front-end `serve` process. The
/// production adapter uses Process.start; tests hand out boundary doubles.
abstract class OmlxPoolIO {
  Future<OmlxPoolChild> start(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String> environment = const {},
  });
}

abstract class OmlxPoolChild {
  int get pid;
  Future<int> get exitCode;
  Stream<List<int>> get stdout;
  Stream<List<int>> get stderr;
  void kill([ProcessSignal signal = ProcessSignal.sigterm]);
}

class _NativeOmlxPoolChild implements OmlxPoolChild {
  _NativeOmlxPoolChild(this._process);
  final Process _process;
  @override
  int get pid => _process.pid;
  @override
  Future<int> get exitCode => _process.exitCode;
  @override
  Stream<List<int>> get stdout => _process.stdout;
  @override
  Stream<List<int>> get stderr => _process.stderr;
  @override
  void kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _process.kill(signal);
}

class NativeOmlxPoolIO implements OmlxPoolIO {
  const NativeOmlxPoolIO();
  @override
  Future<OmlxPoolChild> start(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String> environment = const {},
  }) async {
    final handle = await startManagedProcess(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: false,
      runInShell: false,
    );
    return _NativeOmlxPoolChild(handle.process);
  }
}

/// Last path segment after the final separator (model id from its directory).
String _baseName(String path) => path.substring(path.lastIndexOf('/') + 1);

/// Everything before the final separator (the owning model directory).
String _dirName(String path) => path.substring(0, path.lastIndexOf('/'));

/// Request-facing failures of the owned pool. [notReady] is a fence verdict,
/// never a hidden retry or background load.
enum OmlxRequestKind {
  notReady,
  cancelled,
  serviceFailed,
  invalidResponse,
  timeout,
}

class OmlxRequestException implements Exception {
  const OmlxRequestException(this.kind, this.message);
  final OmlxRequestKind kind;
  final String message;
  @override
  String toString() => message;
}

/// Owns the native oMLX installation, its exact validation lifecycle, and the
/// owned front-end model pool: one supervised serve process per generation,
/// pin-only enablement, fenced routing, and exact stop/recycle semantics.

final class _OmlxRun {
  _OmlxRun({
    required this.id,
    required this.artifactId,
    required this.modelId,
    required this.directory,
    required this.filePaths,
    required this.pool,
    this.launchInstanceId,
    this.launchRevision,
    this.temporaryTest = false,
  });

  final String? launchInstanceId;
  final int? launchRevision;
  final bool temporaryTest;
  final String id;
  final String artifactId;
  final String modelId;
  final String directory;
  final Set<String> filePaths;
  final _OmlxPool pool;
  final RequestPermitPool<_OmlxInFlight> inFlight =
      RequestPermitPool<_OmlxInFlight>();
  RuntimeInstanceStatus status = RuntimeInstanceStatus.starting;
  bool acceptingRequests = false;
  bool hasLiveProcess = true;
  bool unloadPending = false;
  String? error;

  RuntimeInstance snapshot() => RuntimeInstance(
    id: id,
    artifactId: artifactId,
    status: status,
    generation: pool.generation,
    launchInstanceId: launchInstanceId,
    launchRevision: launchRevision,
    temporaryTest: temporaryTest,
    activeRequests: inFlight.length,
    acceptingRequests: acceptingRequests,
    hasLiveProcess: hasLiveProcess,
    capabilities: status == RuntimeInstanceStatus.ready
        ? const {RuntimeCapability.textGeneration}
        : const {},
    error: error,
  );
}

/// One owned front-end serve process plus its admin session. The
/// [redact] projection is applied before any service text reaches an
/// error message so credentials never leak.
final class _OmlxPool {
  _OmlxPool({
    required this.generation,
    required this.command,
    required this.child,
    required this.base,
    required this.port,
    required this.apiKey,
    required this.signingSecret,
    required this.client,
  });

  final int generation;
  final EngineLaunchCommand command;
  final OmlxPoolChild child;
  final Directory base;
  final int port;
  final String apiKey;
  final String signingSecret;
  final HttpClient client;
  final Set<HttpClientRequest> loadRequests = <HttpClientRequest>{};
  String? cookie;
  bool dead = false;
  bool retired = false;

  /// Aborts only the model loads in flight; the client stays usable for the
  /// unloads that the recycle performs next.
  void abortLoads() {
    for (final request in loadRequests.toList()) {
      try {
        request.abort();
      } catch (_) {
        // Aborting an already finished request is harmless.
      }
    }
  }

  Uri uri(String path) => Uri.parse('http://127.0.0.1:$port$path');

  String redact(String text) =>
      text.replaceAll(apiKey, '***').replaceAll(signingSecret, '***');
}

/// In-flight request handle: stop/recycle cancellation and admission
/// cancellation both flow through [cancel]; [abort] is wired to the live
/// HTTP request as soon as it exists.
final class _OmlxInFlight {
  void Function()? abort;
  OmlxRequestException? terminal;
  final Completer<void> done = Completer<void>();

  bool get cancelled => terminal != null;

  void cancel(OmlxRequestException reason) {
    if (terminal != null) return;
    terminal = reason;
    try {
      abort?.call();
    } catch (_) {
      // Aborting a closed request is harmless.
    }
  }
}
