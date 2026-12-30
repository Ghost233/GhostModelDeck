import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../engines/engine_logs.dart';
import 'ane_startup_dialog.dart';
import 'byte_size_formatter.dart';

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

  Future<void> _copyAll() async {
    final entries = _feed.entries;
    final text = entries.map((e) => '${e.header}${e.message}').join('\n');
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
    final usage =
        '${entries.length} / ${_feed.limit} 行   ·   ${formatByteSize(_feed.byteSize)} / ${formatByteSize(_feed.byteLimit)}';
    final counter = Tooltip(
      message:
          '当前保留 ${entries.length} 行，${_feed.byteSize} 字节（原始 UTF-8 文本，含时间、来源与换行）。\n每个引擎及合并面板各自最多 ${_feed.limit} 行或 ${formatByteSize(_feed.byteLimit)}，先达到任一上限就淘汰最旧日志。\n原文可能包含敏感信息。文件按相同上限滚动，含当前文件共保留 ${EngineLogFiles.fileCount} 个。\n~/Library/Application Support/GhostModelDeck/logs/engines/',
      child: Text(
        usage,
        key: const Key('engine-log-usage'),
        maxLines: 1,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, box) {
            final narrow =
                box.maxWidth <
                520 * MediaQuery.textScalerOf(context).scale(12) / 12;
            final stats = FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: counter,
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Semantics(
                      expanded: widget.expanded,
                      child: TextButton.icon(
                        onPressed: widget.onToggle,
                        icon: Icon(
                          widget.expanded
                              ? Icons.expand_more
                              : Icons.chevron_right,
                        ),
                        label: Text('引擎日志', style: theme.textTheme.titleMedium),
                      ),
                    ),
                    if (narrow) const Spacer() else Expanded(child: stats),
                    if (entries.any(
                      (e) => e.engine == 'GhostAneEmbed' && e.pid != null,
                    ))
                      IconButton(
                        tooltip: 'GhostAneEmbed 启动诊断',
                        onPressed: () => showAneStartup(context, _feed.entries),
                        icon: const Icon(Icons.manage_search, size: 20),
                      ),
                    if (narrow)
                      IconButton(
                        tooltip: '复制全部日志',
                        onPressed: entries.isEmpty ? null : _copyAll,
                        icon: const Icon(Icons.copy, size: 16),
                      )
                    else
                      TextButton.icon(
                        onPressed: entries.isEmpty ? null : _copyAll,
                        icon: const Icon(Icons.copy, size: 16),
                        label: const Text('复制全部日志'),
                      ),
                  ],
                ),
                if (narrow) stats,
              ],
            );
          },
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
                                    text: entry.header,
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
