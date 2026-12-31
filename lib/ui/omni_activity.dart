import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart' show CupertinoSlidingSegmentedControl;

import '../engines/omni_engine_models.dart';
import 'monitor_instruments.dart';

String _ms(double? v) =>
    v == null ? '—' : '${v.toStringAsFixed(v == v.roundToDouble() ? 0 : 1)} ms';
String _percent(double v) {
  final percent = v * 100;
  if (percent > 0 && percent < 0.01) return '<0.01%';
  if (percent > 99.99 && percent < 100) return '>99.99%';
  return '${percent.toStringAsFixed(percent == percent.roundToDouble() ? 0 : 2)}%';
}

Color _color(BuildContext context, OmniFrameKind kind) {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return switch (kind) {
    OmniFrameKind.listen =>
      dark ? const Color(0xff79baff) : const Color(0xff2874d8),
    OmniFrameKind.listenForced =>
      dark ? const Color(0xffc6a1ff) : const Color(0xff8456d5),
    OmniFrameKind.speak =>
      dark ? const Color(0xff56d4b0) : const Color(0xff00866d),
    OmniFrameKind.fcUnit =>
      dark ? const Color(0xffffc579) : const Color(0xffb66409),
    _ => Theme.of(context).colorScheme.outline,
  };
}

class OmniActivity extends StatelessWidget {
  const OmniActivity({super.key, required this.data});
  final OmniTelemetry data;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final live = data.live;
    final frames = data.frames;
    final last = frames.lastOrNull;
    final ended = data.sessionEnded && last != null;
    final idle = ended || (live?.sessions == 0 && last == null);
    final session = data.session;
    final stalled = live?.isStalled == true;
    final phase = last?.kind ?? OmniFrameKind.unknown;
    final tone = stalled ? colors.error : _color(context, phase);
    final (icon, state) = switch (phase) {
      OmniFrameKind.speak => (Icons.graphic_eq_rounded, '正在说话'),
      OmniFrameKind.listen => (Icons.hearing_rounded, '正在听'),
      OmniFrameKind.listenForced => (Icons.headphones_rounded, '强制聆听'),
      OmniFrameKind.init => (Icons.hourglass_top, '正在初始化'),
      OmniFrameKind.fcUnit => (Icons.bolt_rounded, '工具调用模式'),
      _ => (
        Icons.pause_circle_outline,
        idle
            ? '空闲'
            : last == null
            ? '等待数据'
            : '阶段未知',
      ),
    };
    final p = session?.pSpeak;
    final threshold = session?.lsThreshold;
    final used = last?.nPast;
    final capacity = data.launchOptions.contextSize;
    final ratio = used == null || capacity <= 0 ? null : used / capacity;
    final blue = _color(context, OmniFrameKind.listen);
    final green = _color(context, OmniFrameKind.speak);
    final violet = _color(context, OmniFrameKind.listenForced);
    Widget small(String text) => Text(text, style: theme.textTheme.bodySmall);
    final cards = [
      monitorTile(
        context,
        '听说状态',
        stalled ? Icons.warning_amber_rounded : icon,
        ended
            ? '会话已结束'
            : stalled
            ? '已卡顿'
            : state,
        tone,
        ended
            ? '上次会话 · ${last.kind.label}'
            : stalled
            ? '等待 ${_ms(live?.oldestStallMs)}'
            : idle
            ? '等待连接'
            : live?.sessions == null
            ? '会话状态未知'
            : '${live!.sessions} 个活跃会话',
      ),
      monitorTile(
        context,
        '最近一帧',
        Icons.timer_outlined,
        _ms(last?.wallMs),
        blue,
        last == null ? '尚无耗时记录' : '第 ${last.frame} 帧',
      ),
      monitorTile(
        context,
        '说话概率',
        Icons.record_voice_over_outlined,
        p == null ? '—' : _percent(p),
        green,
        threshold == null ? '阈值未上报' : '说话阈值 ${_percent(threshold)}',
        level: p,
        marker: threshold,
      ),
      monitorTile(
        context,
        '上下文占用',
        Icons.memory_rounded,
        ratio == null ? '—' : _percent(ratio),
        ratio != null && ratio >= 1 ? colors.error : violet,
        used == null ? '容量 $capacity Token' : '$used / $capacity Token',
        level: ratio,
      ),
    ];
    final profile = last?.profile;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        monitorGrid(cards),
        if (data.inputTokens > 0 || data.outputTokens > 0)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(
              spacing: 18,
              runSpacing: 4,
              children: [
                small('累计输入 ${data.inputTokens} Token'),
                small('累计解码 ${data.outputTokens} Token'),
                if (profile != null && profile.prefill > 0)
                  small(
                    '末帧预填充 ${(1000 * profile.input / profile.prefill).toStringAsFixed(1)} Token/s',
                  ),
                if (profile != null && profile.decode > 0)
                  small(
                    '末帧解码 ${(1000 * profile.output / profile.decode).toStringAsFixed(1)} Token/s',
                  ),
              ],
            ),
          ),
        if (data.liveError != null ||
            data.metricsError != null ||
            live?.stallCheckOff == true)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              [
                if (data.liveError != null) '会话状态读取失败',
                if (data.metricsError != null) '帧数据读取失败',
                if (live?.stallCheckOff == true) '卡顿检测已关闭',
              ].join(' · '),
              style: theme.textTheme.bodyMedium?.copyWith(color: colors.error),
            ),
          ),
        const SizedBox(height: 10),
        if (frames.isNotEmpty)
          _History(
            key: ValueKey(data.metricsSessionDir ?? session?.sessionId),
            frames: frames,
          )
        else
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.bar_chart_rounded, color: colors.outline),
                const SizedBox(width: 8),
                Flexible(child: small(idle ? '会话开始后显示听说变化和耗时' : '等待第一帧完成')),
              ],
            ),
          ),
      ],
    );
  }
}

class _History extends StatefulWidget {
  const _History({super.key, required this.frames});
  final List<OmniFrameMetric> frames;
  @override
  State<_History> createState() => _HistoryState();
}

class _HistoryState extends State<_History> {
  int? selected;
  int metric = 0;
  double? measure(OmniFrameMetric f) => switch (metric) {
    1 => f.nPast?.toDouble(),
    2 => f.ttsTokens?.toDouble(),
    _ => f.wallMs,
  };
  String display(OmniFrameMetric f) => metric == 0
      ? _ms(f.wallMs)
      : measure(f) == null
      ? '—'
      : '${measure(f)!.toInt()} Token';
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return LayoutBuilder(
      builder: (context, box) {
        final count = (box.maxWidth / 18).floor().clamp(5, 32);
        final rows = widget.frames
            .skip(math.max(0, widget.frames.length - count))
            .toList();
        final frame =
            rows.where((f) => f.frame == selected).firstOrNull ?? rows.last;
        final peak = rows.map(measure).whereType<double>().fold(0.0, math.max);
        final top = math.max(1, peak.ceil());
        const plotHeight = 99.0;
        final latest = frame == rows.last;
        final scale = math.max(
          1.0,
          MediaQuery.textScalerOf(context).scale(12) / 12,
        );
        final axis = theme.textTheme.bodySmall?.copyWith(fontSize: 12);
        Widget legend(OmniFrameKind k) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.circle, size: 9, color: _color(context, k)),
            const SizedBox(width: 4),
            Text(switch (k) {
              OmniFrameKind.listen => '聆听',
              OmniFrameKind.speak => '说话',
              OmniFrameKind.listenForced => '强制聆听',
              OmniFrameKind.fcUnit => '工具调用',
              OmniFrameKind.init => '准备中',
              _ => '未知',
            }, style: axis),
          ],
        );
        Widget bar(OmniFrameMetric f) {
          final color = _color(context, f.kind);
          final value = measure(f);
          final chosen = f == frame;
          final name = '第 ${f.frame} 帧 · ${f.kind.label} · ${display(f)}';
          return Tooltip(
            message: name,
            child: Semantics(
              selected: chosen,
              button: true,
              child: InkWell(
                key: Key('omni-bar-${f.frame}'),
                onTap: () =>
                    setState(() => selected = f == rows.last ? null : f.frame),
                child: Container(
                  margin: const EdgeInsets.symmetric(horizontal: 1),
                  decoration: BoxDecoration(
                    color: chosen ? color.withValues(alpha: 0.11) : null,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      if (value == null)
                        Text('—', style: axis)
                      else
                        Container(
                          height: plotHeight * value / top,
                          constraints: const BoxConstraints(maxWidth: 36),
                          margin: const EdgeInsets.symmetric(horizontal: 1),
                          decoration: BoxDecoration(
                            color: chosen
                                ? color
                                : color.withValues(alpha: 0.65),
                            borderRadius: const BorderRadius.vertical(
                              top: Radius.circular(4),
                            ),
                          ),
                        ),
                      const SizedBox(height: 5),
                      Container(
                        height: 6,
                        decoration: BoxDecoration(
                          color: color,
                          borderRadius: BorderRadius.circular(2),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        Widget stage(String name, double? ms, Color color) {
          final maxValue = [
            frame.wallMs,
            frame.prefillMs,
            frame.generateMs,
            frame.queueMs,
          ].whereType<double>().fold(1.0, math.max);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                children: [
                  Text(name, style: axis),
                  Text(_ms(ms), style: theme.textTheme.labelMedium),
                ],
              ),
              const SizedBox(height: 6),
              LinearProgressIndicator(
                value: (ms ?? 0) / maxValue,
                color: color,
                backgroundColor: colors.onSurface.withValues(alpha: 0.08),
                minHeight: 6,
                borderRadius: BorderRadius.circular(4),
              ),
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              runSpacing: 6,
              children: [
                CupertinoSlidingSegmentedControl<int>(
                  groupValue: metric,
                  onValueChanged: (v) {
                    if (v != null) setState(() => metric = v);
                  },
                  children: const {
                    0: Text('帧耗时'),
                    1: Text('上下文'),
                    2: Text('语音'),
                  },
                ),
                Wrap(
                  spacing: 12,
                  runSpacing: 4,
                  children: [
                    for (final k in OmniFrameKind.values)
                      if (rows.any((f) => f.kind == k)) legend(k),
                  ],
                ),
              ],
            ),
            const SizedBox(height: 7),
            Text(switch (metric) {
              1 => '上下文占用 · Token',
              2 => '语音合成 · Token',
              _ => '每帧总耗时 · 毫秒',
            }, style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  height: plotHeight + 5,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Text(
                        peak == 0
                            ? '—'
                            : metric == 0
                            ? '$top ms'
                            : '$top',
                        style: axis,
                      ),
                      Text('0', style: axis),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    children: [
                      SizedBox(
                        height: plotHeight + 11,
                        child: Stack(
                          children: [
                            for (final y in const [
                              0.0,
                              plotHeight / 2,
                              plotHeight,
                            ])
                              Positioned(
                                top: y,
                                left: 0,
                                right: 0,
                                child: Divider(
                                  color: colors.outlineVariant,
                                  height: 1,
                                ),
                              ),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final f in rows) Expanded(child: bar(f)),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 5),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          if (rows.length > 1)
                            Text('#${rows.first.frame}', style: axis),
                          Text('最新 #${rows.last.frame}', style: axis),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            DecoratedBox(
              decoration: BoxDecoration(
                color: colors.onSurface.withValues(alpha: 0.035),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 7,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      spacing: 10,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Icon(
                          Icons.circle,
                          size: 10,
                          color: _color(context, frame.kind),
                        ),
                        Text(
                          '第 ${frame.frame} 帧 · ${frame.kind.label}',
                          style: theme.textTheme.titleSmall,
                        ),
                        Text(
                          display(frame),
                          style: theme.textTheme.titleMedium,
                        ),
                        if (latest)
                          Text('点选柱子查看历史帧', style: axis)
                        else
                          TextButton(
                            onPressed: () => setState(() => selected = null),
                            child: const Text('回到最新'),
                          ),
                      ],
                    ),
                    if (frame.profile case final p?)
                      Wrap(
                        spacing: 14,
                        runSpacing: 4,
                        children: [
                          Text(
                            '输入 ${p.input} · 解码 ${p.output} Token',
                            style: axis,
                          ),
                          if (p.audioTokens != null)
                            Text('音频 ${p.audioTokens} Token', style: axis),
                          if (p.imageTokens != null && p.imageTokens! > 0)
                            Text('缩略图 ${p.imageTokens} Token', style: axis),
                          if (p.vision != null)
                            Text('视觉编码 ${_ms(p.vision)}', style: axis),
                          if (p.audio != null)
                            Text('音频编码 ${_ms(p.audio)}', style: axis),
                          if (p.probability != null)
                            Text(
                              '说话概率 ${_percent(p.probability!)}',
                              style: axis,
                            ),
                        ],
                      ),
                    const SizedBox(height: 7),
                    Wrap(
                      spacing: 18,
                      runSpacing: 10,
                      children: [
                        for (final item in [
                          (
                            '预填充',
                            frame.prefillMs,
                            _color(context, OmniFrameKind.listen),
                          ),
                          (
                            frame.profile == null ? '生成' : '解码',
                            frame.generateMs,
                            _color(context, OmniFrameKind.speak),
                          ),
                          (
                            '排队',
                            frame.queueMs,
                            _color(context, OmniFrameKind.fcUnit),
                          ),
                        ])
                          SizedBox(
                            width: box.maxWidth < 520 * scale
                                ? box.maxWidth - 28
                                : (box.maxWidth - 66) / 3,
                            child: stage(item.$1, item.$2, item.$3),
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
