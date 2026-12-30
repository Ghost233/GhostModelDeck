import 'dart:math' as math;

import 'package:flutter/cupertino.dart' show CupertinoSlidingSegmentedControl;
import 'package:flutter/material.dart';

import '../engines/runtime_monitor_controller.dart';
import '../engines/engine_runtime.dart';
import 'byte_size_formatter.dart';
import 'monitor_instruments.dart';

enum _View { slots, requests, speed, memory }

String _rate(double? value) => value == null || !value.isFinite || value < 0
    ? '—'
    : value.toStringAsFixed(1);
String _size(int value) =>
    formatByteSize(value, gibDecimals: 1, includeTib: true, tibDecimals: 1);
String _clock(DateTime t) => [
  t.hour,
  t.minute,
  t.second,
].map((x) => x.toString().padLeft(2, '0')).join(':');

class MonitorTrends extends StatefulWidget {
  const MonitorTrends({super.key, required this.reading, required this.slots});
  final MonitorReading reading;
  final Widget slots;
  @override
  State<MonitorTrends> createState() => _MonitorTrendsState();
}

class _MonitorTrendsState extends State<MonitorTrends> {
  _View mode = _View.slots;
  MonitorSample? selected;
  String? focus;
  @override
  Widget build(BuildContext context) {
    final r = widget.reading;
    final d = r.displayTelemetry;
    final run = r.target.run;
    final encoder = d?.isEncoder == true;
    final embedding =
        d?.isEmbedding ??
        (run?.capabilities.contains(RuntimeCapability.embeddings) ?? false);
    final capacity = encoder
        ? d?.scoringBatchCapacity
        : d?.capacity ??
              run?.inferenceConcurrency ??
              r.target.configuredConcurrency;
    final httpOnly =
        embedding &&
        d?.running == null &&
        d?.applicationRequestsInFlight != null;
    final active = httpOnly ? d?.applicationRequestsInFlight : d?.running;
    final dark = Theme.of(context).brightness == Brightness.dark;
    final green = dark ? const Color(0xff56d4b0) : const Color(0xff00866d);
    final blue = dark ? const Color(0xff79baff) : const Color(0xff2874d8);
    final amber = dark ? const Color(0xffffc579) : const Color(0xffb66409);
    final violet = dark ? const Color(0xffc6a1ff) : const Color(0xff8456d5);
    final memory = d?.memory?.summary;
    final scale = math.max(
      1.0,
      MediaQuery.textScalerOf(context).scale(12) / 12,
    );

    // A missing rate is a sampling gap, not a change in model capability.
    final hasSpeed = !embedding;
    final choices = <_View, Widget>{
      _View.slots: const Text('实时进度'),

      _View.requests: const Text('请求趋势'),
      if (hasSpeed) _View.speed: const Text('速度趋势'),
      _View.memory: const Text('内存趋势'),
    };
    final view = choices.containsKey(mode) ? mode : _View.slots;
    final available = r.history;
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        monitorGrid([
          monitorTile(
            context,
            httpOnly
                ? 'HTTP 处理中'
                : encoder
                ? '活动评分'
                : embedding
                ? '嵌入处理中'
                : '处理中',
            Icons.layers_outlined,
            '${active ?? '—'}',
            green,
            httpOnly
                ? '含控制请求'
                : encoder
                ? '批量上限 ${capacity ?? '—'}'
                : '并发上限 ${capacity ?? '—'}',
            trend: encoder ? available.map((s) => s.running).toList() : null,
            level:
                !httpOnly &&
                    !encoder &&
                    active != null &&
                    capacity != null &&
                    capacity > 0
                ? active / capacity
                : null,
          ),
          _queueTile(context, r, blue, amber),
          if (hasSpeed)
            monitorTile(
              context,
              '预填充 · tok/s',
              Icons.south_west,
              _rate(
                available.lastOrNull?.prefill ??
                    (d?.promptTokens == null ? null : 0),
              ),
              blue,
              '输入 ${d?.promptTokens ?? '—'}',
              trend: available.map((s) => s.prefill).toList(),
            )
          else
            monitorTile(
              context,
              '输入 Token',
              Icons.south_west,
              '${d?.promptTokens ?? '—'}',
              blue,
              encoder ? '评分输入' : '累计输入',
            ),
          if (embedding)
            monitorTile(
              context,
              '成功嵌入',
              Icons.check_circle_outline,
              '${d?.totalRequests ?? '—'}',
              violet,
              '累计请求数',
            )
          else if (encoder)
            monitorTile(
              context,
              '已完成评分',
              Icons.fact_check_outlined,
              '${d?.completedScoringTasks ?? '—'}',
              violet,
              'GPU 前向 ${d?.prefillGpuSeconds?.toStringAsFixed(3) ?? '—'} s',
            )
          else
            monitorTile(
              context,
              '生成 · tok/s',
              Icons.north_east,
              _rate(
                available.lastOrNull?.decode ??
                    (d?.generatedTokens == null ? null : 0),
              ),
              violet,
              '输出 ${d?.generatedTokens ?? '—'}',
              trend: available.map((s) => s.decode).toList(),
            ),
        ]),
        const SizedBox(height: 10),
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            spacing: 10,
            children: [
              Flexible(
                fit: FlexFit.tight,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: CupertinoSlidingSegmentedControl<_View>(
                    groupValue: view,
                    onValueChanged: (v) {
                      if (v != null) {
                        setState(() {
                          mode = v;
                          focus = null;
                          selected = null;
                        });
                      }
                    },
                    children: choices,
                  ),
                ),
              ),
              if (hasSpeed)
                Visibility(
                  visible: !r.stale && d != null,
                  maintainSize: true,
                  maintainAnimation: true,
                  maintainState: true,
                  child: Text(
                    encoder ? '速度按最近一分钟计算' : '实时速度',
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
        SizedBox(
          height: 156 * scale,
          child: view == _View.slots
              ? widget.slots
              : available.isEmpty || (view == _View.memory && memory == null)
              ? Center(child: Text(view == _View.memory ? '暂无内存读数' : '等待采样'))
              : LayoutBuilder(
                  builder: (context, box) {
                    final count = (box.maxWidth / 22).floor().clamp(
                      2,
                      MonitorReading.historyLimit,
                    );
                    final rows = available
                        .skip(math.max(0, available.length - count))
                        .toList();
                    final current = rows.contains(selected)
                        ? selected!
                        : rows.last;
                    final allSeries = switch (view) {
                      _View.speed => [
                        ('预填充', blue, (MonitorSample s) => s.prefill),
                        if (!encoder)
                          ('生成', violet, (MonitorSample s) => s.decode),
                      ],
                      _View.memory => [
                        (
                          memory?.label ?? '内存',
                          violet,
                          (MonitorSample s) => s.memory?.toDouble(),
                        ),
                      ],
                      _ => [
                        (
                          '处理中',
                          green,
                          (MonitorSample s) => s.running?.toDouble(),
                        ),
                        (
                          '排队',
                          amber,
                          (MonitorSample s) => s.queued?.toDouble(),
                        ),
                      ],
                    };
                    final series = allSeries.length > 1 && focus != null
                        ? allSeries.where((s) => s.$1 == focus).toList()
                        : allSeries;
                    String format(double? v) => v == null
                        ? '—'
                        : switch (view) {
                            _View.speed => '${_rate(v)} tok/s',
                            _View.memory => _size(v.toInt()),
                            _ => v.toInt().toString(),
                          };
                    final values = [
                      for (final row in rows)
                        for (final item in series) item.$3(row),
                    ].whereType<double>();
                    final peak = values.fold(0.0, math.max);
                    final maxValue = peak > 0 ? peak : 1.0;
                    Widget column(int i) {
                      final sample = rows[i];
                      final chosen = sample == current;
                      final tip = [
                        _clock(sample.time),
                        for (final s in series)
                          '${s.$1} ${format(s.$3(sample))}',
                      ].join(' · ');
                      return Expanded(
                        child: Tooltip(
                          message: tip,
                          child: Semantics(
                            button: true,
                            selected: chosen,
                            child: InkWell(
                              key: Key('sample-$i'),
                              onTap: () => setState(
                                () => selected = i == rows.length - 1
                                    ? null
                                    : sample,
                              ),
                              child: ColoredBox(
                                color: chosen
                                    ? blue.withValues(alpha: 0.09)
                                    : Colors.transparent,
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    for (final s in series)
                                      Flexible(
                                        child: Container(
                                          margin: const EdgeInsets.symmetric(
                                            horizontal: 1,
                                          ),
                                          constraints: const BoxConstraints(
                                            maxWidth: 24,
                                          ),
                                          child: s.$3(sample) == null
                                              ? const FittedBox(
                                                  child: Text('—'),
                                                )
                                              : Container(
                                                  height:
                                                      74 *
                                                      (s.$3(sample)! / maxValue)
                                                          .clamp(0, 1),
                                                  decoration: BoxDecoration(
                                                    color: s.$2.withValues(
                                                      alpha: chosen ? 1 : 0.68,
                                                    ),
                                                    borderRadius:
                                                        const BorderRadius.vertical(
                                                          top: Radius.circular(
                                                            3,
                                                          ),
                                                        ),
                                                  ),
                                                ),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    }

                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          height: 48 * scale,
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            primary: false,
                            child: Row(
                              spacing: 12,
                              children: [
                                Text(
                                  _clock(current.time),
                                  style: theme.textTheme.titleSmall,
                                ),
                                for (final item in allSeries)
                                  if (allSeries.length == 1)
                                    Text(
                                      '${item.$1} ${format(item.$3(current))}',
                                      style: theme.textTheme.titleSmall
                                          ?.copyWith(color: item.$2),
                                    )
                                  else
                                    SizedBox(
                                      width: 180 * scale,
                                      child: TextButton.icon(
                                        key: ValueKey('focus-${item.$1}'),
                                        onPressed: () => setState(
                                          () => focus = focus == item.$1
                                              ? null
                                              : item.$1,
                                        ),
                                        style: TextButton.styleFrom(
                                          foregroundColor:
                                              focus == null || focus == item.$1
                                              ? item.$2
                                              : theme
                                                    .colorScheme
                                                    .onSurfaceVariant,
                                          backgroundColor: focus == item.$1
                                              ? item.$2.withValues(alpha: 0.1)
                                              : null,
                                        ),
                                        icon: Icon(
                                          focus == item.$1
                                              ? Icons.check_circle
                                              : Icons.circle,
                                          size: 10,
                                        ),
                                        label: monitorLine(
                                          '${item.$1} ${format(item.$3(current))}',
                                          theme.textTheme.labelLarge?.copyWith(
                                            color: item.$2,
                                          ),
                                        ),
                                      ),
                                    ),
                                if (current != rows.last)
                                  TextButton(
                                    onPressed: () =>
                                        setState(() => selected = null),
                                    child: const Text('回到最新'),
                                  ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        SizedBox(
                          height: 76,
                          child: Stack(
                            children: [
                              for (final y in [-1.0, 0.0, 1.0])
                                Align(
                                  alignment: Alignment(0, y),
                                  child: const Divider(height: 1),
                                ),
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (rows.length < count)
                                    Spacer(flex: count - rows.length),
                                  for (int i = 0; i < rows.length; i++)
                                    column(i),
                                ],
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 4),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          spacing: 8,
                          children: [
                            Expanded(
                              child: Text(
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                '最近 ${rows.length} 次变化 · ${allSeries.length == 1
                                    ? '点选查看'
                                    : focus == null
                                    ? '点击图例单独查看'
                                    : '再点图例恢复对比'}',
                                style: theme.textTheme.bodySmall,
                              ),
                            ),
                            Flexible(
                              child: monitorLine(
                                '峰值 ${format(values.isEmpty ? null : peak)}',
                                theme.textTheme.bodySmall,
                              ),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }
}

Widget _queueTile(
  BuildContext context,
  MonitorReading reading,
  Color blue,
  Color amber,
) {
  final data = reading.displayTelemetry;
  final queued = data?.queued;
  final unresponsive = reading.stale || reading.error != null;
  final levels = [data?.systemPressure, data?.enginePressure];
  final critical = levels.contains('critical');
  final warning = levels.contains('warning');
  final paused = data?.growthAllowed == false;
  final memoryWait = data?.waitingMemory ?? 0;
  final slotWait = data?.waitingConcurrency ?? 0;
  final deficit = data?.memoryClaimBytes;
  final memoryAlert =
      !unresponsive && (critical || warning || paused || memoryWait > 0);
  final color = memoryAlert && critical
      ? Theme.of(context).colorScheme.error
      : memoryAlert || (queued ?? 0) > 0 || slotWait > 0
      ? amber
      : blue;
  final caption = switch (data) {
    _ when unresponsive => '引擎无响应',
    null => '等待首次采样',
    _ when critical => '系统内存压力严重',
    _ when warning => '系统内存警告',
    _ when paused => '内存池暂停扩张',
    _ when memoryWait > 0 => '$memoryWait 个请求等内存',
    _ when slotWait > 0 => '$slotWait 个请求等并发槽位',
    _ => switch (queued) {
      null => '未上报队列',
      0 => '没有排队',
      _ => '请求排队中',
    },
  };
  final details = [
    if (critical || warning) '系统内存压力 ${critical ? 'critical' : 'warning'}',
    if (paused) '内存池暂停扩张',
    if (memoryWait > 0)
      '$memoryWait 个请求等内存${deficit != null && deficit > 0 ? '（尚缺 ${_size(deficit)}）' : ''} · 建议先释放内存，而非直接调高 --max-memory',
    if (slotWait > 0) '$slotWait 个请求等并发槽位',
  ];
  return monitorTile(
    context,
    '等待处理',
    memoryAlert ? Icons.warning_amber_rounded : Icons.hourglass_bottom,
    '${queued ?? '—'}',
    color,
    caption,
    captionColor: memoryAlert ? color : null,
    captionTooltip: unresponsive
        ? reading.error
        : details.isEmpty
        ? null
        : details.join(' · '),
    trend: reading.history.map((s) => s.queued).toList(),
  );
}
