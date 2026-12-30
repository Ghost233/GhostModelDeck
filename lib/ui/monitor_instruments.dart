import 'package:flutter/material.dart';

import '../engines/runtime_monitor_controller.dart' show MonitorReading;

/// Keep a readout to one line even when digits or fallback fonts change.
Widget monitorLine(
  String text,
  TextStyle? style, {
  TextAlign? align,
  String? tooltip,
}) => Tooltip(
  message: tooltip ?? text,
  child: Text(
    text,
    style: style,
    textAlign: align,
    maxLines: 1,
    softWrap: false,
    overflow: TextOverflow.ellipsis,
    strutStyle: StrutStyle.fromTextStyle(
      style ?? const TextStyle(),
      forceStrutHeight: true,
    ),
  ),
);

Widget monitorTile(
  BuildContext context,
  String title,
  IconData symbol,
  String value,
  Color accent,
  String caption, {
  double? level,
  double? marker,
  List<num?>? trend,
  String? captionTooltip,
  Color? captionColor,
}) {
  final theme = Theme.of(context);
  final colors = theme.colorScheme;
  Widget small(String text) => monitorLine(text, theme.textTheme.bodySmall);
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    decoration: BoxDecoration(
      color: colors.surfaceContainerLow,
      border: Border.all(color: colors.outlineVariant.withValues(alpha: 0.7)),
      borderRadius: BorderRadius.circular(10),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(symbol, size: 15, color: accent),
            const SizedBox(width: 6),
            Expanded(child: small(title)),
          ],
        ),
        const SizedBox(height: 3),
        monitorLine(
          value,
          theme.textTheme.titleMedium?.copyWith(
            fontSize: 17,
            color: accent,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 3),
        monitorLine(
          caption,
          theme.textTheme.bodySmall?.copyWith(color: captionColor),
          tooltip: captionTooltip,
        ),
        if (level == null)
          SizedBox(
            height: 14,
            width: double.infinity,
            child: trend == null || trend.isEmpty
                ? null
                : CustomPaint(painter: _SparkBars(trend, accent)),
          )
        else
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: LayoutBuilder(
              builder: (context, box) => SizedBox(
                height: 9,
                child: Stack(
                  alignment: Alignment.centerLeft,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: ColoredBox(
                        color: accent.withValues(alpha: 0.12),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          heightFactor: 1,
                          child: FractionallySizedBox(
                            widthFactor: level.clamp(0, 1).toDouble(),
                            child: ColoredBox(
                              color: accent,
                              child: const SizedBox(
                                height: 5,
                                width: double.infinity,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (marker != null)
                      Positioned(
                        left: (box.maxWidth - 2) * marker.clamp(0, 1),
                        child: Container(
                          width: 2,
                          height: 9,
                          color: colors.onSurface,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

Widget monitorGrid(List<Widget> cards) => LayoutBuilder(
  builder: (context, box) {
    final available =
        box.maxWidth * 12 / MediaQuery.textScalerOf(context).scale(12);
    final columns = available >= 620
        ? 4
        : available >= 285
        ? 2
        : 1;
    return Wrap(
      spacing: 10,
      runSpacing: 8,
      children: [
        for (final card in cards)
          SizedBox(
            width: (box.maxWidth - 10 * (columns - 1)) / columns,
            child: card,
          ),
      ],
    );
  },
);

/// Each mark is an observed value. Missing observations leave a gap.
class _SparkBars extends CustomPainter {
  _SparkBars(this.values, this.color);
  final List<num?> values;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final peak = values.whereType<num>().fold<num>(0, (a, b) => a > b ? a : b);
    if (peak <= 0) return;
    final step = size.width / MonitorReading.historyLimit;
    final paint = Paint();
    for (int i = 0; i < values.length; i++) {
      final v = values[i];
      if (v == null || v <= 0) continue;
      final h = 11 * v / peak;
      final x = size.width - step * (values.length - i - 0.5);
      final w = (step - 1).clamp(1.0, 10.0);
      paint.color = color.withValues(alpha: i == values.length - 1 ? 1 : 0.55);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x - w / 2, size.height - h, w, h),
          const Radius.circular(1.5),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_SparkBars old) =>
      old.color != color || old.values != values;
}
