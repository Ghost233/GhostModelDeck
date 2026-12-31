import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../gateway/jev_debug.dart';
import '../storage/model_library.dart';
import 'engine_catalog.dart';
import 'ane_progress.dart';
import 'engine_runtime.dart';
import 'launch_instances.dart';
import 'llama_engine.dart';

const int defaultAneCacheCtxSize = 8192;

enum AneCacheAction {
  status('status', '查询状态', false),
  prepare('prepare', '准备缺失', true),
  rebuild('rebuild', '重编', true),
  clear('clear', '清理', true);

  const AneCacheAction(this.cliValue, this.label, this.mutating);
  final String cliValue;
  final String label;
  final bool mutating;
}

enum AneCacheBucketState {
  cached('已缓存'),
  missing('缺失'),
  invalid('无效'),
  unknown('未知');

  const AneCacheBucketState(this.label);
  final String label;

  static AneCacheBucketState parse(Object? raw) => switch (raw) {
    'cached' => AneCacheBucketState.cached,
    'missing' => AneCacheBucketState.missing,
    'invalid' => AneCacheBucketState.invalid,
    _ => AneCacheBucketState.unknown,
  };
}

enum AneCacheStatus { idle, running, ready, unsupported, failed }

class AneCacheException implements Exception {
  const AneCacheException(this.message, {this.unsupported = false});
  final String message;
  final bool unsupported;

  @override
  String toString() => message;
}

class AneCacheBucket {
  const AneCacheBucket({
    required this.tokens,
    required this.state,
    this.bytes,
    this.compiledAt,
    this.compileMs,
  });

  final int tokens;
  final AneCacheBucketState state;

  /// Verified application-managed artifact bytes; null when omitted/unknown.
  final int? bytes;

  /// Last compilation time parsed from RFC3339; null when omitted/invalid.
  final DateTime? compiledAt;

  /// Last compilation duration in milliseconds; null when omitted/invalid.
  final int? compileMs;
}

class AneCacheSnapshot {
  AneCacheSnapshot({
    required this.supported,
    required List<AneCacheBucket> buckets,
    required this.checkedAt,
    required this.ctxSize,
    this.action,
  }) : buckets = List.unmodifiable(
         [...buckets]..sort((a, b) => a.tokens.compareTo(b.tokens)),
       );

  final bool supported;
  final List<AneCacheBucket> buckets;
  final DateTime checkedAt;
  final int ctxSize;
  final AneCacheAction? action;

  int get knownByteBucketCount => buckets.where((b) => b.bytes != null).length;
  int get unknownByteBucketCount => buckets.length - knownByteBucketCount;
  bool get hasCompleteBytes =>
      buckets.isNotEmpty && unknownByteBucketCount == 0;
  bool get hasPartialBytes =>
      knownByteBucketCount > 0 && unknownByteBucketCount > 0;

  /// Sum of verified managed bytes across buckets that reported a valid count.
  /// Returns null when no bucket reported bytes (never fabricates 0).
  int? get verifiedBytes {
    if (knownByteBucketCount == 0) return null;
    var total = 0;
    for (final bucket in buckets) {
      if (bucket.bytes != null) total += bucket.bytes!;
    }
    return total;
  }

  int countOf(AneCacheBucketState state) =>
      buckets.where((b) => b.state == state).length;

  bool get allPrepared =>
      supported &&
      (action == AneCacheAction.prepare || action == AneCacheAction.rebuild) &&
      AneProgress.bucketsFor(ctxSize).every(
        (n) => buckets.any(
          (b) => b.tokens == n && b.state == AneCacheBucketState.cached,
        ),
      );

  bool get hasMissingOrInvalid => buckets.any(
    (b) =>
        b.state == AneCacheBucketState.missing ||
        b.state == AneCacheBucketState.invalid,
  );
}

class AneCacheState {
  const AneCacheState({
    this.status = AneCacheStatus.idle,
    this.activeAction,
    this.snapshot,
    this.progressLines = const [],
    this.error,
    this.ctxSize = defaultAneCacheCtxSize,
    this.cancelled = false,
  });

  final AneCacheStatus status;
  final AneCacheAction? activeAction;
  final AneCacheSnapshot? snapshot;
  final List<String> progressLines;
  final String? error;
  final int ctxSize;
  final bool cancelled;

  bool get busy => status == AneCacheStatus.running;
  bool get unsupported => status == AneCacheStatus.unsupported;
}

class AneCacheEngineOption {
  const AneCacheEngineOption({
    required this.id,
    required this.name,
    required this.executablePath,
    required this.io,
    this.version,
  });

  final String id;
  final String name;
  final String executablePath;
  final EngineProcessIO io;
  final String? version;
}

bool isGhostAneCacheEligible(LibraryArtifact asset) =>
    asset.format == 'GGUF' &&
    asset.architecture == 'gemma-embedding2' &&
    asset.files.isNotEmpty &&
    LlamaEngine.supportsGhostAneModel(asset);

bool isLiveEngineRun(EngineRun run) {
  final instance = run.instance;
  return instance.hasLiveProcess ||
      instance.status == RuntimeInstanceStatus.starting ||
      instance.status == RuntimeInstanceStatus.initializing ||
      instance.status == RuntimeInstanceStatus.ready ||
      instance.status == RuntimeInstanceStatus.stopping;
}

List<AneCacheEngineOption> ghostAneEnginesFor(EngineCatalog catalog) {
  final options = <AneCacheEngineOption>[];
  for (final entry in catalog.state.entries) {
    if (entry.family != EngineFamily.ghostAneEmbed ||
        entry.status != LlamaInstallationStatus.installed) {
      continue;
    }
    final provider = catalog.providerFor(entry.id);
    final executable = provider.executablePath;
    if (executable == null || executable.isEmpty) continue;
    options.add(
      AneCacheEngineOption(
        id: entry.id,
        name: entry.name,
        version: entry.version,
        executablePath: executable,
        io: provider.io,
      ),
    );
  }
  return options;
}

AneCacheEngineOption? preferredGhostAneEngineFor(
  EngineCatalog catalog,
  LibraryArtifact asset, {
  String? engineId,
}) {
  final options = ghostAneEnginesFor(catalog);
  if (options.isEmpty) return null;
  if (engineId != null) {
    final exact = options.where((e) => e.id == engineId).firstOrNull;
    if (exact != null) return exact;
  }
  final chosen = catalog.launchEngineFor(asset, engineId: engineId);
  if (chosen != null && chosen.family == EngineFamily.ghostAneEmbed) {
    final matched = options.where((e) => e.id == chosen.id).firstOrNull;
    if (matched != null) return matched;
  }
  return options.first;
}

Set<String> _relatedArtifactIds(
  EngineCatalog catalog,
  Iterable<String> artifactIds, {
  String? modelPath,
}) {
  final ids = artifactIds.toSet();
  final paths = <String>{
    if (modelPath != null && modelPath.isNotEmpty) modelPath,
  };
  for (final asset in catalog.library.state.artifacts) {
    if (ids.contains(asset.id)) {
      for (final file in asset.files) {
        paths.add(file.path);
        if (file.realPath.isNotEmpty) paths.add(file.realPath);
      }
    }
  }
  for (final asset in catalog.library.state.artifacts) {
    if (asset.files.any(
      (f) => paths.contains(f.path) || paths.contains(f.realPath),
    )) {
      ids.add(asset.id);
    }
  }
  return ids;
}

List<EngineRun> liveRunsForAneModel(
  EngineCatalog catalog,
  Iterable<String> artifactIds, {
  String? modelPath,
}) {
  final ids = _relatedArtifactIds(catalog, artifactIds, modelPath: modelPath);
  return catalog.runsFor(ids).where(isLiveEngineRun).toList();
}

List<LaunchInstance> referencingInstancesForAneModel(
  LaunchInstances? instances,
  EngineCatalog catalog,
  Iterable<String> artifactIds, {
  String? modelPath,
  String? excludeInstanceId,
}) {
  if (instances == null) return const [];
  final ids = _relatedArtifactIds(catalog, artifactIds, modelPath: modelPath);
  return instances.definitions
      .where((d) => d.id != excludeInstanceId && ids.contains(d.artifactId))
      .toList();
}

Future<String> resolveAneCacheModelPath(LibraryArtifact asset) async {
  if (!isGhostAneCacheEligible(asset)) {
    throw const AneCacheException('仅支持 GhostAneEmbed 的 GGUF 嵌入模型');
  }
  final files =
      asset.files
          .where(
            (f) =>
                f.path.toLowerCase().endsWith('.gguf') &&
                !f.path.split('/').last.toLowerCase().startsWith('mmproj'),
          )
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  if (files.isEmpty) throw const AneCacheException('找不到 GGUF 嵌入模型');
  final rawPath = files.first.path;
  if (!rawPath.startsWith('/')) {
    throw AneCacheException('模型路径必须为绝对路径：$rawPath');
  }
  final file = File(rawPath);
  if (await file.exists()) {
    return file.resolveSymbolicLinks();
  }
  return rawPath;
}

List<String> buildAneCacheArguments({
  required AneCacheAction action,
  required String modelPath,
  int ctxSize = defaultAneCacheCtxSize,
}) {
  if (!modelPath.startsWith('/') ||
      !modelPath.toLowerCase().endsWith('.gguf')) {
    throw AneCacheException('需要 GGUF 模型绝对路径：$modelPath');
  }
  if (ctxSize <= 0) {
    throw AneCacheException('上下文长度必须为正整数：$ctxSize');
  }
  return [
    '--coreai-cache',
    action.cliValue,
    '--model',
    modelPath,
    '--ctx-size',
    '$ctxSize',
  ];
}

final RegExp _ansiPattern = RegExp(r'\x1B\[[0-9;?]*[ -/]*[@-~]');
final RegExp _rfc3339Zone = RegExp(
  r'(?:Z|[+-]\d\d:\d\d)$',
  caseSensitive: false,
);
final RegExp _unsupportedOptionPattern = RegExp(
  r'(unknown|unrecognized|unsupported|no such)\s+(option|flag|argument)|not\s+supported',
);
final RegExp _bearerPattern = RegExp(r'\bBearer\s+\S+', caseSensitive: false);
final RegExp _secretFieldPattern = RegExp(
  r'\b(api[_-]?key|access[_-]?token|refresh[_-]?token|authorization|secret|password)\s*([:=])\s*\S+',
  caseSensitive: false,
);
final RegExp _missingConverterPattern = RegExp(
  r'missing converter|converter (?:not found|missing|unavailable)|缺少转换器',
  caseSensitive: false,
);

String redactAneCacheLine(String raw, {int maxLength = 500}) {
  final stripped = raw
      .replaceAll(_ansiPattern, '')
      .replaceAll(RegExp(r'[\x00-\x08\x0B-\x1F\x7F]'), '')
      .trim();
  if (stripped.isEmpty) return '';
  final masked = stripped
      .replaceAll(_bearerPattern, 'Bearer [redacted]')
      .replaceAllMapped(_secretFieldPattern, (m) => '${m[1]}${m[2]}[redacted]');
  final safe = sealDebugJson({'message': masked})['message'] as String;
  if (safe.length <= maxLength) return safe;
  return '${safe.substring(0, maxLength)}…';
}

bool isUnsupportedAneCacheFailure(String stdout, String stderr) {
  final lastLine = _lastNonEmptyLine(stdout);
  if (lastLine != null) {
    try {
      final decoded = jsonDecode(lastLine);
      if (decoded is Map && decoded['supported'] == false) return true;
    } on FormatException {
      // Fall through to stderr/stdout option detection.
    }
  }
  final combined = '$stderr\n$stdout'.toLowerCase();
  if (!combined.contains('coreai-cache')) return false;
  return _unsupportedOptionPattern.hasMatch(combined);
}

String? _lastNonEmptyLine(String text) {
  final lines = text.split(RegExp(r'\r?\n'));
  for (var i = lines.length - 1; i >= 0; i--) {
    final trimmed = lines[i].trim();
    if (trimmed.isNotEmpty) return trimmed;
  }
  return null;
}

AneCacheSnapshot parseAneCacheOutput(
  String stdout, {
  required int ctxSize,
  AneCacheAction? action,
  DateTime? checkedAt,
}) {
  final lastLine = _lastNonEmptyLine(stdout);
  if (lastLine == null) {
    throw const AneCacheException('引擎未返回缓存状态 JSON');
  }
  final Object? decoded;
  try {
    decoded = jsonDecode(lastLine);
  } on FormatException {
    throw const AneCacheException('引擎返回的缓存状态 JSON 无效');
  }
  if (decoded is! Map) {
    throw const AneCacheException('引擎返回的缓存状态格式无效');
  }
  final supported = decoded['supported'];
  if (supported is! bool) {
    throw const AneCacheException('缓存状态缺少有效的 supported 字段');
  }
  final now = checkedAt ?? DateTime.now();
  if (!supported) {
    return AneCacheSnapshot(
      supported: false,
      buckets: const [],
      checkedAt: now,
      ctxSize: ctxSize,
      action: action,
    );
  }
  final rawBuckets = decoded['buckets'];
  if (rawBuckets is! List) {
    throw const AneCacheException('缓存状态缺少有效的 buckets 数组');
  }
  final seenTokens = <int>{};
  final buckets = <AneCacheBucket>[];
  for (final item in rawBuckets) {
    if (item is! Map) {
      throw const AneCacheException('缓存档位条目格式无效');
    }
    final tokens = item['tokens'];
    if (tokens is! int || tokens <= 0) {
      throw const AneCacheException('缓存档位缺少有效的 tokens 数值');
    }
    if (!seenTokens.add(tokens)) {
      throw AneCacheException('缓存档位 tokens 重复：$tokens');
    }
    final state = AneCacheBucketState.parse(item['state']);
    final rawBytes = item['bytes'];
    final int? bytes = rawBytes is int && rawBytes >= 0 ? rawBytes : null;
    final rawCompiledAt = item['compiled_at'];
    DateTime? compiledAt;
    if (rawCompiledAt is String) {
      final text = rawCompiledAt.trim();
      if (text.isNotEmpty && _rfc3339Zone.hasMatch(text)) {
        compiledAt = DateTime.tryParse(text)?.toLocal();
      }
    }
    final rawCompileMs = item['compile_ms'];
    final int? compileMs =
        rawCompileMs is num && rawCompileMs.isFinite && rawCompileMs >= 0
        ? rawCompileMs.round()
        : null;
    buckets.add(
      AneCacheBucket(
        tokens: tokens,
        state: state,
        bytes: bytes,
        compiledAt: compiledAt,
        compileMs: compileMs,
      ),
    );
  }
  return AneCacheSnapshot(
    supported: true,
    buckets: buckets,
    checkedAt: now,
    ctxSize: ctxSize,
    action: action,
  );
}

class AneCacheCommandCancelled implements Exception {
  const AneCacheCommandCancelled();
  @override
  String toString() => '操作已取消';
}

class AneCacheCancellationToken {
  bool _cancelled = false;
  final _listeners = <void Function()>[];
  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final listeners = _listeners.toList();
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  void addListener(void Function() listener) {
    if (_cancelled) {
      listener();
    } else {
      _listeners.add(listener);
    }
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }
}

class _BoundedLineSplitter extends StringConversionSinkBase {
  _BoundedLineSplitter(this.onLine);
  final void Function(String line) onLine;
  static const int maxLength = 16384;
  String _pending = '';
  bool _discarding = false;

  @override
  void addSlice(String chunk, int start, int end, bool isLast) {
    add(chunk.substring(start, end));
    if (isLast) close();
  }

  @override
  void add(String chunk) {
    var start = 0;
    for (var i = 0; i <= chunk.length; i++) {
      if (i < chunk.length &&
          chunk.codeUnitAt(i) != 10 &&
          chunk.codeUnitAt(i) != 13) {
        continue;
      }
      if (!_discarding) {
        if (_pending.length + i - start > maxLength) {
          _pending = '';
          _discarding = true;
        } else {
          _pending += chunk.substring(start, i);
        }
      }
      if (i < chunk.length) {
        _flush();
        start = i + 1;
      }
    }
  }

  void _flush() {
    if (_discarding) {
      onLine('[日志行过长，已省略]');
    } else if (_pending.isNotEmpty) {
      onLine(_pending);
    }
    _pending = '';
    _discarding = false;
  }

  @override
  void close() => _flush();
}

Duration? defaultTimeoutForAneCacheAction(AneCacheAction action) =>
    switch (action) {
      AneCacheAction.status => const Duration(seconds: 30),
      AneCacheAction.clear => const Duration(seconds: 60),
      AneCacheAction.prepare || AneCacheAction.rebuild => null,
    };

Future<AneCacheSnapshot> runAneCacheCommand({
  required EngineProcessIO io,
  required String executablePath,
  required AneCacheAction action,
  required String modelPath,
  int ctxSize = defaultAneCacheCtxSize,
  Duration? timeout,
  Duration gracePeriod = const Duration(seconds: 2),
  int maxStdoutBytes = 256 * 1024,
  int maxStderrLines = 200,
  AneCacheCancellationToken? cancellation,
  void Function(String line)? onProgressLine,
}) async {
  if (executablePath.isEmpty) {
    throw const AneCacheException('未找到可用的 GhostAneEmbed 引擎路径');
  }
  final args = buildAneCacheArguments(
    action: action,
    modelPath: modelPath,
    ctxSize: ctxSize,
  );
  if (cancellation?.isCancelled == true) {
    throw const AneCacheCommandCancelled();
  }
  final child = await io.start(executablePath, args);
  final effectiveTimeout = timeout ?? defaultTimeoutForAneCacheAction(action);
  final stdoutBytes = <int>[];
  var stdoutTruncated = false;
  final stderrLines = <String>[];
  var timedOut = false;
  var terminated = false;
  Timer? timeoutTimer;
  Timer? killTimer;

  void terminate() {
    if (terminated) return;
    terminated = true;
    try {
      child.kill(ProcessSignal.sigterm);
    } catch (_) {
      // Child may have already exited.
    }
    killTimer ??= Timer(gracePeriod, () {
      try {
        child.kill(ProcessSignal.sigkill);
      } catch (_) {
        // Child may have already exited.
      }
    });
  }

  void onCancel() => terminate();
  cancellation?.addListener(onCancel);
  if (cancellation?.isCancelled == true) terminate();

  if (effectiveTimeout != null) {
    timeoutTimer = Timer(effectiveTimeout, () {
      timedOut = true;
      terminate();
    });
  }

  final stdoutDone = Completer<void>();
  final stdoutSub = child.stdout.listen(
    (chunk) {
      if (stdoutTruncated) return;
      final remaining = maxStdoutBytes - stdoutBytes.length;
      if (chunk.length <= remaining) {
        stdoutBytes.addAll(chunk);
      } else {
        stdoutBytes.addAll(chunk.take(remaining));
        stdoutTruncated = true;
      }
    },
    onDone: () {
      if (!stdoutDone.isCompleted) stdoutDone.complete();
    },
    onError: (Object _) {
      if (!stdoutDone.isCompleted) stdoutDone.complete();
    },
  );

  final stderrDone = Completer<void>();
  final stderrDecoder = const Utf8Decoder(allowMalformed: true)
      .startChunkedConversion(
        _BoundedLineSplitter((raw) {
          final safe = redactAneCacheLine(raw);
          if (safe.isEmpty) return;
          stderrLines.add(safe);
          if (stderrLines.length > maxStderrLines) {
            stderrLines.removeAt(0);
          }
          onProgressLine?.call(safe);
        }),
      );
  final stderrSub = child.stderr.listen(
    stderrDecoder.add,
    onDone: () {
      stderrDecoder.close();
      if (!stderrDone.isCompleted) stderrDone.complete();
    },
    onError: (Object _) {
      stderrDecoder.close();
      if (!stderrDone.isCompleted) stderrDone.complete();
    },
  );

  final int exitCode;
  try {
    exitCode = await child.exitCode;
  } finally {
    timeoutTimer?.cancel();
    killTimer?.cancel();
    cancellation?.removeListener(onCancel);
  }
  await Future.wait([
    stdoutDone.future.timeout(gracePeriod, onTimeout: () {}),
    stderrDone.future.timeout(gracePeriod, onTimeout: () {}),
  ]);
  await Future.wait([stdoutSub.cancel(), stderrSub.cancel()]);

  if (cancellation?.isCancelled == true) {
    throw const AneCacheCommandCancelled();
  }
  if (timedOut && effectiveTimeout != null) {
    throw AneCacheException(
      'Core AI 缓存${action.label}超时（${effectiveTimeout.inSeconds} 秒）',
    );
  }
  if (stdoutTruncated) {
    throw const AneCacheException('引擎缓存输出过大，已中止解析');
  }
  final stdoutText = utf8.decode(stdoutBytes, allowMalformed: true);
  final stderrText = stderrLines.join('\n');
  if (exitCode != 0) {
    if (isUnsupportedAneCacheFailure(stdoutText, stderrText)) {
      throw const AneCacheException(
        '当前 GhostAneEmbed 版本不支持 Core AI 缓存管理，请升级引擎；已有启动与日志诊断不受影响。',
        unsupported: true,
      );
    }
    final detail = stderrLines.isEmpty ? '退出码 $exitCode' : stderrLines.last;
    if (_missingConverterPattern.hasMatch(stderrText)) {
      throw AneCacheException(
        '当前 GhostAneEmbed 缺少转换器，无法生成缓存；请升级引擎或检查发行包（$detail）',
      );
    }
    throw AneCacheException('Core AI 缓存${action.label}失败：$detail');
  }
  return parseAneCacheOutput(stdoutText, ctxSize: ctxSize, action: action);
}

class AneCacheController extends ChangeNotifier {
  AneCacheController({
    required this.engine,
    required this.modelPath,
    this.initialCtxSize = defaultAneCacheCtxSize,
    this.hasLiveInstances,
    this.referencingInstanceCount,
    this.timeoutForAction,
    this.gracePeriod = const Duration(seconds: 2),
  }) : _state = AneCacheState(ctxSize: initialCtxSize);

  AneCacheEngineOption engine;
  final String modelPath;
  final int initialCtxSize;
  final bool Function()? hasLiveInstances;
  final int Function()? referencingInstanceCount;
  final Duration Function(AneCacheAction action)? timeoutForAction;
  final Duration gracePeriod;

  AneCacheState _state;
  AneCacheState get state => _state;

  bool get isModelRunning => hasLiveInstances?.call() ?? false;
  int get otherReferenceCount => referencingInstanceCount?.call() ?? 0;

  AneProgress? preparation;
  AneCacheCancellationToken? _activeToken;
  int _generation = 0;
  bool _disposed = false;

  void selectEngine(AneCacheEngineOption next) {
    if (_state.busy || engine.id == next.id) return;
    engine = next;
    _state = AneCacheState(ctxSize: _state.ctxSize);
    notifyListeners();
  }

  void setCtxSize(int next) {
    if (_state.busy || next <= 0 || next == _state.ctxSize) return;
    _state = AneCacheState(
      status: _state.status,
      snapshot: _state.snapshot,
      progressLines: _state.progressLines,
      error: _state.error,
      ctxSize: next,
    );
    notifyListeners();
  }

  void cancel() {
    _activeToken?.cancel();
  }

  Future<AneCacheSnapshot?> runAction(
    AneCacheAction action, {
    int? ctxSize,
    bool onlyIfUnreferenced = false,
  }) async {
    if (_disposed) return null;
    if (_state.busy) {
      throw const AneCacheException('已有缓存操作正在进行，请等待完成或先取消');
    }
    final targetCtx = ctxSize ?? _state.ctxSize;
    if (targetCtx <= 0) {
      final err = '上下文长度必须为正整数';
      _emit(
        AneCacheState(
          status: AneCacheStatus.failed,
          snapshot: _state.snapshot,
          progressLines: _state.progressLines,
          error: err,
          ctxSize: _state.ctxSize,
        ),
      );
      throw AneCacheException(err);
    }
    if (action.mutating && isModelRunning) {
      final err = '模型实例正在运行，已禁止${action.label}；请先停止相关实例。';
      _emit(
        AneCacheState(
          status: _state.snapshot == null
              ? AneCacheStatus.failed
              : AneCacheStatus.ready,
          snapshot: _state.snapshot,
          progressLines: _state.progressLines,
          error: err,
          ctxSize: targetCtx,
        ),
      );
      throw AneCacheException(err);
    }
    if (action == AneCacheAction.clear &&
        onlyIfUnreferenced &&
        otherReferenceCount > 0) {
      final err = '仍有其他实例引用此模型，已跳过清理 Core AI 缓存。';
      _emit(
        AneCacheState(
          status: _state.snapshot == null
              ? AneCacheStatus.failed
              : AneCacheStatus.ready,
          snapshot: _state.snapshot,
          progressLines: _state.progressLines,
          error: err,
          ctxSize: targetCtx,
        ),
      );
      throw AneCacheException(err);
    }

    final generation = ++_generation;
    final token = AneCacheCancellationToken();
    _activeToken = token;
    final previousSnapshot = _state.snapshot;
    final session = preparation =
        action == AneCacheAction.prepare || action == AneCacheAction.rebuild
        ? AneProgress(targetCtx, modelPath: modelPath)
        : null;
    if (session != null) {
      for (final bucket
          in previousSnapshot?.buckets ?? const <AneCacheBucket>[]) {
        final ms = bucket.compileMs;
        if (ms != null && ms > 0) {
          session.weights[bucket.tokens] = ms.toDouble();
        }
      }
      session.begin();
    }
    final progress = <String>[];
    _emit(
      AneCacheState(
        status: AneCacheStatus.running,
        activeAction: action,
        snapshot: previousSnapshot,
        progressLines: const [],
        ctxSize: targetCtx,
      ),
    );
    try {
      final snapshot = await runAneCacheCommand(
        io: engine.io,
        executablePath: engine.executablePath,
        action: action,
        modelPath: modelPath,
        ctxSize: targetCtx,
        timeout: timeoutForAction?.call(action),
        gracePeriod: gracePeriod,
        cancellation: token,
        onProgressLine: (line) {
          if (_disposed || generation != _generation) return;
          session?.observe(line, DateTime.now());
          progress.add(line);
          if (progress.length > 200) progress.removeAt(0);
          _emit(
            AneCacheState(
              status: AneCacheStatus.running,
              activeAction: action,
              snapshot: previousSnapshot,
              progressLines: List.unmodifiable(progress),
              ctxSize: targetCtx,
            ),
          );
        },
      );
      if (_disposed || generation != _generation) return null;
      _emit(
        AneCacheState(
          status: snapshot.supported
              ? AneCacheStatus.ready
              : AneCacheStatus.unsupported,
          snapshot: snapshot,
          progressLines: List.unmodifiable(progress),
          error: snapshot.supported
              ? null
              : '当前环境不支持持久缓存。请检查 macOS 27、引擎版本及 EmbeddingGemma 2 F16 GGUF 模型。',
          ctxSize: targetCtx,
        ),
      );
      return snapshot;
    } on AneCacheCommandCancelled {
      if (_disposed || generation != _generation) return null;
      _emit(
        AneCacheState(
          status: previousSnapshot == null
              ? AneCacheStatus.idle
              : AneCacheStatus.ready,
          snapshot: previousSnapshot,
          progressLines: List.unmodifiable(progress),
          error: '已取消${action.label}',
          ctxSize: targetCtx,
          cancelled: true,
        ),
      );
      return null;
    } on AneCacheException catch (error) {
      if (_disposed || generation != _generation) return null;
      _emit(
        AneCacheState(
          status: error.unsupported
              ? AneCacheStatus.unsupported
              : AneCacheStatus.failed,
          snapshot: error.unsupported ? null : previousSnapshot,
          progressLines: List.unmodifiable(progress),
          error: error.message,
          ctxSize: targetCtx,
        ),
      );
      return null;
    } catch (error) {
      if (_disposed || generation != _generation) return null;
      _emit(
        AneCacheState(
          status: AneCacheStatus.failed,
          snapshot: previousSnapshot,
          progressLines: List.unmodifiable(progress),
          error: redactAneCacheLine('Core AI 缓存${action.label}失败：$error'),
          ctxSize: targetCtx,
        ),
      );
      return null;
    } finally {
      unawaited(session?.finish());
      if (identical(_activeToken, token)) {
        preparation = null;
        _activeToken = null;
      }
    }
  }

  void _emit(AneCacheState next) {
    if (_disposed) return;
    _state = next;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    _activeToken?.cancel();
    _activeToken = null;
    super.dispose();
  }
}

class AneCacheUninstallResult {
  const AneCacheUninstallResult({
    required this.attempted,
    this.clearedPaths = const [],
    this.skippedPaths = const [],
    this.warnings = const [],
  });

  final bool attempted;
  final List<String> clearedPaths;
  final List<String> skippedPaths;
  final List<String> warnings;
}

/// Clears GhostAneEmbed-managed Core AI artifacts only when explicitly
/// requested, no live instance uses the model, and no saved instance still
/// references it.
Future<AneCacheUninstallResult> clearUnreferencedAneCacheForDeletion({
  required EngineCatalog catalog,
  required Iterable<String> artifactIds,
  required bool clearCache,
  LaunchInstances? instances,
  int ctxSize = defaultAneCacheCtxSize,
  Duration? timeout,
}) async {
  if (!clearCache) return const AneCacheUninstallResult(attempted: false);
  final idSet = artifactIds.toSet();
  final eligible = catalog.library.state.artifacts
      .where((a) => idSet.contains(a.id) && isGhostAneCacheEligible(a))
      .toList();
  if (eligible.isEmpty) {
    return const AneCacheUninstallResult(attempted: false);
  }
  final engines = ghostAneEnginesFor(catalog);
  if (engines.isEmpty) {
    return const AneCacheUninstallResult(attempted: false);
  }
  final cleared = <String>[];
  final skipped = <String>[];
  final warnings = <String>[];
  final targets = <String, LibraryArtifact>{};
  for (final asset in eligible) {
    final String modelPath;
    try {
      modelPath = await resolveAneCacheModelPath(asset);
    } on AneCacheException catch (error) {
      warnings.add('${asset.name}：${error.message}');
      continue;
    }
    targets.putIfAbsent(modelPath, () => asset);
  }
  void checkLive(LibraryArtifact asset, String modelPath) {
    final live = liveRunsForAneModel(catalog, [asset.id], modelPath: modelPath);
    if (live.isNotEmpty) {
      throw AneCacheException(
        '${asset.name} 仍有运行中实例，已禁止清理 Core AI 缓存；请先停止相关实例。',
      );
    }
  }

  targets.forEach((path, asset) => checkLive(asset, path));
  for (final MapEntry(key: modelPath, value: asset) in targets.entries) {
    checkLive(asset, modelPath);
    if (instances == null) {
      skipped.add(modelPath);
      warnings.add('${asset.name}：未提供实例引用清单，已跳过清理 Core AI 缓存。');
      continue;
    }
    final refs = referencingInstancesForAneModel(instances, catalog, [
      asset.id,
    ], modelPath: modelPath);
    if (refs.isNotEmpty) {
      skipped.add(modelPath);
      warnings.add(
        '${asset.name} 仍有 ${refs.length} 个已保存实例引用，已跳过清理 Core AI 缓存。',
      );
      continue;
    }
    final engine = preferredGhostAneEngineFor(catalog, asset) ?? engines.first;
    try {
      final result = await runAneCacheCommand(
        io: engine.io,
        executablePath: engine.executablePath,
        action: AneCacheAction.clear,
        modelPath: modelPath,
        ctxSize: ctxSize,
        timeout: timeout,
      );
      if (!result.supported) {
        skipped.add(modelPath);
        warnings.add('${asset.name}：当前 GhostAneEmbed 版本不支持 Core AI 缓存清理。');
      } else {
        cleared.add(modelPath);
      }
    } on AneCacheException catch (error) {
      skipped.add(modelPath);
      warnings.add('${asset.name}：${error.message}');
    }
  }
  return AneCacheUninstallResult(
    attempted: true,
    clearedPaths: List.unmodifiable(cleared),
    skippedPaths: List.unmodifiable(skipped),
    warnings: List.unmodifiable(warnings),
  );
}

/// Shared model-uninstallation entry point: clears unreferenced GhostAneEmbed
/// cache artifacts only when explicitly confirmed, before removing GGUF files.
Future<({DeletionResult deletion, AneCacheUninstallResult cache})>
deleteModelsWithOptionalAneCache({
  required ModelLibrary library,
  required DeletionPlan plan,
  required bool confirmed,
  required Iterable<String> artifactIds,
  required EngineCatalog? catalog,
  LaunchInstances? instances,
  bool clearCoreAiCache = false,
  int ctxSize = defaultAneCacheCtxSize,
  Duration? timeout,
}) async {
  if (!confirmed) {
    return (
      deletion: DeletionResult.cancelled,
      cache: const AneCacheUninstallResult(attempted: false),
    );
  }
  var cache = const AneCacheUninstallResult(attempted: false);
  if (clearCoreAiCache && catalog != null) {
    cache = await clearUnreferencedAneCacheForDeletion(
      catalog: catalog,
      artifactIds: artifactIds,
      clearCache: true,
      instances: instances,
      ctxSize: ctxSize,
      timeout: timeout,
    );
  }
  final deletion = await library.delete(plan, confirmed: true);
  return (deletion: deletion, cache: cache);
}
