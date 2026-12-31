import 'dart:async';

import 'package:flutter/material.dart';

/// The engine reports stages, but no within-graph completion percentage.
class AnePreparationProgress extends StatefulWidget {
  const AnePreparationProgress({
    super.key,
    required this.phase,
    this.name,
    this.startedAt,
  });
  final String phase;
  final String? name;
  final DateTime? startedAt;
  @override
  State<AnePreparationProgress> createState() => _AnePreparationProgressState();
}

class _AnePreparationProgressState extends State<AnePreparationProgress> {
  late final Timer _timer;
  final _opened = DateTime.now();
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final elapsed = DateTime.now().difference(widget.startedAt ?? _opened);
    final seconds = elapsed.isNegative ? 0 : elapsed.inSeconds;
    final clock =
        '已等待 ${seconds ~/ 60} 分 ${(seconds % 60).toString().padLeft(2, '0')} 秒';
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
              Text(widget.phase, style: theme.textTheme.bodyMedium),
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
            semanticsLabel: widget.phase,
            semanticsValue: clock,
            borderRadius: BorderRadius.circular(3),
          ),
        ],
      ),
    );
  }
}
