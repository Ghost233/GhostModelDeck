import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../engines/engine_logs.dart';
import 'ane_startup_dialog.dart';

class EngineLogsPanel extends StatefulWidget {
  const EngineLogsPanel({
    super.key,
    required this.sources,
    required this.active,
    required this.expanded,
    required this.onToggle,
  });
  final Iterable<EngineLogSource> sources;
  final bool active;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  State<EngineLogsPanel> createState() => _EngineLogsPanelState();
}

class _EngineLogsPanelState extends State<EngineLogsPanel> {
  final _feed = EngineLogFeed();
  late final StreamSubscription<void> _subscription;

  @override
  void initState() {
    super.initState();
    _feed.attach(widget.sources);
    _subscription = _feed.changes.listen((_) {
      if (mounted && widget.active) setState(() {});
    });
  }

  @override
  void didUpdateWidget(covariant EngineLogsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _feed.attach(widget.sources);
  }

  @override
  void dispose() {
    unawaited(_subscription.cancel());
    unawaited(_feed.close());
    super.dispose();
  }

  String _header(EngineLogEntry entry) {
    final time = entry.time;
    String pad(int value, [int width = 2]) =>
        value.toString().padLeft(width, '0');
    final stamp =
        '${pad(time.hour)}:${pad(time.minute)}:${pad(time.second)}.${pad(time.millisecond, 3)}';
    return '$stamp [${entry.engine}] [${entry.instance}] ${entry.channel}\n';
  }

  Future<void> _copyAll() async {
    final entries = _feed.entries;
    final text = entries.map((e) => '${_header(e)}${e.message}').join('\n');
    String message;
    try {
      await Clipboard.setData(ClipboardData(text: text));
      message = '已复制 ${entries.length} 条引擎日志';
    } on PlatformException {
      message = '复制失败，请重试';
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final entries = _feed.entries;
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Semantics(
              expanded: widget.expanded,
              child: TextButton.icon(
                onPressed: widget.onToggle,
                icon: Icon(
                  widget.expanded ? Icons.expand_more : Icons.chevron_right,
                ),
                label: Text('引擎日志', style: theme.textTheme.titleMedium),
              ),
            ),
            const SizedBox(width: 8),
            const Tooltip(
              message: '混合显示各引擎的 stdout / stderr；每个引擎及此处最多保留最近 1,000 条。\n仅保存在内存中，重启应用后清空。',
              child: Icon(Icons.info_outline, size: 16),
            ),
            const Spacer(),
            if (entries.any(
              (e) => e.engine == 'GhostAneEmbed' && e.pid != null,
            ))
              IconButton(
                tooltip: 'GhostAneEmbed 启动诊断',
                onPressed: () => showAneStartup(context, _feed.entries),
                icon: const Icon(Icons.manage_search, size: 20),
              ),
            TextButton.icon(
              onPressed: entries.isEmpty ? null : _copyAll,
              icon: const Icon(Icons.copy, size: 16),
              label: const Text('复制全部日志'),
            ),
          ],
        ),
        if (widget.expanded) ...[
          const SizedBox(height: 8),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                border: Border.all(color: theme.colorScheme.outlineVariant),
                borderRadius: BorderRadius.circular(8),
              ),
              child: entries.isEmpty
                  ? const Center(child: Text('暂无引擎日志；引擎产生新输出后显示在这里'))
                  : SelectionArea(
                      child: ListView.builder(
                        key: const Key('engine-log-list'),
                        reverse: true,
                        padding: const EdgeInsets.all(12),
                        itemCount: entries.length,
                        itemBuilder: (context, index) {
                          final entry = entries[entries.length - 1 - index];
                          return Padding(
                            key: ValueKey(entry.sequence),
                            padding: const EdgeInsets.only(bottom: 4),
                            child: Text.rich(
                              TextSpan(
                                children: [
                                  TextSpan(
                                    text: _header(entry),
                                    style: TextStyle(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                  TextSpan(text: entry.message),
                                ],
                              ),
                              style: theme.textTheme.bodySmall?.copyWith(
                                fontFamily: 'monospace',
                              ),
                            ),
                          );
                        },
                      ),
                    ),
            ),
          ),
        ],
      ],
    );
  }
}
