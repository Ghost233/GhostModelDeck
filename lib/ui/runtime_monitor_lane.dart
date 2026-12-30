import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../engines/runtime_monitor.dart';
import 'monitor_instruments.dart';
import '../engines/runtime_monitor_progress.dart';

/// Lane palette: prefill green, decode cyan, prior KV blue. The attention
/// thresholds stay amber/red so the fills never collide with them.
const Color kLanePrefill = Color(0xFF43A047);
const Color kLaneDecode = Color(0xFF00ACC1);
const Color kLanePriorKv = Color(0xFF1E88E5);

/// A slot summary above its input progress or KV occupancy track.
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
    final inputTokens = request?.promptTokens;
    final processedTokens = request?.processedTokens;
    final inputProgress =
        embedding &&
            inputTokens != null &&
            inputTokens > 0 &&
            processedTokens != null &&
            processedTokens >= 0 &&
            processedTokens <= inputTokens
        ? processedTokens / inputTokens
        : null;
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
    var prefillTotal = request?.promptTokens;
    var prefillProcessed =
        request?.processedTokens ??
        (phase == RequestPhase.decode ? prefillTotal : null);
    final cachedPromptTokens = request?.cachedPromptTokens;
    final showCache =
        dualPhase &&
        prefillTotal != null &&
        cachedPromptTokens != null &&
        cachedPromptTokens >= 0 &&
        cachedPromptTokens <= prefillTotal;
    if (showCache) {
      prefillTotal -= cachedPromptTokens;
      prefillProcessed = (prefillProcessed == null)
          ? null
          : (prefillProcessed - cachedPromptTokens).clamp(0, prefillTotal);
    }
    final amount = request == null
        ? null
        : embedding
        ? _embeddingAmount(request, inputProgress)
        : encoder
        ? '输入 ${request.promptTokens ?? '—'} token'
        : dualPhase
        ? '${prefillProcessed ?? '—'} / ${prefillTotal ?? '—'} token'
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
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            primary: false,
            child: Row(
              children: [
                if (slotNumber case final slot?)
                  SizedBox(
                    width: 78 * scale,
                    child: monitorLine('槽位 $slot', boldStyle),
                  ),
                SizedBox(
                  width: (embedding ? 100 : 62) * scale,
                  child: monitorLine(label, labelStyle),
                ),
                SizedBox(
                  width: (embedding ? 226 : 180) * scale,
                  child: amount == null
                      ? null
                      : monitorLine(amount, amountStyle),
                ),
                if (!encoder && !embedding) ...[
                  SizedBox(
                    width: 56 * scale,
                    child: dualPhase ? monitorLine('decode', boldStyle) : null,
                  ),
                  SizedBox(
                    width: 72 * scale,
                    child: dualPhase
                        ? monitorLine('${generated ?? '—'}', style)
                        : null,
                  ),
                ],
                SizedBox(
                  width: 108 * scale,
                  child: elapsed == null
                      ? null
                      : monitorLine(
                          elapsed,
                          style?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                ),
                if (!encoder && !embedding)
                  SizedBox(
                    width: 106 * scale,
                    child: eta == null ? null : monitorLine(eta, style),
                  ),
                if (showCache)
                  monitorLine('cache $cachedPromptTokens token', style),
              ],
            ),
          ),
          if (!encoder)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: SizedBox(
                height: 6,
                child: _LaneBar(
                  request: request,
                  progress: progress,
                  capacity: kvCapacityTokens,
                  embedding: embedding,
                  inputProgress: inputProgress,
                  idle: idle,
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

  static String? _embeddingAmount(RequestProgress request, double? progress) {
    final total = request.promptTokens;
    if (total == null || total <= 0) return null;
    return progress == null
        ? '输入 $total token'
        : '${request.processedTokens} / $total token';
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

class _LaneBar extends StatelessWidget {
  const _LaneBar({
    required this.request,
    required this.progress,
    required this.capacity,
    required this.embedding,
    required this.inputProgress,
    required this.idle,
  });

  final RequestProgress? request;
  final LaneProgress? progress;
  final int? capacity;
  final bool embedding;
  final double? inputProgress;
  final bool idle;

  @override
  Widget build(BuildContext context) {
    final kv = progress?.kvTokens;
    final prior = progress?.priorKvTokens;
    final usable = capacity != null && capacity! > 0;
    final description = embedding
        ? request == null
              ? (idle ? '槽位空闲' : '槽位状态未提供')
              : inputProgress == null
              ? '处理中，输入进度未提供'
              : '输入处理 ${request!.processedTokens} / ${request!.promptTokens} token'
        : request == null
        ? 'KV 空闲'
        : usable && kv != null
        ? 'KV 估算 $kv / $capacity token（上下文上限）；蓝色为上次采样，绿色或青色为新增'
        : 'KV 占用或上下文上限未提供';
    final trackColor = Theme.of(context).colorScheme.surfaceContainerHigh;
    final indeterminate =
        embedding &&
        request != null &&
        inputProgress == null &&
        TickerMode.valuesOf(context).enabled &&
        !MediaQuery.disableAnimationsOf(context);
    return Tooltip(
      message: description,
      child: Semantics(
        label: description,
        child: indeterminate
            ? LinearProgressIndicator(
                backgroundColor: trackColor,
                color: kLanePrefill,
                borderRadius: BorderRadius.zero,
                trackGap: 0,
              )
            : LayoutBuilder(
                builder: (context, constraints) => CustomPaint(
                  size: Size(constraints.maxWidth, 6),
                  painter: _LaneBarPainter(
                    ratio: embedding
                        ? inputProgress
                        : usable && kv != null
                        ? kv / capacity!
                        : null,
                    priorRatio: !embedding && usable && prior != null
                        ? prior / capacity!
                        : null,
                    fillColor:
                        !embedding && request?.phase == RequestPhase.decode
                        ? kLaneDecode
                        : kLanePrefill,
                    trackColor: trackColor,
                    showKvThresholds: !embedding,
                  ),
                ),
              ),
      ),
    );
  }
}

class _LaneBarPainter extends CustomPainter {
  const _LaneBarPainter({
    required this.ratio,
    required this.priorRatio,
    required this.fillColor,
    required this.trackColor,
    required this.showKvThresholds,
  });

  final double? ratio;
  final double? priorRatio;
  final Color fillColor;
  final Color trackColor;
  final bool showKvThresholds;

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
        Paint()..color = fillColor,
      );
    }
    if (!showKvThresholds) return;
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
  bool shouldRepaint(_LaneBarPainter old) =>
      old.ratio != ratio ||
      old.priorRatio != priorRatio ||
      old.fillColor != fillColor ||
      old.trackColor != trackColor ||
      old.showKvThresholds != showKvThresholds;
}
