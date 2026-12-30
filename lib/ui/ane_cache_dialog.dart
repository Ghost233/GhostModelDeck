import 'dart:async';

import 'package:flutter/material.dart';

import '../engines/ane_cache.dart';
import '../engines/engine_catalog.dart';
import '../engines/launch_instances.dart';
import '../storage/model_library.dart';
import 'app_theme.dart';
import 'byte_size_formatter.dart';

Future<void> showAneCacheDialog(
  BuildContext context, {
  required EngineCatalog catalog,
  required LibraryArtifact asset,
  LaunchInstances? instances,
  String? preferredEngineId,
  int initialCtxSize = defaultAneCacheCtxSize,
  bool autoQuery = true,
}) async {
  final options = ghostAneEnginesFor(catalog);
  final selected = preferredGhostAneEngineFor(
    catalog,
    asset,
    engineId: preferredEngineId,
  );
  if (selected == null || options.isEmpty) {
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Core AI 缓存 · ${asset.name}'),
        content: const Text('尚未安装或关联 GhostAneEmbed 引擎。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    return;
  }
  final String resolvedPath;
  try {
    resolvedPath = await resolveAneCacheModelPath(asset);
  } on AneCacheException catch (error) {
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Core AI 缓存 · ${asset.name}'),
        content: Text(error.message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    return;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (context) => AneCacheDialog(
      modelName: asset.name,
      artifactId: asset.id,
      modelPath: resolvedPath,
      engineOptions: options,
      initialEngine: selected,
      initialCtxSize: initialCtxSize > 0
          ? initialCtxSize
          : defaultAneCacheCtxSize,
      catalog: catalog,
      instances: instances,
      autoQuery: autoQuery,
    ),
  );
}

class AneCacheDialog extends StatefulWidget {
  const AneCacheDialog({
    super.key,
    required this.modelName,
    required this.artifactId,
    required this.modelPath,
    required this.engineOptions,
    required this.initialEngine,
    this.initialCtxSize = defaultAneCacheCtxSize,
    this.catalog,
    this.instances,
    this.hasLiveInstances,
    this.referencingInstanceCount,
    this.autoQuery = true,
  });

  final String modelName;
  final String artifactId;
  final String modelPath;
  final List<AneCacheEngineOption> engineOptions;
  final AneCacheEngineOption initialEngine;
  final int initialCtxSize;
  final EngineCatalog? catalog;
  final LaunchInstances? instances;
  final bool Function()? hasLiveInstances;
  final int Function()? referencingInstanceCount;
  final bool autoQuery;

  @override
  State<AneCacheDialog> createState() => _AneCacheDialogState();
}

class _AneCacheDialogState extends State<AneCacheDialog> {
  late final AneCacheController _controller;
  late final TextEditingController _ctxController;
  StreamSubscription<EngineCatalogState>? _catalogSub;
  StreamSubscription<void>? _instancesSub;
  String? _ctxError;

  bool _checkLive() {
    if (widget.hasLiveInstances != null) return widget.hasLiveInstances!();
    final catalog = widget.catalog;
    if (catalog == null) return false;
    return liveRunsForAneModel(catalog, [
      widget.artifactId,
    ], modelPath: widget.modelPath).isNotEmpty;
  }

  int _checkReferences() {
    if (widget.referencingInstanceCount != null) {
      return widget.referencingInstanceCount!();
    }
    final catalog = widget.catalog;
    final instances = widget.instances;
    if (catalog == null || instances == null) return 0;
    return referencingInstancesForAneModel(instances, catalog, [
      widget.artifactId,
    ], modelPath: widget.modelPath).length;
  }

  @override
  void initState() {
    super.initState();
    _controller = AneCacheController(
      engine: widget.initialEngine,
      modelPath: widget.modelPath,
      initialCtxSize: widget.initialCtxSize,
      hasLiveInstances: _checkLive,
      referencingInstanceCount: _checkReferences,
    )..addListener(_onChanged);
    _ctxController = TextEditingController(text: '${widget.initialCtxSize}');
    _catalogSub = widget.catalog?.changes.listen((_) {
      if (mounted) setState(() {});
    });
    _instancesSub = widget.instances?.changes.listen((_) {
      if (mounted) setState(() {});
    });
    if (widget.autoQuery) {
      // Opening the dialog only checks status; never compiles or clears.
      unawaited(_controller.runAction(AneCacheAction.status));
    }
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _catalogSub?.cancel();
    _instancesSub?.cancel();
    _controller.removeListener(_onChanged);
    _controller.dispose();
    _ctxController.dispose();
    super.dispose();
  }

  int? _parseCtxSize() {
    final value = int.tryParse(_ctxController.text.trim());
    if (value == null || value <= 0 || value > defaultAneCacheCtxSize) {
      setState(() => _ctxError = '请输入 1 到 8192');
      return null;
    }
    if (_ctxError != null) setState(() => _ctxError = null);
    return value;
  }

  Future<void> _run(AneCacheAction action) async {
    final ctx = _parseCtxSize();
    if (ctx == null) return;
    try {
      await _controller.runAction(action, ctxSize: ctx);
    } on AneCacheException {
      // Message is already reflected in controller state.error.
    }
  }

  Future<void> _confirmAndRun(AneCacheAction action) async {
    final ctx = _parseCtxSize();
    if (ctx == null) return;
    final refCount = _checkReferences();
    final isClear = action == AneCacheAction.clear;
    final title = isClear ? '清理 Core AI 缓存' : '重编 Core AI 缓存';
    final content = isClear
        ? '仅清理本模型（--ctx-size $ctx）由 GhostAneEmbed 管理的可核实产物，不删除模型权重。'
              '${refCount > 0 ? '\n注意：仍有 $refCount 个已保存实例引用此模型，清理后下次启动需重新准备。' : ''}'
        : '将显式重建本模型（--ctx-size $ctx）的 Core AI 缓存，可能耗时较长。确定继续？';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(content),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(isClear ? '确认清理' : '确认重编'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      try {
        await _controller.runAction(action, ctxSize: ctx);
      } on AneCacheException {
        // Message is already reflected in controller state.error.
      }
    }
  }

  String _summaryBytes(AneCacheSnapshot snapshot) {
    final total = snapshot.verifiedBytes;
    if (total == null) return '未知';
    if (snapshot.hasPartialBytes) {
      return '${formatByteSize(total)}（已核实；另 ${snapshot.unknownByteBucketCount} 档未知）';
    }
    return formatByteSize(total);
  }

  String _formatCompiledAt(DateTime? time) {
    if (time == null) return '—';
    final text = time.toString();
    return text.length >= 19 ? text.substring(0, 19) : text;
  }

  String _formatCompileMs(int? ms) {
    if (ms == null) return '—';
    if (ms < 1000) return '$ms ms';
    if (ms < 60000) return '${(ms / 1000).toStringAsFixed(1)} 秒';
    return '${ms ~/ 60000} 分 ${ms ~/ 1000 % 60} 秒';
  }

  JevStatusTone _bucketTone(AneCacheBucketState state) => switch (state) {
    AneCacheBucketState.cached => JevStatusTone.success,
    AneCacheBucketState.invalid => JevStatusTone.error,
    AneCacheBucketState.missing ||
    AneCacheBucketState.unknown => JevStatusTone.neutral,
  };

  @override
  Widget build(BuildContext context) {
    final state = _controller.state;
    final snapshot = state.snapshot;
    final theme = Theme.of(context);
    final running = _checkLive();
    final refCount = _checkReferences();
    final busy = state.busy;
    final canMutate = !busy && !running && !state.unsupported;

    return AlertDialog(
      title: Text('Core AI 缓存 · ${widget.modelName}'),
      content: SizedBox(
        width: 680,
        child: SingleChildScrollView(
          child: SelectionArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.engineOptions.length > 1) ...[
                  Row(
                    children: [
                      const Text('引擎：'),
                      const SizedBox(width: 8),
                      Expanded(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          key: const Key('ane-cache-engine-select'),
                          value: _controller.engine.id,
                          onChanged: busy
                              ? null
                              : (id) {
                                  final next = widget.engineOptions
                                      .where((e) => e.id == id)
                                      .firstOrNull;
                                  if (next != null) {
                                    _controller.selectEngine(next);
                                    unawaited(
                                      _controller.runAction(
                                        AneCacheAction.status,
                                        ctxSize:
                                            int.tryParse(
                                              _ctxController.text.trim(),
                                            ) ??
                                            _controller.state.ctxSize,
                                      ),
                                    );
                                  }
                                },
                          items: [
                            for (final option in widget.engineOptions)
                              DropdownMenuItem(
                                value: option.id,
                                child: Text(
                                  option.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                ] else
                  Text(
                    '引擎：${_controller.engine.name}'
                    '${_controller.engine.version != null ? ' · ${_controller.engine.version}' : ''}',
                    style: theme.textTheme.bodySmall,
                  ),
                const SizedBox(height: 4),
                Text(
                  widget.modelPath,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    SizedBox(
                      width: 140,
                      child: TextField(
                        key: const Key('ane-cache-ctx-input'),
                        controller: _ctxController,
                        enabled: !busy,
                        keyboardType: TextInputType.number,
                        onChanged: (_) => setState(() => _ctxError = null),
                        decoration: InputDecoration(
                          isDense: true,
                          labelText: '--ctx-size',
                          errorText: _ctxError,
                          border: const OutlineInputBorder(),
                        ),
                      ),
                    ),
                    if (_ctxController.text.trim() != '$defaultAneCacheCtxSize')
                      TextButton(
                        onPressed: busy
                            ? null
                            : () {
                                _ctxController.text = '$defaultAneCacheCtxSize';
                                _ctxError = null;
                                unawaited(
                                  _controller.runAction(
                                    AneCacheAction.status,
                                    ctxSize: defaultAneCacheCtxSize,
                                  ),
                                );
                              },
                        child: const Text('使用 8192（全档）'),
                      ),
                    if (refCount > 0)
                      Text(
                        '已保存引用实例：$refCount',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
                if (running) ...[
                  const SizedBox(height: 12),
                  Container(
                    key: const Key('ane-cache-running-warning'),
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.errorContainer,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      '该模型当前有运行中实例，已禁用准备、重编与清理操作；仍可刷新状态。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onErrorContainer,
                      ),
                    ),
                  ),
                ],
                if (state.unsupported) ...[
                  const SizedBox(height: 12),
                  Container(
                    key: const Key('ane-cache-unsupported'),
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      state.error ?? '当前 GhostAneEmbed 版本不支持 Core AI 缓存管理，请升级引擎；已有启动与日志诊断不受影响。',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                ] else if (state.error != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    state.error!,
                    key: const Key('ane-cache-error'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.error,
                    ),
                  ),
                ],
                if (busy) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 8),
                      Text('正在${state.activeAction?.label ?? '查询'}…'),
                    ],
                  ),
                ],
                if (snapshot != null && snapshot.supported) ...[
                  const SizedBox(height: 12),
                  Text(
                    '已核实占用：${_summaryBytes(snapshot)} · 档位：${snapshot.buckets.length}'
                    '（已缓存 ${snapshot.countOf(AneCacheBucketState.cached)}'
                    ' / 缺失 ${snapshot.countOf(AneCacheBucketState.missing)}'
                    ' / 无效 ${snapshot.countOf(AneCacheBucketState.invalid)}'
                    ' / 未知 ${snapshot.countOf(AneCacheBucketState.unknown)}）',
                    key: const Key('ane-cache-summary'),
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '占用包括本地模型包、词表和转换产物。系统管理的 ANE 缓存大小未知。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 10),
                  if (snapshot.buckets.isEmpty)
                    const Text('未返回任何档位状态（未知）。')
                  else
                    Table(
                      columnWidths: const {
                        0: FixedColumnWidth(76),
                        1: FixedColumnWidth(84),
                        2: FixedColumnWidth(120),
                        3: FlexColumnWidth(2),
                        4: FixedColumnWidth(100),
                      },
                      defaultVerticalAlignment:
                          TableCellVerticalAlignment.middle,
                      children: [
                        TableRow(
                          decoration: BoxDecoration(
                            border: Border(
                              bottom: BorderSide(
                                color: theme.colorScheme.outlineVariant,
                              ),
                            ),
                          ),
                          children: const [
                            Padding(
                              padding: EdgeInsets.symmetric(vertical: 6),
                              child: Text('档位'),
                            ),
                            Padding(
                              padding: EdgeInsets.symmetric(vertical: 6),
                              child: Text('状态'),
                            ),
                            Padding(
                              padding: EdgeInsets.symmetric(vertical: 6),
                              child: Text('可核实占用'),
                            ),
                            Padding(
                              padding: EdgeInsets.symmetric(vertical: 6),
                              child: Text('最后编译时间'),
                            ),
                            Padding(
                              padding: EdgeInsets.symmetric(vertical: 6),
                              child: Text('编译耗时'),
                            ),
                          ],
                        ),
                        for (final bucket in snapshot.buckets)
                          TableRow(
                            key: ValueKey('ane-cache-bucket:${bucket.tokens}'),
                            children: [
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                child: Text('${bucket.tokens}'),
                              ),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: JevStatusChip(
                                    label: bucket.state.label,
                                    tone: _bucketTone(bucket.state),
                                  ),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                child: Text(
                                  bucket.bytes == null
                                      ? '未知'
                                      : formatByteSize(bucket.bytes!),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                child: Text(
                                  _formatCompiledAt(bucket.compiledAt),
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                child: Tooltip(
                                  message: bucket.compileMs == null
                                      ? '未记录'
                                      : '${bucket.compileMs} ms',
                                  child: Text(
                                    _formatCompileMs(bucket.compileMs),
                                  ),
                                ),
                              ),
                            ],
                          ),
                      ],
                    ),
                ],
                if (state.progressLines.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Text('引擎日志（已脱敏）', style: theme.textTheme.titleSmall),
                  const SizedBox(height: 4),
                  Container(
                    key: const Key('ane-cache-progress'),
                    width: double.infinity,
                    constraints: const BoxConstraints(maxHeight: 140),
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerLowest,
                      border: Border.all(
                        color: theme.colorScheme.outlineVariant,
                      ),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: SingleChildScrollView(
                      reverse: true,
                      child: Text(
                        state.progressLines.join('\n'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontFamily: 'monospace',
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        if (busy)
          TextButton(
            key: const Key('ane-cache-cancel'),
            onPressed: _controller.cancel,
            child: const Text('取消操作'),
          )
        else ...[
          TextButton(
            key: const Key('ane-cache-refresh'),
            onPressed: () => unawaited(_run(AneCacheAction.status)),
            child: const Text('刷新状态'),
          ),
          TextButton(
            key: const Key('ane-cache-prepare'),
            onPressed: canMutate
                ? () => unawaited(_run(AneCacheAction.prepare))
                : null,
            child: const Text('准备缺失'),
          ),
          TextButton(
            key: const Key('ane-cache-rebuild'),
            onPressed: canMutate
                ? () => unawaited(_confirmAndRun(AneCacheAction.rebuild))
                : null,
            child: const Text('重编'),
          ),
          TextButton(
            key: const Key('ane-cache-clear'),
            onPressed: canMutate
                ? () => unawaited(_confirmAndRun(AneCacheAction.clear))
                : null,
            child: const Text('清理'),
          ),
        ],
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}
