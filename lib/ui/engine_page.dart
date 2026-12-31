import 'dart:async';

import 'package:flutter/material.dart';

import 'app_theme.dart';
import 'byte_size_formatter.dart';
import '../engines/engine_catalog.dart';
import '../engines/engine_labels.dart';
import 'management_table.dart';
import 'engine_launch_editor.dart';
import '../engines/engine_runtime.dart';
import '../engines/engine_source_build.dart';
import 'engine_source_dialog.dart';
import '../engines/llama_engine.dart';

// Presets appear in management only, never in the runnable engine catalog.
class _EngineRow {
  const _EngineRow(this.entry, this.family);
  final EngineRegistration? entry;
  final EngineFamily family;
  bool get omni => family == EngineFamily.llamaCppOmni;
  String get id =>
      entry?.id ?? (omni ? 'omni-mainline-preset' : 'splash-unlinked');
  String get name => entry != null
      ? engineDisplayName(entry!)
      : omni
      ? EngineCatalog.omniSourceRequest.name
      : 'Splash';
  String get source => entry != null
      ? engineSourceLabel(entry!)
      : omni
      ? repositoryDisplayLabel(EngineCatalog.omniSourceRequest.source)
      : 'incoai/splash';
  String get status => entry != null
      ? _statusLabel(entry!)
      : omni
      ? '未安装'
      : '未关联';
  String get version => entry?.version ?? entry?.release?.tag ?? '';
}

class EnginePage extends StatefulWidget {
  const EnginePage({
    super.key,
    required this.catalog,
    required this.pickEngineDirectory,
    this.onDownloadStarted,
  });
  final EngineCatalog catalog;
  final Future<String?> Function() pickEngineDirectory;
  final VoidCallback? onDownloadStarted;
  @override
  State<EnginePage> createState() => _EnginePageState();
}

class _EnginePageState extends State<EnginePage> {
  final _updateChecks = <String, ManagedEngineUpdateCandidate?>{};
  final _checkingUpdates = <String>{};
  String? _error;
  bool _working = false;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _run(widget.catalog.refresh);
    });
  }

  Future<void> _run(Future<void> Function() operation) async {
    if (_working || !mounted) return;
    setState(() {
      _working = true;
      _error = null;
    });
    try {
      await operation();
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _link() async {
    final path = await widget.pickEngineDirectory();
    if (!mounted || path == null) return;
    await _run(() async {
      await widget.catalog.link(path);
    });
  }

  Future<void> _buildSource({EngineSourceBuildRequest? preset}) async {
    final started = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          EngineSourceDialog(catalog: widget.catalog, preset: preset),
    );
    if (started == true && mounted) widget.onDownloadStarted?.call();
  }

  void _install(EngineRegistration entry) {
    _updateChecks.remove(entry.id);
    unawaited(
      widget.catalog.installManaged(entry.id).catchError((Object error) {
        if (mounted) setState(() => _error = error.toString());
      }),
    );
    widget.onDownloadStarted?.call();
  }

  Future<void> _checkUpdate(EngineRegistration entry) async {
    if (!_checkingUpdates.add(entry.id)) return;
    setState(() {
      _updateChecks.remove(entry.id);
      _error = null;
    });
    try {
      final candidate = await widget.catalog.checkManagedUpdate(entry.id);
      if (mounted) setState(() => _updateChecks[entry.id] = candidate);
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      _checkingUpdates.remove(entry.id);
      if (mounted) setState(() {});
    }
  }

  void _update(
    EngineRegistration entry,
    ManagedEngineUpdateCandidate candidate,
  ) {
    setState(() => _error = null);
    unawaited(
      widget.catalog
          .updateManaged(entry.id, candidate: candidate)
          .then((result) {
            if (mounted && result != null) {
              setState(() => _updateChecks[entry.id] = null);
            }
          })
          .catchError((Object error) {
            if (mounted) setState(() => _error = error.toString());
          }),
    );
  }

  void _redownload(EngineRegistration entry) {
    try {
      widget.catalog.assertRedownloadable(entry.id);
    } catch (error) {
      setState(() => _error = '$error');
      return;
    }
    _updateChecks.remove(entry.id);
    unawaited(
      widget.catalog.redownloadManaged(entry.id).catchError((Object error) {
        if (mounted) setState(() => _error = error.toString());
      }),
    );
    widget.onDownloadStarted?.call();
  }

  Future<void> _configure(EngineRegistration entry) async {
    try {
      await widget.catalog.readParameters(entry.id);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => EngineLaunchEditor(
        title: '${engineDisplayName(entry)} · 启动参数',
        initialConfiguration: widget.catalog.launchDefaultsFor(entry.id),
        executable: entry.splashInstallation?.python.path ?? entry.path,
        recognition: widget.catalog.parameterRecognitionFor(entry.id),
        onSave: (configuration) =>
            widget.catalog.saveLaunchDefaults(entry.id, configuration),
      ),
    );
  }

  Future<void> _remove(EngineRegistration entry) async {
    await _run(() async {
      final plan = await widget.catalog.prepareRemoval(entry.id);
      if (!mounted) return;
      final linked = entry.source == EngineSource.linked;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(linked ? '解除引擎关联' : '删除受管引擎'),
          content: SizedBox(
            width: 500,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(engineDisplayName(entry)),
                const SizedBox(height: 12),
                if (linked)
                  Text(entry.path ?? '')
                else ...[
                  Text('${plan.paths.length} 个文件 · ${_size(plan.sizeBytes)}'),
                  const SizedBox(height: 12),
                  Flexible(
                    child: SingleChildScrollView(
                      child: SelectableText(plan.paths.join('\n')),
                    ),
                  ),
                ],
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(linked ? '解除关联' : '删除'),
            ),
          ],
        ),
      );
      await widget.catalog.remove(plan, confirmed: confirmed == true);
      if (confirmed == true) _updateChecks.remove(entry.id);
    });
  }

  void _details(EngineRegistration entry) {
    final sourceBuild = entry.sourceBuild;
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(engineDisplayName(entry)),
        content: SizedBox(
          width: 500,
          child: SingleChildScrollView(
            child: SelectableText(
              [
                engineSourceLabel(entry),
                if (sourceBuild != null) ...[
                  '来源地址 ${sourceBuild['source']}',
                  '请求版本 ${sourceBuild['requested_ref'] ?? '仓库默认版本'}',
                  if (sourceBuild['target'] != null)
                    '构建目标 ${sourceBuild['target']}',
                  '实际提交 ${sourceBuild['commit']}',
                  '构建日志 ${sourceBuild['log_path']}',
                ],
                if (entry.family == EngineFamily.omlx) ...[
                  entry.source == EngineSource.managed
                      ? widget.catalog.omlxEngine!.release.url.toString()
                      : entry.path ?? '',
                  if (entry.omlxReceipt != null) ...[
                    '发行标签 ${entry.omlxReceipt!.releaseLabel} · app 构建 ${entry.omlxReceipt!.build}',
                    'DMG SHA-256 ${entry.omlxReceipt!.dmgSha256 ?? '本地关联：未验证发行 DMG'}',
                    'Bundle 清单 SHA-256 ${entry.omlxReceipt!.bundleManifestSha256}',
                    'Python ${entry.omlxReceipt!.runtimeIdentity.python} · ${entry.omlxReceipt!.runtimeIdentity.architecture}',
                  ],
                ],
                if (entry.version != null) entry.version!,
                if (entry.path != null) entry.path!,
                if (entry.release != null) ...[
                  '发行标签 ${entry.release!.tag}',
                  '归档 ${entry.release!.archiveRoot} · 构建 ${entry.release!.buildNumber}',
                  '提交 ${entry.release!.commit}',
                  entry.release!.url.toString(),
                ],
                if (entry.archiveSha256 != null)
                  '归档 SHA-256 ${entry.archiveSha256}',
                if (entry.binarySha256 != null)
                  '可执行文件 SHA-256 ${entry.binarySha256}',
                '安装 ID ${entry.installationId}',
              ].join('\n\n'),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _omniInstall() {
    final preset = EngineCatalog.omniSourceRequest;
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        IconButton(
          tooltip: '引擎详情',
          icon: const Icon(Icons.info_outline, size: 18),
          onPressed: () => showDialog<void>(
            context: context,
            builder: (context) => AlertDialog(
              title: Text(preset.name),
              content: SelectableText(
                '${preset.source}\n分支 ${preset.ref}\n构建目标 ${preset.target}\n可分别下载视觉和音频编码器。',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ),
        ),
        const IconButton(
          tooltip: '安装后可设置启动参数',
          onPressed: null,
          icon: Icon(Icons.tune, size: 18),
        ),
        FilledButton(
          key: const Key('engine-omni-install'),
          onPressed: widget.catalog.sourceBuilder == null
              ? null
              : () => _buildSource(preset: preset),
          child: Text(
            widget.catalog.sourceBuildActive &&
                    widget.catalog.sourceBuildRequest?.family ==
                        EngineFamily.llamaCppOmni
                ? '管理组件'
                : '安装',
          ),
        ),
      ],
    );
  }

  Widget _tableActions(EngineRegistration entry, bool busy) {
    final checking = _checkingUpdates.contains(entry.id);
    final installing = widget.catalog.managedOperationActive(entry.id);
    busy = busy || checking || installing;
    final linked = entry.source == EngineSource.linked;
    final installed = entry.status == LlamaInstallationStatus.installed;
    final failed = entry.status == LlamaInstallationStatus.failed;
    final canUpdate = widget.catalog.canUpdateManaged(entry.id);
    final canRedownload = !linked && (installed || failed);
    final candidate = _updateChecks[entry.id];
    final checked = _updateChecks.containsKey(entry.id);
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        IconButton(
          key: ValueKey('engine-details:${entry.id}'),
          tooltip: '引擎详情',
          onPressed: () => _details(entry),
          icon: const Icon(Icons.info_outline, size: 18),
        ),
        IconButton(
          key: ValueKey('engine-parameters:${entry.id}'),
          tooltip: '启动参数',
          onPressed: busy ? null : () => _configure(entry),
          icon: const Icon(Icons.tune, size: 18),
        ),
        if (entry.isOfficialOmniMainline &&
            widget.catalog.sourceBuilder != null)
          TextButton(
            onPressed: () =>
                _buildSource(preset: EngineCatalog.omniSourceRequest),
            child: const Text('管理组件'),
          ),
        if (entry.status == LlamaInstallationStatus.installing &&
            widget.onDownloadStarted != null)
          OutlinedButton(
            onPressed: widget.onDownloadStarted,
            child: const Text('查看下载'),
          )
        else if (!linked && !installed)
          FilledButton(
            key: ValueKey('engine-install:${entry.id}'),
            onPressed:
                busy || entry.status == LlamaInstallationStatus.installing
                ? null
                : () => _install(entry),
            child: Text(
              entry.status == LlamaInstallationStatus.installing
                  ? '安装中'
                  : canUpdate
                  ? (failed ? '重试下载' : '下载最新')
                  : (failed ? '重试安装' : '安装'),
            ),
          ),
        if (!linked && installed && canUpdate)
          Tooltip(
            message: candidate != null
                ? '点击下载安装 ${candidate.version}'
                : checked
                ? '点击重新检查更新'
                : '检查上游是否有新版本',
            child: TextButton(
              key: ValueKey('engine-update:${entry.id}'),
              onPressed: busy
                  ? null
                  : () {
                      if (candidate == null) {
                        unawaited(_checkUpdate(entry));
                      } else {
                        _update(entry, candidate);
                      }
                    },
              child: Text(
                checking
                    ? '检查更新中'
                    : candidate != null
                    ? (installing ? '更新中' : '最新版本 ${candidate.version}')
                    : checked
                    ? '无需更新'
                    : '检查更新',
              ),
            ),
          ),
        if (linked || canRedownload)
          PopupMenuButton<String>(
            key: ValueKey('engine-more:${entry.id}'),
            tooltip: '更多',
            enabled: !busy,
            onSelected: (action) {
              switch (action) {
                case 'rebuild':
                  unawaited(
                    _buildSource(
                      preset: entry.isOfficialOmniMainline
                          ? EngineCatalog.omniSourceRequest
                          : EngineCatalog.officialSourceRequest,
                    ),
                  );
                case 'redownload':
                  _redownload(entry);
                case 'remove':
                  unawaited(_remove(entry));
              }
            },
            itemBuilder: (_) => [
              if ((entry.isOfficialLlamaMainline ||
                      entry.isOfficialOmniMainline) &&
                  widget.catalog.sourceBuilder != null)
                PopupMenuItem(
                  value: 'rebuild',
                  enabled: !widget.catalog.sourceBuildActive,
                  child: const Text('从 Git 重新构建'),
                ),
              if (canRedownload)
                const PopupMenuItem(value: 'redownload', child: Text('重新下载')),
              if (linked || installed)
                PopupMenuItem(
                  value: 'remove',
                  child: Text(linked ? '解除关联' : '删除'),
                ),
            ],
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<EngineCatalogState>(
    stream: widget.catalog.changes,
    initialData: widget.catalog.state,
    builder: (context, snapshot) {
      final state = snapshot.data!;
      final busy = _working || state.busy;
      final entries = state.managementEntries;
      final showSplash = !entries.any(
        (entry) => entry.family == EngineFamily.splash,
      );
      final theme = Theme.of(context);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          JevPageHeader(
            title: '引擎管理',
            action: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: '刷新引擎',
                  onPressed: busy || _checkingUpdates.isNotEmpty
                      ? null
                      : () => _run(() async {
                          _updateChecks.clear();
                          await widget.catalog.refresh();
                        }),
                  icon: const Icon(Icons.refresh, size: 18),
                ),
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: busy ? null : _link,
                  icon: const Icon(Icons.link, size: 18),
                  label: const Text('关联引擎'),
                ),
                const SizedBox(width: 8),
                Tooltip(
                  message: widget.catalog.sourceBuilder == null
                      ? '源码构建服务尚未准备'
                      : '从本地仓库或 GitHub 构建新的引擎',
                  child: OutlinedButton.icon(
                    key: const Key('engine-source-open'),
                    onPressed: busy || widget.catalog.sourceBuilder == null
                        ? null
                        : _buildSource,
                    icon: const Icon(Icons.build_outlined, size: 18),
                    label: const Text('从 Git 构建'),
                  ),
                ),
              ],
            ),
          ),
          if (_error != null || state.error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: Text(
                _error ?? state.error!,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.error,
                ),
              ),
            ),
          if (busy) const LinearProgressIndicator(minHeight: 2),
          Expanded(
            child: ManagementTable<_EngineRow>(
              id: 'engines',
              items: [
                for (final entry in entries) _EngineRow(entry, entry.family),
                if (showSplash) const _EngineRow(null, EngineFamily.splash),
                if (!entries.any((e) => e.isOfficialOmniMainline))
                  const _EngineRow(null, EngineFamily.llamaCppOmni),
              ],
              rowKey: (row) => row.id,
              searchText: (row) => '${row.name} ${row.source} ${row.version}',
              status: (row) => row.status,
              columns: [
                ManagementColumn(
                  label: '引擎名',
                  minWidth: 170,
                  flex: 2,
                  compare: (a, b) => a.name.compareTo(b.name),
                  cell: (row) {
                    final entry = row.entry;
                    if (entry == null) {
                      return Text(
                        row.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      );
                    }
                    final notice =
                        entry.error ??
                        widget.catalog.configurationVersionNoticeFor(entry.id);
                    return Tooltip(
                      message: notice ?? engineDisplayName(entry),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            engineDisplayName(entry),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (notice != null)
                            Text(
                              notice,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: entry.error == null
                                    ? null
                                    : theme.colorScheme.error,
                              ),
                            ),
                        ],
                      ),
                    );
                  },
                ),
                ManagementColumn(
                  label: '仓库或本地路径',
                  minWidth: 220,
                  flex: 3,
                  compare: (a, b) => a.source.compareTo(b.source),
                  cell: (row) {
                    final source = row.source;
                    return Tooltip(
                      message: source,
                      child: Text(
                        source,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  },
                ),
                ManagementColumn(
                  label: '版本',
                  minWidth: 160,
                  compare: (a, b) => a.version.compareTo(b.version),
                  cell: (row) => Text(
                    row.entry == null
                        ? (row.omni ? 'main · macOS arm64' : '—')
                        : row.entry!.version == null
                        ? '${row.entry!.release?.tag ?? '未知版本'} · macOS arm64'
                        : engineVersionLabel(row.entry!.version),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                ManagementColumn(
                  label: '状态',
                  minWidth: 150,
                  flex: 0,
                  compare: (a, b) => a.status.compareTo(b.status),
                  cell: (row) => row.entry == null
                      ? JevStatusChip(
                          label: row.status,
                          tone: JevStatusTone.neutral,
                        )
                      : _status(context, row.entry!),
                ),
                ManagementColumn(
                  label: '操作',
                  minWidth: 280,
                  flex: 0,
                  cell: (row) => row.entry != null
                      ? _tableActions(row.entry!, busy)
                      : row.omni
                      ? _omniInstall()
                      : OutlinedButton(
                          onPressed: busy ? null : _link,
                          child: const Text('关联'),
                        ),
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
}

Widget _status(BuildContext context, EngineRegistration entry) {
  final error = entry.status == LlamaInstallationStatus.failed;
  final text = _statusLabel(entry);
  return JevStatusChip(
    label: text,
    tone: error ? JevStatusTone.error : JevStatusTone.neutral,
  );
}

String _statusLabel(EngineRegistration entry) => switch (entry.status) {
  LlamaInstallationStatus.absent => '未安装',
  LlamaInstallationStatus.installing => '安装中',
  LlamaInstallationStatus.installed =>
    entry.source == EngineSource.linked ? '已关联' : '已安装',
  LlamaInstallationStatus.failed => '需要检查',
};

String _size(int value) => formatByteSize(value);
