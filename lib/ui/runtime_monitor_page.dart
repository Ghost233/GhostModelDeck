import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'byte_size_formatter.dart';
import 'app_theme.dart';
import '../engines/launch_instances.dart';
import '../engines/engine_runtime.dart';
import '../engines/engine_logs.dart';
import 'engine_logs_panel.dart';
import '../engines/runtime_memory.dart';
import '../engines/runtime_monitor.dart';
import 'runtime_monitor_lane.dart';
import '../engines/runtime_monitor_progress.dart';
import '../engines/runtime_monitor_controller.dart';

class RuntimeMonitorPage extends StatefulWidget {
  const RuntimeMonitorPage({
    super.key,
    required this.instances,
    required this.active,
    this.controller,
  });
  final LaunchInstances instances;
  final bool active;
  final RuntimeMonitorController? controller;
  @override
  State<RuntimeMonitorPage> createState() => _RuntimeMonitorPageState();
}

class _RuntimeMonitorPageState extends State<RuntimeMonitorPage> {
  late RuntimeMonitorController _controller;
  late bool _ownsController;
  bool _logsExpanded = true;
  StreamSubscription<void>? _subscription;

  void _subscribeInstances() {
    unawaited(_subscription?.cancel());
    _subscription = widget.instances.changes.listen((_) {
      if (!widget.active) return;
      unawaited(_controller.refresh());
      _changed();
    });
  }

  @override
  void initState() {
    super.initState();
    _ownsController = widget.controller == null;
    _controller =
        widget.controller ??
        RuntimeMonitorController.forInstances(widget.instances);
    _controller.addListener(_changed);
    _subscribeInstances();
    _controller.setActive(widget.active);
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant RuntimeMonitorPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.instances != widget.instances) {
      _subscribeInstances();
    }
    if (oldWidget.controller != widget.controller ||
        (_ownsController && oldWidget.instances != widget.instances)) {
      _controller.removeListener(_changed);
      if (_ownsController) {
        _controller.setActive(false);
        _controller.dispose();
      }
      _ownsController = widget.controller == null;
      _controller =
          widget.controller ??
          RuntimeMonitorController.forInstances(widget.instances);
      _controller.addListener(_changed);
    }
    _controller.setActive(widget.active);
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    _controller.removeListener(_changed);
    _controller.setActive(false);
    if (_ownsController) _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final all = _controller.allTargets;
    final readings = _controller.readings;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('运行监控', style: Theme.of(context).textTheme.headlineSmall),
        const SizedBox(height: 12),
        Text('运行实例 ${all.length}'),
        const SizedBox(height: 6),
        const Text('嵌入模型显示并发、排队与请求进度。生成速度为最近一分钟平均 token/s。'),
        const SizedBox(height: 16),
        Expanded(
          flex: 3,
          child: all.isEmpty
              ? const Center(child: Text('暂无运行实例'))
              : ListView.builder(
                  itemCount: readings.length,
                  itemBuilder: (context, index) {
                    final reading = readings[index];
                    return TickerMode(
                      key: ValueKey(reading.target.identity),
                      enabled: widget.active,
                      child: _InstanceMonitor(reading: reading),
                    );
                  },
                ),
        ),
        Row(
          children: [
            Expanded(
              child: Text(
                '第 ${_controller.page + 1} / ${_controller.pageCount} 页 · 每页 ${RuntimeMonitorController.pageSize} 个实例',
              ),
            ),
            IconButton(
              tooltip: '上一页',
              onPressed: _controller.page == 0
                  ? null
                  : () => _controller.setPage(_controller.page - 1),
              icon: const Icon(Icons.chevron_left),
            ),
            IconButton(
              tooltip: '下一页',
              onPressed: _controller.page + 1 >= _controller.pageCount
                  ? null
                  : () => _controller.setPage(_controller.page + 1),
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          flex: _logsExpanded ? 2 : 0,
          child: EngineLogsPanel(
            expanded: _logsExpanded,
            onToggle: () => setState(() => _logsExpanded = !_logsExpanded),
            sources: widget.instances.catalog.runtimes
                .whereType<EngineLogSource>(),
            active: widget.active,
          ),
        ),
      ],
    );
  }
}

class _InstanceMonitor extends StatefulWidget {
  const _InstanceMonitor({required this.reading});
  final MonitorReading reading;

  @override
  State<_InstanceMonitor> createState() => _InstanceMonitorState();
}

class _InstanceMonitorState extends State<_InstanceMonitor> {
  final LaneProgressSampler _sampler = LaneProgressSampler();
  Map<String, LaneProgress> _laneProgress = const {};

  // Sample once per published reading. Sampling inside build would advance
  // the rate on every rebuild and reset each lane's blue baseline.
  void _sample() {
    _laneProgress = _sampler.sample(
      widget.reading.telemetry?.requests ?? const [],
      at: widget.reading.updatedAt,
    );
  }

  @override
  void initState() {
    super.initState();
    _sample();
  }

  @override
  void didUpdateWidget(covariant _InstanceMonitor old) {
    super.didUpdateWidget(old);
    if (!identical(old.reading, widget.reading) &&
        !widget.reading.stale &&
        !identical(old.reading.telemetry, widget.reading.telemetry)) {
      _sample();
    }
  }

  @override
  Widget build(BuildContext context) {
    final reading = widget.reading;
    final data = reading.telemetry;
    final target = reading.target;
    final theme = Theme.of(context);
    Widget card(Widget child) => Container(
      key: Key('monitor-instance:${target.id}'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border.all(color: theme.colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      child: child,
    );
    if (target.run?.status == RuntimeInstanceStatus.initializing) {
      return card(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(target.publicName, style: theme.textTheme.bodyMedium),
                JevStatusChip(label: target.status),
              ],
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                Text(target.engineName, style: theme.textTheme.bodySmall),
                if (target.run?.startupProgress case final progress?)
                  Text(progress, style: theme.textTheme.bodySmall),
              ],
            ),
          ],
        ),
      );
    }
    final encoder = data?.isEncoder == true;
    final embedding =
        data?.isEmbedding ??
        (target.run?.capabilities.contains(RuntimeCapability.embeddings) ??
            false);
    final showSlots = !embedding || data?.hasSlotSnapshot == true;
    final capacity = encoder
        ? data?.scoringBatchCapacity
        : data?.capacity ??
              target.run?.inferenceConcurrency ??
              target.configuredConcurrency;
    final scale = math.max(
      1.0,
      MediaQuery.textScalerOf(context).scale(12) / 12,
    );
    final lanes = <RequestProgress>[
      ...?data?.requests.where((r) => r.phase != RequestPhase.queued),
      if (encoder)
        ...?data?.requests.where((r) => r.phase == RequestPhase.queued),
    ];
    final running = data?.running;
    final applicationRequests = data?.applicationRequestsInFlight;
    final embeddingActivity = running == null && applicationRequests != null
        ? 'HTTP 处理中 $applicationRequests'
        : '嵌入处理中 ${running ?? '—'}';
    final laneCount = capacity == null
        ? lanes.length
        : math.max(capacity, lanes.length);
    final assigned = <int, RequestProgress>{};
    final unassigned = <RequestProgress>[];
    for (final request in lanes) {
      final slot = request.slotIndex;
      if (slot != null &&
          slot >= 0 &&
          slot < laneCount &&
          !assigned.containsKey(slot)) {
        assigned[slot] = request;
      } else {
        unassigned.add(request);
      }
    }
    var nextSlot = 0;
    for (final request in unassigned) {
      while (nextSlot < laneCount && assigned.containsKey(nextSlot)) {
        nextSlot++;
      }
      if (nextSlot >= laneCount) break;
      assigned[nextSlot++] = request;
    }
    final unreported = capacity == null || running == null
        ? 0
        : math.max(0, math.min(capacity, running) - assigned.length);
    final idleKnown = encoder
        ? data?.notice == null && running != null && data?.queued != null
        : capacity != null &&
              running != null &&
              running >= lanes.length &&
              running <= capacity;
    final laneProgress = _laneProgress;
    Widget laneAt(int index) {
      var request = assigned[index];
      final gap = index - assigned.keys.where((slot) => slot < index).length;
      if (request == null && gap < unreported) {
        request = RequestProgress(
          id: 'unreported-$index',
          phase: RequestPhase.running,
        );
      }
      return TickerMode(
        enabled: !reading.stale,
        child: LaneRow(
          key: ValueKey('monitor-lane:${target.id}:$index'),
          request: request,
          progress: request == null ? null : laneProgress[request.id],
          kvCapacityTokens: data?.kvCapacityTokens,
          scale: scale,
          encoder: encoder,
          idle: request == null && idleKnown,
          embedding: embedding,
          slotNumber: embedding ? index + 1 : null,
          unknownLabel: reading.error != null ? '读取失败' : '状态 —',
        ),
      );
    }

    return card(
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (reading.stale)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Tooltip(
                message: reading.error ?? '等待新的监控采样',
                child: Text(
                  '监控数据已过期',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ),
            ),
          Column(
            key: Key('monitor-slots:${target.id}'),
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Tooltip(
                        message: encoder && capacity != null
                            ? '单个评分批次最多处理 $capacity 个任务；较长输入可能单独处理。'
                            : '原生推理并发',
                        child: Text(
                          encoder
                              ? capacity == null
                                    ? '活动任务 ${data?.running ?? '—'}'
                                    : '评分批量 $capacity'
                              : '并发 ${capacity ?? '—'}',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 3,
                      child: Text(
                        embedding
                            ? '$embeddingActivity · 排队 ${data?.queued ?? '—'}'
                            : encoder
                            ? '排队 ${data?.queued ?? '—'} · 评分任务 ${data?.completedScoringTasks ?? '—'}'
                            : '排队 ${data?.queued ?? '—'}',
                        textAlign: TextAlign.end,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ),
              if (!showSlots || data == null || laneCount == 0)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    reading.error != null
                        ? '读取失败'
                        : data != null && !showSlots
                        ? '引擎未提供单请求进度'
                        : encoder && data?.notice != null
                        ? '评分进度未提供'
                        : encoder
                        ? '空闲'
                        : '槽位 —',
                    style: theme.textTheme.bodySmall,
                  ),
                )
              else if (laneCount <= 4)
                ...List.generate(laneCount, laneAt)
              else
                SizedBox(
                  height: 128 * scale,
                  child: ListView.builder(
                    primary: false,
                    itemCount: laneCount,
                    itemBuilder: (context, index) => laneAt(index),
                  ),
                ),
              if (data != null) _AdmissionPressureBanner(data: data),
            ],
          ),
          const SizedBox(height: 6),
          LayoutBuilder(
            builder: (context, constraints) => SingleChildScrollView(
              key: Key('monitor-summary:${target.id}'),
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  SizedBox(
                    width: constraints.maxWidth * .22,
                    child: Tooltip(
                      message: '${target.name} · ${target.publicName}',
                      child: Text(
                        target.publicName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  SizedBox(
                    width: constraints.maxWidth * .18,
                    child: Tooltip(
                      message: target.engineName,
                      child: Text(
                        target.engineName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  if (encoder) ...[
                    Text(
                      'GPU 前向 ${data?.prefillGpuSeconds?.toStringAsFixed(3) ?? '—'} s',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(width: 12),
                  ],
                  Text(
                    '输入 ${data?.promptTokens ?? '—'}',
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(width: 12),
                  if (embedding && data?.totalRequests != null)
                    Text(
                      '成功嵌入请求 ${data?.totalRequests ?? '—'}',
                      style: theme.textTheme.bodySmall,
                    ),
                  if (!embedding) ...[
                    Text(
                      encoder
                          ? '输出 0（无文本生成）'
                          : '输出 ${data?.generatedTokens ?? '—'}',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(width: 12),
                    Text(
                      'prefill ${_rate(reading.minutePrefillPerSecond)}',
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(width: 12),
                    Text(
                      encoder
                          ? 'decode 不适用'
                          : 'decode ${_rate(reading.minuteDecodePerSecond)}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  if (!reading.stale &&
                      (reading.error != null || data?.notice != null))
                    Padding(
                      padding: const EdgeInsets.only(left: 8),
                      child: Tooltip(
                        message: reading.error ?? data!.notice!,
                        child: Icon(
                          Icons.info_outline,
                          size: 16,
                          color: reading.error == null
                              ? theme.colorScheme.onSurfaceVariant
                              : theme.colorScheme.error,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (data != null)
            _MemoryDetails(memory: data.memory, identity: target.identity),
          if (data != null) _SplashStatusDetails(data: data),
        ],
      ),
    );
  }
}

String _bytes(int bytes) =>
    formatByteSize(bytes, gibDecimals: 1, includeTib: true, tibDecimals: 1);

/// Explains why requests are queued: host memory pressure / paused KV growth
/// versus waiting for a free inference slot. Hidden when everything is normal.
class _AdmissionPressureBanner extends StatelessWidget {
  const _AdmissionPressureBanner({required this.data});
  final RuntimeTelemetry data;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final system = data.systemPressure;
    final engine = data.enginePressure;
    final pressure = system == 'critical' || engine == 'critical'
        ? 'critical'
        : system == 'warning' || engine == 'warning'
        ? 'warning'
        : null;
    final paused = data.growthAllowed == false;
    final waitingMemory = data.waitingMemory ?? 0;
    final waitingSlots = data.waitingConcurrency ?? 0;
    if (pressure == null &&
        !paused &&
        waitingMemory == 0 &&
        waitingSlots == 0) {
      return const SizedBox.shrink();
    }

    final critical = pressure == 'critical';
    final accent = critical ? theme.colorScheme.error : const Color(0xFFB26A00);
    final background = critical
        ? theme.colorScheme.errorContainer.withValues(alpha: 0.35)
        : const Color(0xFFFFF4E0);
    final darkBackground = critical
        ? theme.colorScheme.errorContainer.withValues(alpha: 0.35)
        : const Color(0xFF3A2E14);
    final isDark = theme.brightness == Brightness.dark;

    final pressureLabel = pressure == null
        ? (paused ? '内存池暂停扩张' : null)
        : '系统内存压力 $pressure${paused ? ' · 内存池暂停扩张' : ''}';
    final deficit = data.memoryClaimBytes;
    final waitLabel = waitingMemory > 0
        ? '$waitingMemory 个请求等内存${deficit != null && deficit > 0 ? '（尚缺 ${_bytes(deficit)}）' : ''} · 建议先释放内存，而非直接调高 --max-memory'
        : waitingSlots > 0
        ? '$waitingSlots 个请求等并发槽位'
        : null;

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(top: 6),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: isDark ? darkBackground : background,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (pressureLabel != null)
            Text(
              pressureLabel,
              style: theme.textTheme.bodySmall?.copyWith(
                color: accent,
                fontWeight: FontWeight.w600,
              ),
            ),
          if (waitLabel != null)
            Padding(
              padding: EdgeInsets.only(top: pressureLabel == null ? 0 : 2),
              child: Text(waitLabel, style: theme.textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}

class _MemoryDetails extends StatelessWidget {
  const _MemoryDetails({required this.memory, required this.identity});

  final RuntimeMemory? memory;
  final String identity;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final groups = memory?.groups ?? const <RuntimeMemoryGroup>[];
    final summary = memory?.summary;
    if (groups.isEmpty && summary == null) {
      return Padding(
        padding: const EdgeInsets.only(top: 6),
        child: Text('内存明细未上报', style: theme.textTheme.bodySmall),
      );
    }
    final title = Text('内存明细', style: theme.textTheme.bodyMedium);
    final subtitle = summary == null
        ? null
        : Text(
            '${summary.label} ${_memoryAmount(summary)}',
            style: theme.textTheme.bodySmall,
          );
    if (groups.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [title, ?subtitle],
        ),
      );
    }
    final tile = ExpansionTile(
      key: PageStorageKey('monitor-memory:$identity'),
      tilePadding: EdgeInsets.zero,
      minTileHeight: 32,
      title: title,
      subtitle: subtitle,
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final group in groups) ...[
          Padding(
            padding: const EdgeInsets.only(top: 8, bottom: 4),
            child: Text(switch (group.source) {
              RuntimeMemorySource.current => '运行分项',
              RuntimeMemorySource.budget => '内存预算',
              RuntimeMemorySource.startup => '启动分配（引擎日志）',
              RuntimeMemorySource.estimate => '引擎估算',
            }, style: theme.textTheme.labelMedium),
          ),
          LayoutBuilder(
            builder: (context, constraints) {
              const gap = 16.0;
              final scale = math.max(
                1.0,
                MediaQuery.textScalerOf(context).scale(12) / 12,
              );
              final columns = math.max(
                1,
                ((constraints.maxWidth + gap) / (216 * scale)).floor(),
              );
              final width =
                  (constraints.maxWidth - (columns - 1) * gap) / columns;
              return Wrap(
                spacing: gap,
                runSpacing: 4,
                children: [
                  for (final item in group.items)
                    SizedBox(
                      width: width,
                      child: Tooltip(
                        message: [
                          '${item.label} ${item.bytes} B',
                          if (item.limitBytes case final limit?) '上限 $limit B',
                          ?item.parameter,
                        ].join('\n'),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item.label,
                                    style: theme.textTheme.bodySmall,
                                  ),
                                  if (item.parameter case final parameter?)
                                    Text(
                                      parameter,
                                      style: theme.textTheme.bodySmall
                                          ?.copyWith(
                                            color: theme
                                                .colorScheme
                                                .onSurfaceVariant,
                                          ),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                _memoryAmount(item),
                                textAlign: TextAlign.end,
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ],
        if (groups.any((group) => group.source == RuntimeMemorySource.current))
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '分项可能包含同一块内存，请以引擎总量为准。',
              style: theme.textTheme.bodySmall,
            ),
          ),
      ],
    );
    return Material(type: MaterialType.transparency, child: tile);
  }

  static String _memoryAmount(RuntimeMemoryItem item) {
    final limit = item.limitBytes;
    final used = _bytes(item.bytes);
    return limit == null ? used : '$used / ${_bytes(limit)}';
  }
}

class _SplashStatusDetails extends StatelessWidget {
  const _SplashStatusDetails({required this.data});

  final RuntimeTelemetry data;

  @override
  Widget build(BuildContext context) {
    final details = [
      if (data.kvFormat case final format?) '实际 KV 缓存格式 $format',
      if (data.diskWrittenHourBytes case final bytes?)
        '磁盘缓存写入 1 小时 ${_bytes(bytes)}',
      if (data.diskWrittenDayBytes case final bytes?)
        '磁盘缓存写入 24 小时 ${_bytes(bytes)}',
      if (data.idleCachedCells case final cells?) '空闲状态缓存单元 $cells',
      if (data.ttftUnitWaitP50Ms case final wait?)
        '首 token 预填充单元等待 P50 ${wait.toStringAsFixed(1)} ms',
      if (data.reasoningEffort case final effort?) '强制思考强度 $effort',
    ];
    if (details.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(
        key: const Key('monitor-splash-status-details'),
        spacing: 12,
        runSpacing: 4,
        children: [
          for (final detail in details)
            Text(
              detail,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

String _rate(double? value) => value == null || !value.isFinite || value < 0
    ? '—'
    : value.toStringAsFixed(1);
