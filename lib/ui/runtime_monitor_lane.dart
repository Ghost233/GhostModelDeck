import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../engines/runtime_monitor.dart';
import '../engines/runtime_monitor_progress.dart';

/// Lane palette: prefill green, decode cyan, prior KV blue. The attention
/// thresholds stay amber/red so the fills never collide with them.
const Color kLanePrefill = Color(0xFF43A047);
const Color kLaneDecode = Color(0xFF00ACC1);
const Color kLanePriorKv = Color(0xFF1E88E5);

/// One lane: a text line over a KV bar with 50% and 80% attention lines.
class LaneRow extends StatelessWidget {
  const LaneRow({
    super.key,
    this.request,
    required this.progress,
    required this.kvCapacityTokens,
    required this.scale,
    this.idle = false,
    this.encoder = false,
    this.embedding = false,
    this.slotNumber,
    this.unknownLabel = '状态 —',
  });

  final RequestProgress? request;
  final LaneProgress? progress;
  final int? kvCapacityTokens;
  final double scale;

  /// True when the engine reports a free lane; the row then shows 空闲.
  final bool idle;
  final bool encoder;
  final bool embedding;
  final int? slotNumber;
  final String unknownLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final request = this.request;
    final phase = request?.phase;
    final dualPhase =
        request != null &&
        !encoder &&
        !embedding &&
        (phase == RequestPhase.prefill || phase == RequestPhase.decode);
    final label = request == null
        ? (idle ? '空闲' : unknownLabel)
        : embedding
        ? switch (request.embeddingStage) {
            EmbeddingStage.preparing => '准备输入',
            EmbeddingStage.embedding => '嵌入计算',
            EmbeddingStage.responding => '组装响应',
            null => '处理中',
          }
        : switch (phase!) {
            RequestPhase.queued => '排队',
            RequestPhase.prefill => encoder ? '评分中' : 'prefill',
            RequestPhase.decode => encoder ? 'decode' : 'prefill',
            RequestPhase.running => encoder ? '处理中' : '运行',
          };
    final amount = request == null
        ? null
        : embedding
        ? _embeddingAmount(request)
        : encoder
        ? '输入 ${request.promptTokens ?? '—'} token'
        : dualPhase
        ? '${request.processedTokens ?? (phase == RequestPhase.decode ? request.promptTokens : null) ?? '—'} / ${request.promptTokens ?? '—'} token'
        : null;
    final eta = request != null && phase == RequestPhase.prefill
        ? _eta(request, progress)
        : null;
    final elapsed = request == null
        ? null
        : _elapsed(request, embedding: embedding);
    final style = theme.textTheme.bodySmall?.copyWith(height: 1.2);
    final boldStyle = style?.copyWith(fontWeight: FontWeight.w600);
    final labelStyle = style;
    final amountStyle = dualPhase ? boldStyle : style;
    final generated =
        request?.generatedTokens ?? (phase == RequestPhase.prefill ? 0 : null);
    return Padding(
      padding: EdgeInsets.symmetric(vertical: 2 * scale),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 6,
            runSpacing: 2,
            children: [
              if (slotNumber case final slot?)
                Text('槽位 $slot', style: boldStyle),
              Text(label, style: labelStyle),
              if (amount != null) Text(amount, style: amountStyle),
              if (dualPhase) ...[
                const SizedBox(width: 4),
                Text('decode', style: boldStyle),
                Text('${generated ?? '—'}', style: style),
              ],
              if (eta != null) ...[Text(eta, style: style)],
              if (elapsed != null) ...[
                Text(
                  elapsed,
                  style: style?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
          if (!encoder && !embedding)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: SizedBox(
                height: 6,
                child: _KvBar(
                  request: request,
                  progress: progress,
                  capacity: kvCapacityTokens,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// Seconds left before this lane finishes prefill, from its own rate.
  static String? _eta(RequestProgress request, LaneProgress? progress) {
    final rate = progress?.tokensPerSecond;
    final remaining =
        request.promptTokens == null || request.processedTokens == null
        ? null
        : request.promptTokens! - request.processedTokens!;
    if (rate == null || rate <= 0 || remaining == null || remaining <= 0) {
      return null;
    }
    return '预计 ~${(remaining / rate).round()}s';
  }

  static String? _embeddingAmount(RequestProgress request) {
    final total = request.promptTokens;
    if (total == null || total <= 0) return null;
    final done = request.processedTokens;
    return done == null || done < 0 || done > total
        ? '输入 $total token'
        : '$done / $total token';
  }

  static String? _elapsed(RequestProgress request, {required bool embedding}) {
    final ms = request.elapsedMs;
    if (ms == null) return null;
    if (embedding && ms < 1000) return '已用 ${ms.round()} ms';
    final seconds = (ms / 1000).round();
    return seconds < 60
        ? '已用 ${seconds}s'
        : '已用 ${seconds ~/ 60}m${seconds % 60}s';
  }
}

/// KV share bar: prior sample blue, new this sample green (prefill) or cyan
/// (decode), with amber at 50% and red at 80% of instance KV capacity.
class _KvBar extends StatelessWidget {
  const _KvBar({this.request, required this.progress, required this.capacity});

  final RequestProgress? request;
  final LaneProgress? progress;
  final int? capacity;

  @override
  Widget build(BuildContext context) {
    final kv = progress?.kvTokens;
    final prior = progress?.priorKvTokens;
    final usable = capacity != null && capacity! > 0;
    final description = request == null
        ? 'KV 空闲'
        : usable && kv != null
        ? 'KV 估算 $kv / $capacity token（上下文上限）；蓝色为上次采样，绿色或青色为新增'
        : 'KV 占用或上下文上限未提供';
    return Tooltip(
      message: description,
      child: Semantics(
        label: description,
        child: LayoutBuilder(
          builder: (context, constraints) => CustomPaint(
            size: Size(constraints.maxWidth, 6),
            painter: _KvBarPainter(
              ratio: usable && kv != null ? kv / capacity! : null,
              priorRatio: usable && prior != null ? prior / capacity! : null,
              decoding: request?.phase == RequestPhase.decode,
              trackColor: Theme.of(context).colorScheme.surfaceContainerHigh,
            ),
          ),
        ),
      ),
    );
  }
}

class _KvBarPainter extends CustomPainter {
  const _KvBarPainter({
    required this.ratio,
    required this.priorRatio,
    required this.decoding,
    required this.trackColor,
  });

  final double? ratio;
  final double? priorRatio;
  final bool decoding;
  final Color trackColor;

  static const double _warn = 0.5;
  static const double _critical = 0.8;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(
      Rect.fromLTWH(0, 0, size.width, size.height),
      Paint()..color = trackColor,
    );
    double clamp(double value) => math.min(1, math.max(0, value));
    final current = ratio == null ? 0.0 : size.width * clamp(ratio!);
    final prior = priorRatio == null
        ? 0.0
        : math.min(current, size.width * clamp(priorRatio!));
    if (prior > 0) {
      canvas.drawRect(
        Rect.fromLTWH(0, 0, prior, size.height),
        Paint()..color = kLanePriorKv,
      );
    }
    if (ratio != null && ratio! > 0) {
      final to = current;
      canvas.drawRect(
        Rect.fromLTRB(prior, 0, to, size.height),
        Paint()..color = decoding ? kLaneDecode : kLanePrefill,
      );
    }
    for (final entry in [
      (_warn, const Color(0xFFFFB300)),
      (_critical, const Color(0xFFE53935)),
    ]) {
      final x = size.width * entry.$1;
      final paint = Paint()
        ..color = entry.$2
        ..strokeWidth = 1.2;
      for (double y = 0; y < size.height; y += 3) {
        canvas.drawLine(
          Offset(x, y),
          Offset(x, math.min(y + 2, size.height)),
          paint,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_KvBarPainter old) =>
      old.ratio != ratio ||
      old.priorRatio != priorRatio ||
      old.decoding != decoding ||
      old.trackColor != trackColor;
}
