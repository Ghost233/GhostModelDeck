import 'dart:async';

import 'package:flutter/material.dart';

import '../benchmarks/benchmark_controller.dart';
import '../benchmarks/benchmark_game_work.dart';
import '../benchmarks/benchmark_resources.dart';
import '../benchmarks/benchmark_run_store.dart';
import '../benchmarks/benchmark_runner.dart';
import 'jevman_viewer.dart';
import '../app/timeout_parser.dart';

part 'benchmark_page_views.dart';

/// The application owns resources and batches; this page only observes them.
class BenchmarkPage extends StatefulWidget {
  const BenchmarkPage({
    super.key,
    required this.resources,
    required this.runner,
    this.gameWork,
  });
  final BenchmarkResources resources;
  final BenchmarkRunner runner;
  final BenchmarkGameWork? gameWork;

  @override
  State<BenchmarkPage> createState() => _BenchmarkPageState();
}

class _BenchmarkPageState extends State<BenchmarkPage> {
  final _timeout = TextEditingController(text: '60');
  late final BenchmarkController _controller;

  Duration? get _deadline => parseClientTimeoutSeconds(_timeout.text);

  @override
  void initState() {
    super.initState();
    _controller = BenchmarkController(
      resources: widget.resources,
      runner: widget.runner,
      gameWork: widget.gameWork,
    )..start();
    _timeout.addListener(_controller.notifyUiChanged);
  }

  @override
  void dispose() {
    _timeout
      ..removeListener(_controller.notifyUiChanged)
      ..dispose();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _export() async {
    final record = _controller.record;
    if (record == null || !_controller.beginFileAction()) return;
    try {
      var path = '';
      var done = false;
      void finish(BuildContext dialogContext, [String? value]) {
        if (done || ModalRoute.of(dialogContext)?.isCurrent != true) return;
        done = true;
        Navigator.pop(dialogContext, value);
      }

      final destination = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('导出评测记录'),
          content: TextField(
            key: const Key('benchmark-export-path'),
            onChanged: (value) => path = value,
            decoration: const InputDecoration(
              labelText: '完整文件路径',
              helperText: '保存逐题/配对/身份与原分数；已有文件不会覆盖。',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => finish(context),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('benchmark-export-save'),
              onPressed: () => finish(context, path.trim()),
              child: const Text('保存'),
            ),
          ],
        ),
      );
      if (destination == null) return;
      await _controller.exportRecord(record.id, destination);
    } catch (error) {
      _controller.setFileError('导出失败：$error');
    } finally {
      _controller.endFileAction();
    }
  }

  Future<void> _delete() async {
    final record = _controller.record;
    if (record == null || !_controller.beginFileAction()) return;
    try {
      var done = false;
      void finish(BuildContext dialogContext, bool confirmed) {
        if (done || ModalRoute.of(dialogContext)?.isCurrent != true) return;
        done = true;
        Navigator.pop(dialogContext, confirmed);
      }

      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('删除本批历史记录'),
          content: Text(
            '${record.model} · ${record.id}\n删除这份记录，模型、题库和其他批次不受影响。',
          ),
          actions: [
            TextButton(
              onPressed: () => finish(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const Key('benchmark-delete-confirm'),
              onPressed: () => finish(context, true),
              child: const Text('删除'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
      await _controller.deleteRecord(record.id);
    } catch (error) {
      _controller.setFileError('删除失败：$error');
    } finally {
      _controller.endFileAction();
    }
  }

  Future<void> _replay(BenchmarkRun record, String id) async {
    final game = await _controller.loadGameForReplay(record, id);
    if (game != null && mounted) {
      await _watchGame(game: game, identity: record.suite);
    }
  }

  Future<void> _watchGame({
    Map<String, Object?>? game,
    Map<String, Object?>? identity,
  }) async {
    var completed = false;
    await showDialog<void>(
      context: context,
      builder: (context) {
        final route = ModalRoute.of(context);
        void close() {
          if (completed || !context.mounted || route?.isCurrent != true) {
            return;
          }
          completed = true;
          Navigator.of(context).pop();
        }

        return Dialog(
          child: SizedBox(
            width: 760,
            height: 780,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Align(
                    alignment: Alignment.centerRight,
                    child: IconButton(
                      tooltip: '关闭观看',
                      onPressed: close,
                      icon: const Icon(Icons.close),
                    ),
                  ),
                  Expanded(
                    child: JevmanViewer(
                      work: widget.gameWork!,
                      recording: game?['recording'],
                      identity: identity,
                      complete: game?['complete'] == true,
                      gameIndex: game?['index'] as int?,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final identity = _controller.suiteMetadata;
        final progress = _controller.progress;
        final record = _controller.record;
        final busy = _controller.busy;
        final preparing = _controller.preparing;
        final onlyGames = _controller.onlyGames;
        final deadline = _deadline;
        return SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('本批完整基准（按以下顺序执行）'),
              for (final entry in _controller.suiteNames.entries)
                CheckboxListTile(
                  key: Key('benchmark-suite-select-${entry.key}'),
                  title: Text(entry.value),
                  value: _controller.selectedSuites.contains(entry.key),
                  onChanged: busy
                      ? null
                      : (selected) => _controller.toggleSuite(
                          entry.key,
                          selected == true,
                        ),
                ),
              const Text('按对象 → 基准 → 通道执行；每项完整规模与原评分独立保留。'),
              DropdownButtonFormField<String>(
                key: const Key('benchmark-suite'),
                initialValue: _controller.suiteChoice,
                decoration: const InputDecoration(labelText: '查看题源摘要'),
                items: [
                  for (final entry in _controller.suiteNames.entries)
                    DropdownMenuItem(
                      value: entry.key,
                      child: Text(entry.value),
                    ),
                ],
                onChanged: busy
                    ? null
                    : (id) {
                        if (id != null) _controller.selectSuiteChoice(id);
                      },
              ),
              const SizedBox(height: 12),
              Text(
                '${_controller.suiteNames[_controller.suiteChoice]} 基准评测',
                style: Theme.of(context).textTheme.headlineSmall,
              ),
              Text('完整原题：${_controller.scaleDescription}'),
              if (_controller.metadataLoading) const Text('读取固定题源元信息…'),
              if (_controller.metadataError != null)
                Text(_controller.metadataError!),
              if (identity != null) ...[
                KeyedSubtree(
                  key: const Key('benchmark-suite-metadata'),
                  child: _facts(identity),
                ),
                if (_controller.suiteChoice == 'decidebench')
                  const Text('297 条原示例 / 63 个原模板；保留原始语言、内容、标签及配对结构。'),
                ExpansionTile(
                  title: const Text('实际题源文件与 Finder'),
                  children: [
                    if (_controller.sourceFiles.isEmpty)
                      const Text('题源文件尚未准备；准备后显示真实文件地址。'),
                    for (final file
                        in _controller.sourceFiles
                            .skip(
                              _controller.sourcePage *
                                  BenchmarkController.pageSize,
                            )
                            .take(BenchmarkController.pageSize)
                            .indexed)
                      _path(
                        '题源文件 ${file.$1 + 1}',
                        file.$2,
                        'benchmark-source-reveal-${file.$1}',
                      ),
                    if (_controller.sourceFiles.length >
                        BenchmarkController.pageSize)
                      Wrap(
                        spacing: 12,
                        children: [
                          Text(
                            '题源文件第 ${_controller.sourcePage + 1} 页 · 共 ${_controller.sourceFiles.length} 个实际路径',
                          ),
                          TextButton(
                            key: const Key('benchmark-source-previous'),
                            onPressed: _controller.sourcePage == 0
                                ? null
                                : () => _controller.setSourcePage(
                                    _controller.sourcePage - 1,
                                  ),
                            child: const Text('上一页'),
                          ),
                          TextButton(
                            key: const Key('benchmark-source-next'),
                            onPressed:
                                (_controller.sourcePage + 1) *
                                        BenchmarkController.pageSize >=
                                    _controller.sourceFiles.length
                                ? null
                                : () => _controller.setSourcePage(
                                    _controller.sourcePage + 1,
                                  ),
                            child: const Text('下一页'),
                          ),
                        ],
                      ),
                  ],
                ),
              ],
              const Text('固定题源版本随应用更新；原版本缓存与历史独立保留，不隐式更新正在运行的批次。'),
              const SizedBox(height: 12),
              Text(
                _controller.resourceStatus,
                key: const Key('benchmark-resource-status'),
              ),
              if (_controller.gameMode &&
                  widget.gameWork?.status ==
                      BenchmarkGamePreparationStatus.preparing) ...[
                LinearProgressIndicator(
                  value: widget.gameWork?.progress == null
                      ? null
                      : widget.gameWork!.progress!.downloadedBytes /
                            widget.gameWork!.progress!.totalBytes,
                ),
              ] else if (preparing) ...[
                LinearProgressIndicator(
                  value: progress == null
                      ? null
                      : (progress.verifiedBytes + progress.downloadedBytes) /
                            progress.totalBytes,
                ),
                if (progress != null)
                  Text(
                    '${progress.completedFiles} / ${progress.totalFiles} 个文件 · ${progress.verifiedBytes + progress.downloadedBytes} / ${progress.totalBytes} 字节\n${progress.currentPath}',
                  ),
              ],
              const SizedBox(height: 16),
              const Text('多个 Ready 对象 · 普通公开 HTTP / MCP；不启动模型，不修改服务端预算。'),
              DropdownButtonFormField<String>(
                key: const Key('benchmark-channels'),
                initialValue: _controller.channelChoice,
                decoration: const InputDecoration(labelText: '评测通道'),
                items: const [
                  DropdownMenuItem(value: 'http', child: Text('HTTP')),
                  DropdownMenuItem(value: 'mcp', child: Text('MCP')),
                  DropdownMenuItem(
                    value: 'both',
                    child: Text('HTTP / MCP 分别评测'),
                  ),
                ],
                onChanged: busy
                    ? null
                    : (value) {
                        if (value != null) _controller.setChannelChoice(value);
                      },
              ),
              if (_controller.discovering)
                const LinearProgressIndicator()
              else
                DropdownButtonFormField<String>(
                  key: const Key('benchmark-target'),
                  initialValue: _controller.model,
                  decoration: const InputDecoration(labelText: '选择一个对象或在下方多选'),
                  isExpanded: true,
                  items: [
                    for (final target in _controller.targets)
                      DropdownMenuItem(
                        value: target.id,
                        child: Text(target.id),
                      ),
                  ],
                  onChanged: busy ? null : _controller.selectSingleModel,
                ),
              for (final target in _controller.targets)
                CheckboxListTile(
                  key: Key('benchmark-select-${target.id}'),
                  title: Text(target.label),
                  value: _controller.selectedTargets.contains(target.id),
                  onChanged: busy
                      ? null
                      : (selected) => _controller.toggleSelectedModel(
                          target.id,
                          selected == true,
                        ),
                ),
              const Text('所选对象须在每个所选通道中公开可调用；运行全程锁定所有参赛名称与配置。'),
              if (!_controller.discovering && _controller.targets.isEmpty)
                const Text('没有 Ready 且公开可调用的 JEV 对象，请在引擎中准备。'),
              TextButton(
                key: const Key('benchmark-discover'),
                onPressed: busy || _controller.discovering
                    ? null
                    : _controller.discover,
                child: const Text('重新公开发现对象'),
              ),
              if (onlyGames)
                const Text('原游戏客户端决策期限固定 2 秒；warmup 固定 30 秒，不修改服务端预算。')
              else
                TextField(
                  key: const Key('benchmark-timeout'),
                  controller: _timeout,
                  enabled: !busy,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: '客户端期限（秒）',
                    helperText: '默认 60 秒；题源准备不计入模型端到端耗时。',
                  ),
                ),
              if (!onlyGames && deadline == null) const Text('客户端期限必须为有效正秒数。'),
              const SizedBox(height: 12),
              Wrap(
                spacing: 12,
                children: [
                  FilledButton(
                    key: const Key('benchmark-run'),
                    onPressed:
                        busy ||
                            _controller.metadataLoading ||
                            _controller.metadataError != null ||
                            _controller.selectedTargets.isEmpty ||
                            _controller.selectedSuites.isEmpty ||
                            (!onlyGames && deadline == null)
                        ? null
                        : () => unawaited(_controller.startRun(deadline)),
                    child: Text('完整评测 · ${_controller.batchScale}'),
                  ),
                  if (busy)
                    TextButton(
                      key: const Key('benchmark-cancel'),
                      onPressed: _controller.cancelRun,
                      child: const Text('取消整批'),
                    ),
                ],
              ),
              if (_controller.error != null)
                Text(_controller.error!, key: const Key('benchmark-error')),
              if (record != null) ...[
                const SizedBox(height: 16),
                _report(record),
              ],
              const SizedBox(height: 20),
              Text('评测历史', style: Theme.of(context).textTheme.titleLarge),
              const Text('历史仅查看，不自动续跑；题库版本、配置或通道不同的记录不混算成绩。'),
              TextButton(
                key: const Key('benchmark-history-refresh'),
                onPressed: _controller.loadHistory,
                child: const Text('刷新历史'),
              ),
              if (_controller.historyLoading ||
                  _controller.historyDetailsLoading)
                const LinearProgressIndicator(),
              if (_controller.historyDetailsLoading)
                Text(
                  '后台校验历史与准备摘要 · ${_controller.historySession?.progress['phase'] ?? 'opening'} · 已核对 ${_controller.historySession?.progress['validated_items'] ?? 0} / ${_controller.historySession?.progress['total_items'] ?? '读取中'} 行',
                  key: const Key('benchmark-history-progress'),
                ),
              if (_controller.historyListError != null)
                Text(_controller.historyListError!),
              if (_controller.historyError != null)
                Text(_controller.historyError!),
              if (!_controller.historyLoading && _controller.history.isEmpty)
                const Text('暂无评测历史'),
              if (_controller.history.isNotEmpty)
                SizedBox(
                  height: 260,
                  child: ListView.builder(
                    itemCount:
                        (_controller.history.length -
                                _controller.historyPage *
                                    BenchmarkController.pageSize)
                            .clamp(0, BenchmarkController.pageSize),
                    itemBuilder: (context, index) {
                      final saved =
                          _controller.history[_controller.historyPage *
                                  BenchmarkController.pageSize +
                              index];
                      if (saved.isCorrupt) {
                        return ListTile(
                          key: Key('benchmark-history-${saved.id}'),
                          title: Text('${saved.id} · 已损坏'),
                          subtitle: const Text('记录已损坏，点击查看详情或删除'),
                          trailing: IconButton(
                            key: Key('benchmark-delete-corrupt-${saved.id}'),
                            tooltip: '删除损坏记录',
                            onPressed: _controller.fileBusy
                                ? null
                                : () => _controller.deleteCorrupt(saved.id),
                            icon: const Icon(Icons.delete_outline),
                          ),
                          onTap: () => _controller.viewRun(saved),
                        );
                      }
                      return ListTile(
                        key: Key('benchmark-history-${saved.id}'),
                        title: Text(
                          '${saved.model} · ${_status(saved.status)}',
                        ),
                        subtitle: Text(
                          '${saved.createdAt.toLocal()} · ${saved.isBatch ? '独立通道对照' : saved.channel.toUpperCase()} · ${saved.summary['attempted']} / ${saved.summary['expected'] ?? 400} · ${saved.suite['pin'] ?? '多基准；逐项版本见报告'}',
                        ),
                        selected:
                            saved.id ==
                            (_controller.historyOwnerId ??
                                _controller.record?.id),
                        onTap: () => _controller.viewRun(saved),
                      );
                    },
                  ),
                ),
              if (_controller.history.length > BenchmarkController.pageSize)
                Wrap(
                  spacing: 12,
                  children: [
                    Text(
                      '历史第 ${_controller.historyPage + 1} 页 · 共 ${_controller.history.length} 批',
                    ),
                    TextButton(
                      key: const Key('benchmark-history-previous'),
                      onPressed: _controller.historyPage == 0
                          ? null
                          : () => _controller.setHistoryPage(
                              _controller.historyPage - 1,
                            ),
                      child: const Text('上一页'),
                    ),
                    TextButton(
                      key: const Key('benchmark-history-next'),
                      onPressed:
                          (_controller.historyPage + 1) *
                                  BenchmarkController.pageSize >=
                              _controller.history.length
                          ? null
                          : () => _controller.setHistoryPage(
                              _controller.historyPage + 1,
                            ),
                      child: const Text('下一页'),
                    ),
                  ],
                ),
              const SizedBox(height: 24),
            ],
          ),
        );
      },
    );
  }
}
