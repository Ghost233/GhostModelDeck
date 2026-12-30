import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'engine_runtime.dart';
import 'omni_engine_models.dart';
import 'runtime_memory.dart';

enum RequestPhase { queued, prefill, decode, running }

enum EmbeddingStage { preparing, embedding, responding }

class RequestProgress {
  const RequestProgress({
    required this.id,
    required this.phase,
    this.promptTokens,
    this.processedTokens,
    this.cachedPromptTokens,
    this.generatedTokens,
    this.maxTokens,
    this.tokensPerSecond,
    this.slotIndex,
    this.elapsedMs,
    this.embeddingStage,
  });
  final String id;
  final RequestPhase phase;
  final int? promptTokens;
  final int? processedTokens;
  final int? cachedPromptTokens;
  final int? generatedTokens;
  final int? maxTokens;
  final double? tokensPerSecond;
  final int? slotIndex;

  /// Elapsed milliseconds reported by the engine for this request.
  final double? elapsedMs;
  final EmbeddingStage? embeddingStage;
}

/// A read-only engine observation. Null means the engine did not supply it.
class RuntimeTelemetry {
  RuntimeTelemetry({
    this.isEncoder = false,
    this.isEmbedding = false,
    this.hasSlotSnapshot = false,
    this.completedScoringTasks,
    this.prefillGpuSeconds,
    this.scoringBatchCapacity,
    this.capacity,
    this.running,
    this.applicationRequestsInFlight,
    this.queued,
    this.prefilling,
    this.decoding,
    this.totalRequests,
    this.promptTokens,
    this.generatedTokens,
    this.prefillPerSecond,
    this.decodePerSecond,
    this.prefillSeconds,
    this.decodeSeconds,
    this.diskWrittenHourBytes,
    this.diskWrittenDayBytes,
    this.idleCachedCells,
    this.ttftUnitWaitP50Ms,
    this.reasoningEffort,
    this.kvFormat,
    this.kvCapacityTokens,
    this.systemPressure,
    this.enginePressure,
    this.growthAllowed,
    this.waitingMemory,
    this.waitingConcurrency,
    this.memoryClaimBytes,
    this.memoryClaimOldestMs,
    this.stalledWaitMs,
    this.memory,
    List<RequestProgress> requests = const [],
    this.notice,
    this.omni,
  }) : requests = List.unmodifiable(requests);
  final bool isEncoder;
  final bool isEmbedding;
  final bool hasSlotSnapshot;
  final int? completedScoringTasks;
  final double? prefillGpuSeconds;

  /// Encoder submission batch width; independent of native generation slots.
  final int? scoringBatchCapacity;
  final int? capacity;
  final int? running;

  /// HTTP handler activity, including control requests outside inference slots.
  final int? applicationRequestsInFlight;
  final int? queued;
  final int? prefilling;
  final int? decoding;
  final int? totalRequests;
  final int? promptTokens;
  final int? generatedTokens;
  final double? prefillPerSecond;
  final double? decodePerSecond;
  final double? prefillSeconds;
  final double? decodeSeconds;
  final int? diskWrittenHourBytes;
  final int? diskWrittenDayBytes;
  final int? idleCachedCells;
  final double? ttftUnitWaitP50Ms;
  final String? reasoningEffort;
  final String? kvFormat;

  /// Total KV tokens the engine allocated for this instance (page count ×
  /// tokens per page); the denominator of the per-request KV share.
  final int? kvCapacityTokens;
  final String? systemPressure;
  final String? enginePressure;
  final bool? growthAllowed;
  final int? waitingMemory;
  final int? waitingConcurrency;
  final int? memoryClaimBytes;
  final double? memoryClaimOldestMs;
  final double? stalledWaitMs;
  final RuntimeMemory? memory;
  final List<RequestProgress> requests;
  final String? notice;

  /// Omni-specific observation; null for other engine families.
  final OmniTelemetry? omni;

  static int? splashKvCapacityTokens(Map<String, Object?> status) {
    final maxContext = _int(status['maximum_context_tokens']);
    if (maxContext != null && maxContext > 0) return maxContext;
    final kv = _map(status['kv']);
    final pages = _int(kv['pages_allocated']);
    final tokensPerPage = _int(kv['block_tokens']);
    if (pages == null ||
        pages <= 0 ||
        tokensPerPage == null ||
        tokensPerPage <= 0) {
      return null;
    }
    return pages * tokensPerPage;
  }

  static int? splashInferenceCapacity(Map<String, Object?> status) {
    final budget = _map(_map(status['memory_plan'])['budget']);
    final nativeSlots = _int(budget['maximum_batch_width']);
    if (nativeSlots == null || nativeSlots == 0) return null;
    final requests = _map(_map(status['http'])['requests']);
    final admissionLimit = _int(requests['capacity']);
    return admissionLimit != null && admissionLimit > 0
        ? math.min(nativeSlots, admissionLimit)
        : nativeSlots;
  }

  factory RuntimeTelemetry.splash(Object? value) {
    final row = _map(value);
    final transport = _map(row['transport']);
    if (transport['status_stale'] == true) {
      throw const FormatException('引擎状态已过期');
    }
    final scheduler = _map(row['scheduler']);
    final metrics = _map(row['metrics']);
    final totals = _map(row['requests']);
    final disk = _map(row['disk']);
    final state = _map(row['state']);
    final governor = _map(row['memory_governor']);
    final admission = _map(row['admission']);
    final claims = _map(governor['claims']);
    final unitWait = _map(_map(metrics['ttft_parts_ms'])['unit_wait']);
    final reasoningEffort = row['reasoning_effort'];
    final kvFormat = _map(_map(row['identity'])['kv'])['format'];
    final encoder = _map(row['telemetry']);
    final isEncoder =
        row['generation'] == false ||
        row['generation'] == null &&
            row['active_requests'] is int &&
            encoder.isNotEmpty;
    if (scheduler.isEmpty &&
        metrics.isEmpty &&
        row['active_requests'] is! int &&
        row['active_requests'] is! List) {
      throw const FormatException('Splash 未提供监控数据');
    }
    final nativeRequests =
        row[isEncoder ? 'encoder_requests' : 'active_requests'];
    final progress = [
      for (final request in _rows(nativeRequests).where(
        (request) => !const [
          'completed',
          'cancelled',
          'failed',
        ].contains(request['phase']),
      ))
        RequestProgress(
          id: '${request['id']}',
          phase: _phase(request['phase']),
          promptTokens: _int(request['prompt_tokens']),
          processedTokens: _int(request['prompt_processed']),
          cachedPromptTokens: _int(request['cached_prompt_tokens']),
          generatedTokens: _int(request['generated_tokens']),
          maxTokens: _int(request['max_new_tokens']),
          elapsedMs: _number(request['age_ms']),
        ),
    ];
    final prefill = _int(scheduler['prefilling']);
    final decode = _int(scheduler['decoding']);
    final scoringBatchCapacity = _int(
      _map(row['features'])['encoder_submit_batch_limit'],
    );
    return RuntimeTelemetry(
      isEncoder: isEncoder,
      memory: RuntimeMemory.splash(row, encoder: isEncoder),
      completedScoringTasks: isEncoder
          ? _int(encoder['completed_requests'])
          : null,
      prefillGpuSeconds: isEncoder
          ? _number(encoder['total_prefill_gpu_seconds'])
          : null,
      capacity: isEncoder ? null : splashInferenceCapacity(row),
      scoringBatchCapacity:
          isEncoder && scoringBatchCapacity != null && scoringBatchCapacity > 0
          ? scoringBatchCapacity
          : null,
      running: nativeRequests is List
          ? progress.where((p) => p.phase != RequestPhase.queued).length
          : _int(row['active_requests']),
      queued: isEncoder && nativeRequests is! List
          ? null
          : _sum([
              if (isEncoder)
                progress.where((p) => p.phase == RequestPhase.queued).length
              else ...[
                scheduler['queued'],
                scheduler['waiting_resources'],
                scheduler['waiting_prefix'],
                scheduler['waiting_mask'],
              ],
              if (_map(row['frontend']).containsKey('waiting'))
                _map(row['frontend'])['waiting'],
            ]),
      prefilling: isEncoder && nativeRequests is List
          ? progress.where((p) => p.phase == RequestPhase.prefill).length
          : prefill,
      decoding: decode,
      totalRequests: isEncoder ? null : _int(totals['submitted']),
      promptTokens: isEncoder
          ? _int(encoder['total_input_tokens'])
          : _int(metrics['prefill_input_tokens']),
      generatedTokens: isEncoder ? 0 : _int(metrics['decode_output_tokens']),
      prefillPerSecond: _number(metrics['prefill_tokens_per_second']),
      decodePerSecond: isEncoder
          ? null
          : _number(metrics['decode_tokens_per_second']),
      prefillSeconds: isEncoder
          ? _number(encoder['total_prefill_wall_seconds'])
          : _seconds(metrics['prefill_wall_ms']),
      decodeSeconds: isEncoder ? null : _seconds(metrics['decode_wall_ms']),
      diskWrittenHourBytes: _int(disk['written_last_hour_bytes']),
      diskWrittenDayBytes: _int(disk['written_last_day_bytes']),
      idleCachedCells: _int(state['idle_cached_cells']),
      ttftUnitWaitP50Ms: (_int(unitWait['samples']) ?? 0) > 0
          ? _number(unitWait['p50'])
          : null,
      reasoningEffort: reasoningEffort is String && reasoningEffort.isNotEmpty
          ? reasoningEffort
          : null,
      kvFormat: kvFormat is String && kvFormat.isNotEmpty ? kvFormat : null,
      kvCapacityTokens: splashKvCapacityTokens(row),
      systemPressure:
          governor['system_pressure'] is String &&
              (governor['system_pressure'] as String).isNotEmpty
          ? governor['system_pressure'] as String
          : null,
      enginePressure:
          row['memory_pressure'] is String &&
              (row['memory_pressure'] as String).isNotEmpty
          ? row['memory_pressure'] as String
          : null,
      growthAllowed: governor['growth_allowed'] is bool
          ? governor['growth_allowed'] as bool
          : null,
      waitingMemory: _int(admission['waiting_memory']),
      waitingConcurrency: _int(admission['waiting_concurrency']),
      memoryClaimBytes: _int(claims['bytes']),
      memoryClaimOldestMs: _number(claims['oldest_ms']),
      stalledWaitMs: _number(admission['stalled_wait_ms']),
      requests: progress,
      notice: isEncoder && nativeRequests is! List
          ? '当前引擎未提供评分任务阶段和队列；更新 Splash 后可读取。'
          : null,
    );
  }

  factory RuntimeTelemetry.llama({
    Object? slots,
    String? metrics,
    int? capacity,
    RuntimeMemory? memory,
    bool isEmbedding = false,
  }) {
    final values = <String, double>{};
    if (metrics != null) {
      for (final line in const LineSplitter().convert(metrics)) {
        final match = _prometheusLine.firstMatch(line);
        if (match == null) continue;
        final number = double.tryParse(match.group(2)!);
        if (number != null && number.isFinite && number >= 0) {
          values[match.group(1)!] = number;
        }
      }
    }
    if (slots is! List && values.isEmpty) {
      throw const FormatException('引擎未开放 /slots 或 /metrics');
    }
    final progress = <RequestProgress>[];
    final nativeSlots = _rows(slots).toList();
    final hasSlotSnapshot =
        slots is List &&
        nativeSlots.isNotEmpty &&
        nativeSlots.length == slots.length &&
        nativeSlots.every((slot) => slot['is_processing'] is bool);
    for (var index = 0; index < nativeSlots.length; index++) {
      final slot = nativeSlots[index];
      if (slot['is_processing'] != true) continue;
      final next =
          _rows(slot['next_token']).firstOrNull ?? const <String, Object?>{};
      final generated = _int(next['n_decoded']);
      final taskId = slot['id_task'];
      progress.add(
        RequestProgress(
          id: taskId == null
              ? 'slot-${slot['id']}'
              : 'slot-${slot['id']}-task-$taskId',
          slotIndex: _int(slot['id']) ?? index,
          phase: generated == null || isEmbedding
              ? RequestPhase.running
              : generated > 0
              ? RequestPhase.decode
              : _int(slot['n_prompt_tokens_processed']) != null &&
                    _int(slot['n_prompt_tokens']) != null &&
                    _int(slot['n_prompt_tokens_processed'])! <
                        _int(slot['n_prompt_tokens'])!
              ? RequestPhase.prefill
              : RequestPhase.running,
          promptTokens: _int(slot['n_prompt_tokens']),
          processedTokens: _int(slot['n_prompt_tokens_processed']),
          generatedTokens: isEmbedding ? null : generated,
          embeddingStage:
              isEmbedding && (_int(slot['n_prompt_tokens']) ?? 0) > 0
              ? EmbeddingStage.embedding
              : null,
          maxTokens: _int(_map(slot['params'])['n_predict']),
        ),
      );
    }
    final slotRunning = hasSlotSnapshot ? progress.length : null;
    final metricsRunning = _int(values['llamacpp:requests_processing']);
    return RuntimeTelemetry(
      isEmbedding: isEmbedding,
      hasSlotSnapshot: hasSlotSnapshot,
      capacity: hasSlotSnapshot ? nativeSlots.length : capacity,
      memory: memory,
      running: isEmbedding
          ? slotRunning ?? metricsRunning
          : metricsRunning ?? slotRunning,
      queued: _int(values['llamacpp:requests_deferred']),
      prefilling: slots is List
          ? progress.where((p) => p.phase == RequestPhase.prefill).length
          : null,
      decoding: slots is List
          ? progress.where((p) => p.phase == RequestPhase.decode).length
          : null,
      promptTokens: _int(values['llamacpp:prompt_tokens_total']),
      generatedTokens: _int(values['llamacpp:tokens_predicted_total']),
      prefillPerSecond: values['llamacpp:prompt_tokens_seconds'],
      decodePerSecond: values['llamacpp:predicted_tokens_seconds'],
      prefillSeconds: values['llamacpp:prompt_seconds_total'],
      decodeSeconds: values['llamacpp:tokens_predicted_seconds_total'],
      requests: progress,
      notice: values.isEmpty
          ? '引擎未提供 /metrics；启用 --metrics 后可读取累计 token 和平均速度。'
          : slots is! List
          ? '引擎未提供 /slots，无法展示各请求进度。'
          : null,
    );
  }

  factory RuntimeTelemetry.ghostAneEmbed(
    String? metrics, {
    Object? slots,
    int? capacity,
  }) {
    final values = <String, int>{};
    final counters = RegExp(r'^ghostane_([a-z_]+)\s+(\d+)$');
    final requests = RegExp(
      r'^ghostane_http_requests_total\{endpoint="/v1/embeddings",method="POST",status="200"\}\s+(\d+)$',
    );
    int? completed;
    for (final line in const LineSplitter().convert(metrics ?? '')) {
      final match = counters.firstMatch(line.trim());
      if (match != null) {
        final count = int.tryParse(match[2]!);
        if (count != null) values[match[1]!] = count;
      }
      final request = requests.firstMatch(line.trim());
      if (request != null) completed = int.tryParse(request[1]!);
    }
    final footprint = values['process_physical_footprint_bytes'];
    final rss = values['process_resident_memory_bytes'];
    final resident = rss == null ? null : RuntimeMemoryItem('进程驻留内存', rss);
    final physical = footprint == null
        ? null
        : RuntimeMemoryItem('进程物理占用', footprint);
    final tokens = values['embedding_prompt_tokens_total'];
    final nativeSlots = _rows(slots).toList();
    final hasSlotSnapshot =
        slots is List &&
        nativeSlots.isNotEmpty &&
        nativeSlots.length == slots.length &&
        nativeSlots.every((slot) => slot['is_processing'] is bool);
    final progress = <RequestProgress>[
      for (final (index, slot) in nativeSlots.indexed)
        if (slot['is_processing'] == true)
          RequestProgress(
            id: 'slot-${slot['id'] ?? index}-task-${slot['id_task'] ?? 'unknown'}',
            phase: RequestPhase.running,
            slotIndex: _int(slot['id']) ?? index,
            elapsedMs: _number(slot['elapsed_ms']),
            embeddingStage: EmbeddingStage.values
                .where((stage) => stage.name == slot['phase'])
                .firstOrNull,
          ),
    ];
    return RuntimeTelemetry(
      isEmbedding: true,
      hasSlotSnapshot: hasSlotSnapshot,
      capacity: hasSlotSnapshot ? nativeSlots.length : capacity,
      running: hasSlotSnapshot ? progress.length : null,
      applicationRequestsInFlight: hasSlotSnapshot
          ? null
          : values['requests_in_flight'],
      queued: values['request_queue_depth'],
      requests: progress,
      totalRequests: completed ?? (tokens == null ? null : 0),
      promptTokens: tokens,
      memory: resident == null && physical == null
          ? null
          : RuntimeMemory([
              (
                source: RuntimeMemorySource.current,
                items: [?physical, ?resident],
              ),
            ], summary: physical ?? resident),
      notice: tokens == null
          ? 'GhostAneEmbed 未提供嵌入指标，请确认实例启用了 --metrics。'
          : null,
    );
  }

  factory RuntimeTelemetry.omlx(
    Object? value,
    String model, {
    int? capacity,
    bool modelScoped = false,
  }) {
    final row = _map(value);
    final models = _rows(_map(row['active_models'])['models']);
    final status = models.where((m) => m['id'] == model).singleOrNull;
    if (status == null) throw const FormatException('oMLX 未提供所选模型状态');
    final progress = <RequestProgress>[];
    for (final waiting in _rows(status['waiting'])) {
      progress.add(
        RequestProgress(
          id: '${waiting['request_id']}',
          phase: RequestPhase.queued,
          promptTokens: _int(waiting['prompt_tokens']),
        ),
      );
    }
    for (final prefill in _rows(status['prefilling'])) {
      progress.add(
        RequestProgress(
          id: '${prefill['request_id']}',
          phase: RequestPhase.prefill,
          promptTokens: _int(prefill['total']),
          processedTokens: _int(prefill['processed']),
          tokensPerSecond: _number(prefill['speed']),
        ),
      );
    }
    for (final decode in _rows(status['generating'])) {
      progress.add(
        RequestProgress(
          id: '${decode['request_id']}',
          phase: RequestPhase.decode,
          promptTokens: _int(decode['prompt_tokens']),
          generatedTokens: _int(decode['generated_tokens']),
          maxTokens: _int(decode['max_tokens']),
          tokensPerSecond: _number(decode['tokens_per_second']),
        ),
      );
    }
    for (final activity in _rows(status['activities'])) {
      final id = '${activity['request_id']}';
      if (progress.any((p) => p.id == id)) continue;
      progress.add(
        RequestProgress(
          id: id,
          phase: _phase(activity['phase']),
          promptTokens: _int(activity['prompt_tokens']),
          generatedTokens: _int(activity['generated_tokens']),
        ),
      );
    }
    return RuntimeTelemetry(
      capacity: capacity,
      memory: RuntimeMemory.omlx(row, status),
      running: _int(status['active_requests']),
      queued: _int(status['waiting_requests']),
      prefilling: status['prefilling'] is List
          ? (status['prefilling'] as List).length
          : null,
      decoding: status['generating'] is List
          ? (status['generating'] as List).length
          : null,
      // The admin endpoint can filter its root snapshot by model. Unscoped
      // callers must not copy a global aggregate into each instance.
      totalRequests: modelScoped ? _int(row['total_requests']) : null,
      promptTokens: modelScoped ? _int(row['total_prompt_tokens']) : null,
      generatedTokens: modelScoped
          ? _int(row['total_completion_tokens'])
          : null,
      requests: progress,
    );
  }

  static final _prometheusLine = RegExp(
    r'^(llamacpp:[a-z_]+)(?:\{[^}]*\})?\s+([\d.eE+-]+)(?:\s.*)?$',
  );
}

abstract interface class RuntimeMonitorSource {
  Future<RuntimeTelemetry> readTelemetry(
    String instanceId, {
    required DecisionCancellation cancellation,
  });
}

const Object _monitorHttpClientKey = #gmdMonitorHttpClient;

T runWithMonitorHttpClient<T>(HttpClient client, T Function() body) =>
    runZoned(body, zoneValues: {_monitorHttpClientKey: client});

/// Bounded GET for monitoring only; it never admits an inference request.
Future<String> readMonitorHttp(
  Uri uri, {
  required DecisionCancellation cancellation,
  Map<String, String> headers = const {},
  HttpClient? client,
}) async {
  final result = await readMonitorHttpWithStatus(
    uri,
    cancellation: cancellation,
    headers: headers,
    client: client,
  );
  return result.body;
}

/// Bounded GET for monitoring only; returns status code and body when
/// [acceptedStatuses] contains the response status, throwing [HttpException]
/// otherwise. Omni `/live` uses 503 for a stalled server, so callers that
/// accept it can still parse the JSON body instead of treating it as failure.
Future<({int statusCode, String body})> readMonitorHttpWithStatus(
  Uri uri, {
  required DecisionCancellation cancellation,
  Set<int> acceptedStatuses = const {200},
  Map<String, String> headers = const {},
  HttpClient? client,
}) async {
  if (cancellation.isCancelled) throw const HttpException('监控已取消');
  final shared = client ?? Zone.current[_monitorHttpClientKey] as HttpClient?;
  final ownsClient = shared == null;
  final http =
      shared ?? (HttpClient()..connectionTimeout = const Duration(seconds: 2));
  // ignore: close_sinks -- closed via request.close() or activeRequest?.abort()
  HttpClientRequest? activeRequest;
  StreamSubscription<List<int>>? activeSub;
  Completer<({int statusCode, String body})>? activeCompleter;
  final remove = cancellation.listen(() {
    if (ownsClient) {
      http.close(force: true);
    } else {
      activeRequest?.abort(const HttpException('监控已取消'));
      unawaited(activeSub?.cancel());
      if (activeCompleter != null && !activeCompleter!.isCompleted) {
        activeCompleter!.completeError(const HttpException('监控已取消'));
      }
    }
  });
  try {
    return await (() async {
      final request = activeRequest = await http.getUrl(uri);
      if (cancellation.isCancelled) {
        request.abort(const HttpException('监控已取消'));
        throw const HttpException('监控已取消');
      }
      headers.forEach(request.headers.set);
      final response = await request.close();
      if (cancellation.isCancelled) {
        if (!ownsClient) {
          unawaited(response.drain<void>().catchError((Object _) {}));
        }
        throw const HttpException('监控已取消');
      }
      final statusCode = response.statusCode;
      if (!acceptedStatuses.contains(statusCode)) {
        if (!ownsClient) {
          unawaited(response.drain<void>().catchError((Object _) {}));
        }
        throw HttpException('监控接口 HTTP $statusCode');
      }
      final bytes = BytesBuilder(copy: false);
      final completer = activeCompleter =
          Completer<({int statusCode, String body})>();
      activeSub = response.listen(
        (chunk) {
          if (bytes.length + chunk.length > 2 * 1024 * 1024) {
            const error = FormatException('监控响应超出大小上限');
            if (!ownsClient) activeRequest?.abort(error);
            unawaited(activeSub?.cancel());
            if (!completer.isCompleted) completer.completeError(error);
            return;
          }
          bytes.add(chunk);
        },
        onError: (Object error, StackTrace stack) {
          if (!completer.isCompleted) completer.completeError(error, stack);
        },
        onDone: () {
          if (!completer.isCompleted) {
            try {
              completer.complete((
                statusCode: statusCode,
                body: utf8.decode(bytes.takeBytes()),
              ));
            } catch (error, stack) {
              if (!completer.isCompleted) completer.completeError(error, stack);
            }
          }
        },
        cancelOnError: true,
      );
      return await completer.future;
    })().timeout(const Duration(seconds: 3));
  } on TimeoutException catch (error) {
    if (!ownsClient) activeRequest?.abort(error);
    unawaited(activeSub?.cancel());
    rethrow;
  } finally {
    remove();
    if (ownsClient) http.close(force: true);
  }
}

Map<String, Object?> _map(Object? value) =>
    value is Map && value.keys.every((k) => k is String)
    ? Map<String, Object?>.from(value)
    : const {};
Iterable<Map<String, Object?>> _rows(Object? value) =>
    value is List ? value.whereType<Map>().map(_map) : const [];
int? _int(Object? value) =>
    value is num &&
        value.isFinite &&
        value >= 0 &&
        value == value.roundToDouble()
    ? value.toInt()
    : null;
double? _number(Object? value) =>
    value is num && value.isFinite && value >= 0 ? value.toDouble() : null;
double? _seconds(Object? milliseconds) {
  final value = _number(milliseconds);
  return value == null ? null : value / 1000;
}

int? _sum(List<Object?> values) {
  var total = 0;
  var any = false;
  for (final value in values) {
    if (value == null) continue;
    final parsed = _int(value);
    if (parsed == null) return null;
    total += parsed;
    any = true;
  }
  return any ? total : null;
}

RequestPhase _phase(Object? phase) => switch (phase) {
  'queued' ||
  'waiting_resources' ||
  'waiting_prefix' ||
  'waiting_mask' => RequestPhase.queued,
  'prefill' => RequestPhase.prefill,
  'decode' || 'generating' => RequestPhase.decode,
  _ => RequestPhase.running,
};
