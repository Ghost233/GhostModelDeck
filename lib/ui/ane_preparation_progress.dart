import 'dart:async';

import 'package:flutter/material.dart';

import '../engines/ane_progress.dart';
import 'byte_size_formatter.dart';

/// The engine reports stages, but no within-graph completion percentage.
class AnePreparationProgress extends StatefulWidget {
  const AnePreparationProgress({
    super.key,
    required this.phase,
    this.name,
    this.startedAt,
    this.progress,
    this.detailed = false,
  });
  final String phase;
  final String? name;
  final DateTime? startedAt;
  final AneProgress? progress;
  final bool detailed;
  @override
  State<AnePreparationProgress> createState() => _AnePreparationProgressState();
}

class _AnePreparationProgressState extends State<AnePreparationProgress> {
  late final Timer _timer;
  final _opened = DateTime.now();
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!TickerMode.valuesOf(context).enabled) return;
      widget.progress?.sample(DateTime.now());
      setState(() {});
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final now = DateTime.now();
    final p = widget.progress;
    final live = p != null && p.known;
    final phase = widget.detailed && live ? p.phase! : widget.phase;
    final clock =
        '已等待 ${_duration(now.difference(widget.startedAt ?? p?.started ?? _opened))}';
    final estimate = p?.estimate(now);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.name case final name?)
            Tooltip(
              message: name,
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleSmall,
              ),
            ),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            spacing: 12,
            runSpacing: 4,
            children: [
              Text(phase, style: theme.textTheme.bodyMedium),
              Text(
                clock,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          LinearProgressIndicator(
            backgroundColor: theme.colorScheme.outlineVariant,
            value: estimate == null ? null : estimate.percent / 100,
            semanticsLabel: estimate == null
                ? '$phase · $clock'
                : '$phase · 预计整体进度 · $clock',
            borderRadius: BorderRadius.circular(3),
          ),
          if (live) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 12,
              runSpacing: 3,
              alignment: WrapAlignment.spaceBetween,
              children: [
                Text(
                  '已完成 ${p.completed.length}/${p.buckets.length} 档',
                  style: theme.textTheme.bodyMedium,
                ),
                if (p.bucketStart case final at?)
                  Text(
                    '本档 ${_duration(now.difference(at))}',
                    style: theme.textTheme.bodyMedium,
                  ),
                Text(
                  p.cacheBytes == null
                      ? '本地缓存待核实'
                      : '本地缓存 ${formatByteSize(p.cacheBytes!)}',
                  style: theme.textTheme.bodyMedium,
                ),
                if (p.compiling)
                  Text(
                    _estimateLabel(p, now),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
              ],
            ),
            if (p.compiling)
              Text(
                _activity(p, now),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: p.activity.quiet(now)
                      ? (theme.brightness == Brightness.dark
                            ? Colors.amber.shade200
                            : Colors.orange.shade900)
                      : theme.colorScheme.onSurfaceVariant,
                ),
              ),
            if (widget.detailed) ...[
              const SizedBox(height: 6),
              _BucketDetails(p),
            ],
          ],
        ],
      ),
    );
  }
}

String _duration(Duration d) {
  final s = d.inSeconds.clamp(0, 1 << 40);
  return '${s ~/ 60} 分 ${(s % 60).toString().padLeft(2, '0')} 秒';
}

String _activity(AneProgress p, DateTime now) {
  final a = p.activity;
  final cpu = a.cpu;
  if (cpu == null) {
    return now.difference(p.compileStart!).inSeconds < 4
        ? '正在采样系统编译器…'
        : '系统编译器活动未知 · 继续等待';
  }
  final seconds = a.lastActive == null
      ? null
      : now.difference(a.lastActive!).inSeconds;
  final ago = seconds == null
      ? ''
      : seconds < 3
      ? ' · 刚刚有活动'
      : ' · $seconds 秒前有活动';
  if (a.quiet(now)) return '共享编译器 90 秒内未见活动$ago · 可能在排队';
  return '共享编译器 CPU ${cpu.toStringAsFixed(1)}%$ago';
}

String _estimateLabel(AneProgress p, DateTime now) {
  final estimate = p.estimate(now);
  if (estimate != null) {
    return '约 ${estimate.percent}% · 预计还需${estimate.seconds < 60 ? '不到 1 分钟' : '约 ${(estimate.seconds / 60).ceil()} 分钟'}';
  }
  final weight = p.weights[p.current];
  if (weight != null &&
      now.difference(p.compileStart!).inMilliseconds >= weight) {
    return '已超过历史均值，继续等待';
  }
  if (!p.buckets.every(p.weights.containsKey)) return '历史样本不足，暂不估时';
  return '等待编译反馈';
}

class _BucketDetails extends StatelessWidget {
  const _BucketDetails(this.p);
  final AneProgress p;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 14,
          runSpacing: 4,
          children: [
            if (p.modelBytes case final bytes?)
              Text(
                '本档模型 ${formatByteSize(bytes)}',
                style: theme.textTheme.bodyMedium,
              ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            for (final n in p.buckets)
              Builder(
                builder: (context) {
                  final done = p.completed[n],
                      active = n == p.current && done == null;
                  final ms = p.compiledMs[n];
                  final status = done ?? (active ? p.stage : '待处理');
                  return Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(6),
                      color: active
                          ? theme.colorScheme.primaryContainer
                          : theme.colorScheme.surfaceContainer,
                    ),
                    child: Text(
                      '$n · $status${ms == null ? '' : ' ${(ms / 1000).toStringAsFixed(1)} 秒'}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: active
                            ? theme.colorScheme.onPrimaryContainer
                            : null,
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
        if (p.compiling)
          Text(
            'CPU 可能包含其他任务。缓存含已存在的文件，大小不代表编译进度。',
            style: theme.textTheme.bodySmall,
          ),
      ],
    );
  }
}
