import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'engine_runtime.dart';
import 'launch_instances.dart';
import 'runtime_memory.dart';
import 'runtime_monitor.dart';
import 'engine_labels.dart';

class MonitorTarget {
  const MonitorTarget({
    required this.id,
    required this.name,
    required this.publicName,
    required this.status,
    this.run,
    this.source,
    this.engineName = '—',
    this.configuredConcurrency,
  });
  final String id;
  final String name;
  final String publicName;
  final String status;
  final RuntimeInstance? run;
  final RuntimeMonitorSource? source;
  final String engineName;
  final int? configuredConcurrency;
  String get identity => '$id/${run?.id}/${run?.generation}';
}

/// Recent changes, ordered by observation (not evenly spaced time buckets).
typedef MonitorSample = ({
  DateTime time,
  int? running,
  int? queued,
  double? prefill,
  double? decode,
  int? memory,
});

class MonitorReading {
  static const historyLimit = 32;
  MonitorReading(
    this.target, {
    this.telemetry,
    this.lastTelemetry,
    this.error,
    this.stale = false,
    this.updatedAt,
    this.minutePrefillPerSecond,
    this.minuteDecodePerSecond,
    this.history = const [],
  });
  final MonitorTarget target;
  final RuntimeTelemetry? telemetry;

  /// Last successful counters for display and the next delta. Failed reads add no samples.
  final RuntimeTelemetry? lastTelemetry;
  RuntimeTelemetry? get displayTelemetry => telemetry ?? lastTelemetry;
  final String? error;
  final bool stale;
  final DateTime? updatedAt;
  final double? minutePrefillPerSecond;
  final double? minuteDecodePerSecond;
  final List<MonitorSample> history;
}

class RuntimeMonitorController extends ChangeNotifier {
  RuntimeMonitorController({
    required this.targets,
    this.interval = const Duration(seconds: 1),
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;
  factory RuntimeMonitorController.forInstances(LaunchInstances instances) =>
      RuntimeMonitorController(
        targets: () {
          final running = <String, (EngineRuntime, RuntimeInstance)>{};
          for (final runtime in instances.catalog.runtimes) {
            for (final run in runtime.runtimeInstances) {
              if (run.launchInstanceId != null && run.hasLiveProcess) {
                running.putIfAbsent(
                  run.launchInstanceId!,
                  () => (runtime, run),
                );
              }
            }
          }
          return [
            for (final definition in instances.definitions)
              if (running.containsKey(definition.id) ||
                  instances.isStarting(definition.id))
                (() {
                  final owner = running[definition.id]?.$1;
                  final run = running[definition.id]?.$2;
                  final status = run == null
                      ? instances.isStarting(definition.id)
                            ? '启动中'
                            : instances.missingReason(definition) ?? '已保存'
                      : switch (run.status) {
                          RuntimeInstanceStatus.starting => '启动中',
                          RuntimeInstanceStatus.initializing => '初始化中',
                          RuntimeInstanceStatus.ready => '运行中',
                          RuntimeInstanceStatus.stopping => '停止中',
                          RuntimeInstanceStatus.stopped => '已停止',
                          RuntimeInstanceStatus.failed => '失败',
                        };
                  return MonitorTarget(
                    id: definition.id,
                    name: definition.name,
                    publicName: definition.publicName,
                    status: status,
                    run: run,
                    engineName: instances.runningOrigin(definition.id) == null
                        ? '—'
                        : engineDisplayName(
                            instances.runningOrigin(definition.id)!,
                          ),
                    configuredConcurrency:
                        run?.launchRevision == definition.revision
                        ? definition.configuration.inferenceConcurrency
                        : null,
                    source: owner is RuntimeMonitorSource
                        ? owner as RuntimeMonitorSource
                        : null,
                  );
                })(),
          ];
        },
      );

  static const pageSize = 20;
  static const minuteSampleLimit = 64;
  final List<MonitorTarget> Function() targets;
  final Duration interval;
  final DateTime Function() now;
  final _windows = <String, _MinuteWindows>{};
  int get bufferedSampleCount => _windows.values.fold(
    0,
    (sum, window) =>
        sum + window.prefill.sampleCount + window.decode.sampleCount,
  );
  final _readings = <String, MonitorReading>{};
  List<MonitorTarget> _targets = [];
  List<MonitorTarget> _cachedAllTargets = const [];
  List<MonitorReading> _cachedReadings = const [];
  List<MonitorTarget> get allTargets => _cachedAllTargets;
  List<MonitorReading> get readings => _cachedReadings;
  int _page = 0;
  int get page => _page;
  int get pageCount => (_targets.length / pageSize).ceil().clamp(1, 1 << 30);
  Timer? _timer;
  DecisionCancellation? _cancellation;
  HttpClient? _httpClient;
  bool _active = false;
  bool _busy = false;
  bool _refreshRequested = false;
  bool _disposed = false;
  int _epoch = 0;

  void _rebuildCache() {
    _cachedAllTargets = List.unmodifiable(_targets);
    _cachedReadings = List.unmodifiable([
      for (final target in _targets.skip(_page * pageSize).take(pageSize))
        _readings[target.id] ?? MonitorReading(target),
    ]);
  }

  HttpClient _ensureHttpClient() => _httpClient ??= HttpClient()
    ..connectionTimeout = const Duration(seconds: 2)
    ..idleTimeout = const Duration(seconds: 15)
    ..maxConnectionsPerHost = 4;

  void _closeHttpClient({bool force = false}) {
    final client = _httpClient;
    _httpClient = null;
    client?.close(force: force);
  }

  void setActive(bool active) {
    if (_disposed || _active == active) return;
    _active = active;
    _epoch++;
    _cancellation?.cancel();
    _timer?.cancel();
    if (active) {
      unawaited(refresh());
      _timer = Timer.periodic(interval, (_) => unawaited(refresh()));
    } else {
      _refreshRequested = false;
      _closeHttpClient(force: true);
    }
  }

  void setPage(int page) {
    _page = page.clamp(0, pageCount - 1);
    _epoch++;
    _cancellation?.cancel();
    _closeHttpClient(force: true);
    _rebuildCache();
    notifyListeners();
    if (_active) unawaited(refresh());
  }

  Future<void> refresh() async {
    if (_disposed || !_active) return;
    if (_busy) {
      _refreshRequested = true;
      return;
    }
    _busy = true;
    final epoch = _epoch;
    final cancellation = DecisionCancellation();
    _cancellation = cancellation;
    final httpClient = _ensureHttpClient();
    try {
      final nextTargets = targets();
      var preChanged = _targetsChanged(_targets, nextTargets);
      _targets = nextTargets;
      final nextPage = _page.clamp(0, pageCount - 1);
      if (nextPage != _page) {
        _page = nextPage;
        preChanged = true;
      }
      final beforeCount = _readings.length;
      _readings.removeWhere((id, _) => !_targets.any((t) => t.id == id));
      if (_readings.length != beforeCount) preChanged = true;
      _windows.removeWhere((id, _) => !_targets.any((t) => t.id == id));
      final visible = _targets.skip(_page * pageSize).take(pageSize).toList();
      for (final target in visible) {
        final previous = _readings[target.id];
        if (previous == null ||
            previous.target.identity != target.identity ||
            target.run?.status != RuntimeInstanceStatus.ready) {
          final next = MonitorReading(target);
          if (_readingChanged(previous, next)) preChanged = true;
          _readings[target.id] = next;
          _windows.remove(target.id);
        } else if (_targetChanged(previous.target, target)) {
          _readings[target.id] = MonitorReading(
            target,
            telemetry: previous.telemetry,
            lastTelemetry: previous.lastTelemetry,
            error: previous.error,
            stale: previous.stale,
            updatedAt: previous.updatedAt,
            history: previous.history,
            minutePrefillPerSecond: previous.minutePrefillPerSecond,
            minuteDecodePerSecond: previous.minuteDecodePerSecond,
          );
          preChanged = true;
        }
      }
      if (preChanged) {
        _rebuildCache();
        notifyListeners();
      }
      var readingsChanged = false;
      // At most four instances per batch; one refresh owns the whole page.
      for (
        var offset = 0;
        offset < visible.length && !cancellation.isCancelled;
        offset += 4
      ) {
        await Future.wait(
          visible.skip(offset).take(4).map((target) async {
            if (target.run?.status != RuntimeInstanceStatus.ready ||
                target.source == null) {
              return;
            }
            RuntimeTelemetry? telemetry;
            String? error;
            Object? failureObject;
            try {
              telemetry = await runWithMonitorHttpClient(
                httpClient,
                () => target.source!.readTelemetry(
                  target.run!.id,
                  cancellation: cancellation,
                ),
              );
              // Capacity and mode alone describe configuration, not a live sample.
              if (telemetry != null &&
                  _telemetryEqual(
                    telemetry,
                    RuntimeTelemetry(
                      capacity: telemetry.capacity,
                      isEmbedding: telemetry.isEmbedding,
                      isEncoder: telemetry.isEncoder,
                      scoringBatchCapacity: telemetry.scoringBatchCapacity,
                      notice: telemetry.notice,
                    ),
                  )) {
                error = telemetry.notice ?? '本次采集没有返回读数';
                telemetry = null;
              }
            } catch (failure) {
              failureObject = failure;
              error = '$failure'.split('\n').first;
              if (error.length > 180) error = '${error.substring(0, 180)}…';
            }
            if (_disposed ||
                !_active ||
                epoch != _epoch ||
                cancellation.isCancelled) {
              return;
            }
            final current = targets()
                .where((t) => t.id == target.id)
                .singleOrNull;
            if (current == null ||
                current.identity != target.identity ||
                current.run?.status != RuntimeInstanceStatus.ready) {
              if (_readings.remove(target.id) != null) readingsChanged = true;
              _windows.remove(target.id);
              return;
            }
            final previous = _readings[target.id];
            final MonitorReading nextReading;
            if (telemetry == null &&
                previous != null &&
                previous.displayTelemetry != null &&
                previous.target.identity == current.identity) {
              nextReading = MonitorReading(
                current,
                telemetry: failureObject is TimeoutException
                    ? previous.telemetry
                    : null,
                lastTelemetry: previous.displayTelemetry,
                error: error,
                stale: true,
                updatedAt: previous.updatedAt,
                history: previous.history,
                minutePrefillPerSecond: failureObject is TimeoutException
                    ? previous.minutePrefillPerSecond
                    : null,
                minuteDecodePerSecond: failureObject is TimeoutException
                    ? previous.minuteDecodePerSecond
                    : null,
              );
            } else {
              final time = now();
              final windows = _windows.putIfAbsent(
                target.id,
                _MinuteWindows.new,
              );
              final prefill = windows.prefill.observe(
                time,
                telemetry?.promptTokens,
                telemetry?.prefillSeconds,
              );
              final decode = windows.decode.observe(
                time,
                telemetry?.generatedTokens,
                telemetry?.decodeSeconds,
              );
              final prior = previous?.displayTelemetry;
              final interval = windows.lastPoll == null
                  ? null
                  : time.difference(windows.lastPoll!);
              windows.lastPoll = time;
              // Prefer the engine's elapsed stage time. Some engines report only token counts.
              double? live(
                int? tokens,
                int? before,
                double? seconds,
                double? oldSeconds,
              ) {
                if (tokens == null || tokens < 0) return null;
                if (before == null ||
                    tokens <= before ||
                    interval == null ||
                    interval > _StageWindow.duration ||
                    interval.isNegative) {
                  return 0;
                }
                final elapsed = seconds != null && oldSeconds != null
                    ? seconds - oldSeconds
                    : interval.inMicroseconds / Duration.microsecondsPerSecond;
                if (elapsed <= 0 || !elapsed.isFinite) return 0;
                final rate = (tokens - before) / elapsed;
                return rate.isFinite ? rate : null;
              }

              final generation =
                  telemetry != null &&
                  !telemetry.isEncoder &&
                  !telemetry.isEmbedding;
              final liveInput = generation
                  ? live(
                      telemetry.promptTokens,
                      prior?.promptTokens,
                      telemetry.prefillSeconds,
                      prior?.prefillSeconds,
                    )
                  : prefill;
              final liveOutput = generation
                  ? live(
                      telemetry.generatedTokens,
                      prior?.generatedTokens,
                      telemetry.decodeSeconds,
                      prior?.decodeSeconds,
                    )
                  : decode;
              nextReading = MonitorReading(
                current,
                telemetry: telemetry,
                error: error,
                updatedAt: time,
                minutePrefillPerSecond: prefill,
                minuteDecodePerSecond: decode,
                history: telemetry == null
                    ? previous?.history ?? const []
                    : telemetry.omni != null
                    ? const []
                    : _sampleHistory(previous, (
                        time: time,
                        running: telemetry.running,
                        queued: telemetry.queued,
                        prefill: liveInput,
                        decode: liveOutput,
                        memory: telemetry.memory?.summary?.bytes,
                      )),
              );
            }
            if (_readingChanged(previous, nextReading)) {
              _readings[target.id] = nextReading;
              readingsChanged = true;
            }
          }),
        );
      }
      if (readingsChanged && !_disposed && _active && epoch == _epoch) {
        _rebuildCache();
        notifyListeners();
      }
    } finally {
      _busy = false;
      if (identical(_cancellation, cancellation)) _cancellation = null;
      if (_refreshRequested && !_disposed && _active) {
        _refreshRequested = false;
        unawaited(refresh());
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _active = false;
    _refreshRequested = false;
    _epoch++;
    _timer?.cancel();
    _cancellation?.cancel();
    _closeHttpClient(force: true);
    _windows.clear();
    super.dispose();
  }
}

List<MonitorSample> _sampleHistory(
  MonitorReading? previous,
  MonitorSample sample,
) {
  final history = previous?.history ?? const <MonitorSample>[];
  final last = history.lastOrNull;
  if (last != null &&
      last.running == sample.running &&
      last.queued == sample.queued &&
      last.prefill == sample.prefill &&
      last.decode == sample.decode &&
      last.memory == sample.memory) {
    return history;
  }
  return List.unmodifiable([
    if (history.length >= MonitorReading.historyLimit)
      ...history.skip(history.length - MonitorReading.historyLimit + 1)
    else
      ...history,
    sample,
  ]);
}

bool _targetsChanged(List<MonitorTarget> a, List<MonitorTarget> b) {
  if (a.length != b.length) return true;
  for (var i = 0; i < a.length; i++) {
    if (_targetChanged(a[i], b[i])) return true;
  }
  return false;
}

bool _targetChanged(MonitorTarget a, MonitorTarget b) =>
    a.identity != b.identity ||
    a.name != b.name ||
    a.publicName != b.publicName ||
    a.status != b.status ||
    a.run?.startupProgress != b.run?.startupProgress ||
    a.engineName != b.engineName ||
    a.configuredConcurrency != b.configuredConcurrency ||
    !identical(a.source, b.source);

bool _readingChanged(MonitorReading? a, MonitorReading b) {
  if (a == null) return true;
  return _targetChanged(a.target, b.target) ||
      a.error != b.error ||
      a.stale != b.stale ||
      a.history != b.history ||
      a.minutePrefillPerSecond != b.minutePrefillPerSecond ||
      a.minuteDecodePerSecond != b.minuteDecodePerSecond ||
      !_telemetryEqual(a.telemetry, b.telemetry);
}

bool _telemetryEqual(RuntimeTelemetry? a, RuntimeTelemetry? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.isEncoder == b.isEncoder &&
      a.isEmbedding == b.isEmbedding &&
      a.hasSlotSnapshot == b.hasSlotSnapshot &&
      a.completedScoringTasks == b.completedScoringTasks &&
      a.prefillGpuSeconds == b.prefillGpuSeconds &&
      a.scoringBatchCapacity == b.scoringBatchCapacity &&
      a.capacity == b.capacity &&
      a.running == b.running &&
      a.applicationRequestsInFlight == b.applicationRequestsInFlight &&
      a.queued == b.queued &&
      a.prefilling == b.prefilling &&
      a.decoding == b.decoding &&
      a.totalRequests == b.totalRequests &&
      a.promptTokens == b.promptTokens &&
      a.generatedTokens == b.generatedTokens &&
      a.prefillPerSecond == b.prefillPerSecond &&
      a.decodePerSecond == b.decodePerSecond &&
      a.prefillSeconds == b.prefillSeconds &&
      a.decodeSeconds == b.decodeSeconds &&
      a.diskWrittenHourBytes == b.diskWrittenHourBytes &&
      a.diskWrittenDayBytes == b.diskWrittenDayBytes &&
      a.idleCachedCells == b.idleCachedCells &&
      a.ttftUnitWaitP50Ms == b.ttftUnitWaitP50Ms &&
      a.reasoningEffort == b.reasoningEffort &&
      a.kvFormat == b.kvFormat &&
      a.kvCapacityTokens == b.kvCapacityTokens &&
      a.systemPressure == b.systemPressure &&
      a.enginePressure == b.enginePressure &&
      a.growthAllowed == b.growthAllowed &&
      a.waitingMemory == b.waitingMemory &&
      a.waitingConcurrency == b.waitingConcurrency &&
      a.memoryClaimBytes == b.memoryClaimBytes &&
      a.memoryClaimOldestMs == b.memoryClaimOldestMs &&
      a.stalledWaitMs == b.stalledWaitMs &&
      a.notice == b.notice &&
      ((a.omni == null && b.omni == null) ||
          (a.omni?.sameAs(b.omni) == true)) &&
      _memoryEqual(a.memory, b.memory) &&
      _requestsEqual(a.requests, b.requests);
}

bool _memoryEqual(RuntimeMemory? a, RuntimeMemory? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  if (!_memoryItemEqual(a.summary, b.summary)) return false;
  if (a.groups.length != b.groups.length) return false;
  for (var i = 0; i < a.groups.length; i++) {
    final ga = a.groups[i];
    final gb = b.groups[i];
    if (ga.source != gb.source || ga.items.length != gb.items.length) {
      return false;
    }
    for (var j = 0; j < ga.items.length; j++) {
      if (!_memoryItemEqual(ga.items[j], gb.items[j])) return false;
    }
  }
  return true;
}

bool _memoryItemEqual(RuntimeMemoryItem? a, RuntimeMemoryItem? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.label == b.label &&
      a.bytes == b.bytes &&
      a.limitBytes == b.limitBytes &&
      a.parameter == b.parameter;
}

bool _requestsEqual(List<RequestProgress> a, List<RequestProgress> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    final ra = a[i];
    final rb = b[i];
    if (ra.id != rb.id ||
        ra.phase != rb.phase ||
        ra.embeddingStage != rb.embeddingStage ||
        ra.promptTokens != rb.promptTokens ||
        ra.processedTokens != rb.processedTokens ||
        ra.cachedPromptTokens != rb.cachedPromptTokens ||
        ra.generatedTokens != rb.generatedTokens ||
        ra.maxTokens != rb.maxTokens ||
        ra.tokensPerSecond != rb.tokensPerSecond ||
        ra.slotIndex != rb.slotIndex ||
        ra.elapsedMs != rb.elapsedMs) {
      return false;
    }
  }
  return true;
}

class _MinuteWindows {
  DateTime? lastPoll;
  final prefill = _StageWindow();
  final decode = _StageWindow();
}

class _StagePoint {
  const _StagePoint(this.time, this.tokens, this.seconds);
  final DateTime time;
  final int tokens;
  final double seconds;
}

/// Bounded native counter observations, never averages of session speed gauges.
class _StageWindow {
  static const duration = Duration(seconds: 60);
  final _points = <_StagePoint>[];
  int get sampleCount => _points.length;

  void _prune(DateTime time) {
    final cutoff = time.subtract(duration);
    while (_points.length > 2 && !_points[1].time.isAfter(cutoff)) {
      _points.removeAt(0);
    }
    if (_points.length > RuntimeMonitorController.minuteSampleLimit) {
      _points.removeRange(
        0,
        _points.length - RuntimeMonitorController.minuteSampleLimit,
      );
    }
  }

  double? observe(DateTime time, int? tokens, double? seconds) {
    if (_points.isNotEmpty) {
      final previous = _points.last;
      if (time.isBefore(previous.time) ||
          time.difference(previous.time) > duration ||
          tokens != null && tokens < previous.tokens ||
          seconds != null && seconds < previous.seconds) {
        _points.clear();
      }
    }
    if (tokens == null ||
        tokens < 0 ||
        seconds == null ||
        !seconds.isFinite ||
        seconds < 0) {
      _prune(time);
      return null;
    }
    final point = _StagePoint(time, tokens, seconds);
    // Keep the first baseline and the latest observation in a one-second bucket.
    // Extra refreshes cannot grow the minute window without bound.
    if (_points.isNotEmpty && _points.last.time == time ||
        _points.length > 1 &&
            _points.last.time.microsecondsSinceEpoch ~/
                    Duration.microsecondsPerSecond ==
                time.microsecondsSinceEpoch ~/ Duration.microsecondsPerSecond) {
      _points[_points.length - 1] = point;
    } else {
      _points.add(point);
    }
    _prune(time);
    if (_points.length < 2) return null;
    final first = _points.first;
    var baselineTokens = first.tokens.toDouble();
    var baselineSeconds = first.seconds;
    final cutoff = time.subtract(duration);
    if (first.time.isBefore(cutoff)) {
      final next = _points[1];
      final fraction =
          cutoff.difference(first.time).inMicroseconds /
          next.time.difference(first.time).inMicroseconds;
      baselineTokens += (next.tokens - first.tokens) * fraction;
      baselineSeconds += (next.seconds - first.seconds) * fraction;
    }
    final elapsed = seconds - baselineSeconds;
    if (elapsed <= 0) return null;
    final rate = (tokens - baselineTokens) / elapsed;
    return rate.isFinite && rate >= 0 ? rate : null;
  }
}
