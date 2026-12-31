import 'dart:async';
import 'dart:math';

import 'ane_progress_io.dart';

class CompilerActivity {
  DateTime? _sampled, lastActive, _baseline;
  Map<int, double> _previous = const {};
  double? cpu;
  bool quiet(DateTime now) =>
      cpu != null && now.difference(lastActive ?? _baseline!).inSeconds >= 90;
  void update(Map<int, double> times, DateTime now) {
    final dt = _sampled == null ? 0 : now.difference(_sampled!).inMilliseconds;
    final same =
        dt > 0 &&
        dt < 10000 &&
        times.isNotEmpty &&
        times.length == _previous.length &&
        times.entries.every(
          (e) => _previous.containsKey(e.key) && e.value >= _previous[e.key]!,
        );
    if (!same) {
      cpu = null;
      lastActive = null;
      _baseline = now;
    } else {
      final delta = times.entries.fold<double>(
        0,
        (v, e) => v + e.value - _previous[e.key]!,
      );
      cpu = delta * 100000 / dt;
      if (delta > 0) lastActive = now;
    }
    _previous = times;
    _sampled = now;
  }
}

class AneProgress {
  AneProgress(
    int context, {
    this.modelPath,
    this.digest,
    this.cacheDir,
    DateTime? start,
  }) : started = start ?? DateTime.now(),
       buckets = bucketsFor(context);

  static List<int> bucketsFor(int context) {
    final last = aneBuckets.indexWhere((n) => n >= context);
    return context <= 0 || last < 0
        ? aneBuckets
        : aneBuckets.sublist(0, last + 1);
  }

  final String? modelPath, digest, cacheDir;
  final DateTime started;
  final List<int> buckets;
  final completed = <int, String>{};
  final compiledMs = <int, int>{};
  final weights = <int, double>{};
  CompilerActivity activity = CompilerActivity();
  int? current, modelBytes, cacheBytes;
  DateTime? bucketStart, compileStart;
  String stage = "准备模型";
  bool get compiling => compileStart != null;
  bool get known => current != null;
  String? get phase {
    if (!known) return null;
    if (completed.length == buckets.length) return '已处理全部档位，正在确认结果';
    return '$stage · 第 ${buckets.indexOf(current!) + 1}/${buckets.length} 档 · $current tokens';
  }

  static final _event = RegExp(
    r'^ghost-ane-embed: coreai (prepare: (?:generating mlpackage|converting|specializing)|cache hit:|ready:) bucket=(\d+)(?: |$)',
  );
  static final _bytes = RegExp(r' bytes=(\d+)');
  static final _ms = RegExp(r' compile_ms=(\d+)');
  bool observe(String line, DateTime now) {
    if (_closed) return false;
    final m = _event.firstMatch(line);
    if (m == null) return false;
    final n = int.tryParse(m[2]!);
    if (n == null ||
        !buckets.contains(n) ||
        n < (current ?? 0) ||
        completed.containsKey(n)) {
      return false;
    }
    final hit = m[1] == 'cache hit:', ready = m[1] == 'ready:';
    if (ready && !line.contains(' state=cached ')) return false;
    if (compiling && current == n && !ready && !hit) return false;
    if (!hit) begin();
    if (current != n) {
      current = n;
      bucketStart = now;
      compileStart = null;
      modelBytes = null;
    }
    modelBytes = int.tryParse(_bytes.firstMatch(line)?[1] ?? '') ?? modelBytes;
    if (hit || ready) {
      completed[n] = hit ? '缓存命中' : '编译完成';
      final ms = int.tryParse(_ms.firstMatch(line)?[1] ?? '');
      if (ready && ms != null && ms > 0) compiledMs[n] = ms;
      compileStart = null;
      stage = completed[n]!;
    } else if (m[1]!.endsWith('specializing')) {
      stage = 'Core AI 设备编译';
      compileStart = now;
      activity = CompilerActivity();
      _cpuAt = null;
    } else {
      stage = m[1]!.endsWith('converting') ? '转换模型' : '生成模型包';
    }
    return true;
  }

  // Time estimates never establish success. Only the owner can signal readiness.
  ({int percent, int seconds})? estimate(DateTime now) {
    if (!compiling ||
        activity.cpu == null ||
        activity.quiet(now) ||
        !buckets.every((n) => (weights[n] ?? 0) > 0)) {
      return null;
    }
    final spent = max(0, now.difference(compileStart!).inMilliseconds);
    if (spent >= weights[current]!) return null;
    final total = buckets.fold<double>(0, (v, n) => v + weights[n]!);
    final done =
        completed.keys.fold<double>(0, (v, n) => v + weights[n]!) + spent;
    return (
      percent: min(99, (done * 100 / total).floor()),
      seconds: ((total - done) / 1000).ceil(),
    );
  }

  AneArtifacts? _store;
  Map<int, Map<String, int>> _prior = {};
  Future<void>? _loading;
  bool _closed = false, _checking = false, _measuring = false;
  DateTime? _cpuAt, _sizeAt;
  void begin() {
    if (modelPath != null) _loading ??= _load();
  }

  Future<void> _load() async {
    try {
      final store = await AneArtifacts.open(
        modelPath!,
        digest: digest,
        cacheDir: cacheDir,
      );
      if (store == null) return;
      _store = store;
      _prior = await store.samples();
      for (final e in _prior.entries) {
        final ms = e.value.values.toList();
        weights[e.key] = ms.reduce((a, b) => a + b) / ms.length;
      }
      if (!_closed) unawaited(_measure());
    } on Exception {
      /* Optional telemetry must not fail a launch. */
    }
  }

  Future<void> finish() async {
    if (_closed) return;
    _closed = true;
    if (compiledMs.isEmpty) return;
    try {
      await _loading;
      await _store?.save(_prior);
    } on Exception {
      /* Keep the engine result. */
    }
  }

  // Called by visible views. Multiple views share these rate limits.
  void sample(DateTime now) {
    if (_closed) return;
    if (compiling &&
        !_checking &&
        (_cpuAt == null || now.difference(_cpuAt!).inSeconds >= 2)) {
      _cpuAt = now;
      unawaited(_sampleCpu(activity));
    }
    if (_store != null &&
        !_measuring &&
        (_sizeAt == null || now.difference(_sizeAt!).inSeconds >= 5)) {
      unawaited(_measure());
    }
  }

  Future<void> _sampleCpu(CompilerActivity target) async {
    _checking = true;
    try {
      target.update(await sampleCompiler(), DateTime.now());
    } on Exception {
      target.update({}, DateTime.now());
    } finally {
      _checking = false;
    }
  }

  Future<void> _measure() async {
    _sizeAt = DateTime.now();
    _measuring = true;
    try {
      cacheBytes = await _store?.bytes(buckets);
    } on Exception {
      cacheBytes = null;
    } finally {
      _measuring = false;
    }
  }
}
