import 'dart:async';

import 'package:flutter/material.dart';

import 'omni_encoder_row.dart';

import '../engines/engine_catalog.dart';
import '../engines/engine_runtime.dart';
import '../engines/engine_source_build.dart';
import '../gateway/jev_debug.dart';

class EngineSourceDialog extends StatefulWidget {
  const EngineSourceDialog({super.key, required this.catalog, this.preset});
  final EngineCatalog catalog;
  final EngineSourceBuildRequest? preset;
  @override
  State<EngineSourceDialog> createState() => _EngineSourceDialogState();
}

class _EngineSourceDialogState extends State<EngineSourceDialog> {
  final _form = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _source = TextEditingController();
  final _ref = TextEditingController();
  final _cmake = TextEditingController(text: 'cmake');
  DecisionCancellation? _cancellation;
  EngineSourceToolchain? _tools;
  String? _error;
  bool _checking = false;
  bool _cancelRequested = false;
  bool _supportsSystemone = true;
  String _target = 'llama-server';
  EngineFamily _family = EngineFamily.llamaCpp;

  bool get _busy => _checking;
  bool get _isOmni => _family == EngineFamily.llamaCppOmni;

  static String _familyLabel(EngineFamily family) => switch (family) {
    EngineFamily.llamaCpp => 'llama.cpp',
    EngineFamily.llamaCppOmni => 'llama.cpp-omni',
    EngineFamily.omlx => 'oMLX',
    EngineFamily.splash => 'Splash',
    EngineFamily.ghostAneEmbed => 'GhostAneEmbed',
  };

  @override
  void initState() {
    super.initState();
    final preset = widget.preset;
    if (preset == null) return;
    _name.text = preset.name;
    _source.text = preset.source;
    _ref.text = preset.ref ?? '';
    _cmake.text = preset.cmakePath ?? '';
    _supportsSystemone = preset.supportsSystemone;
    _target = preset.target;
    _family = preset.family;
  }

  @override
  void dispose() {
    _cancellation?.cancel();
    _name.dispose();
    _source.dispose();
    _ref.dispose();
    _cmake.dispose();
    super.dispose();
  }

  String? get _cmakePath =>
      _cmake.text.trim().isEmpty ? null : _cmake.text.trim();

  Future<void> _checkTools() async {
    final builder = widget.catalog.sourceBuilder;
    if (_busy || builder == null) return;
    final cancellation = DecisionCancellation();
    setState(() {
      _checking = true;
      _cancelRequested = false;
      _cancellation = cancellation;
      _error = null;
      _tools = null;
    });
    try {
      final tools = await builder.preflight(
        cmakePath: _cmakePath,
        cancellation: cancellation,
      );
      if (mounted) {
        setState(() {
          if (cancellation.isCancelled) {
            _error = tools.missing.isEmpty
                ? '编译工具检查已取消'
                : '编译工具检查已取消：${tools.missing.join('\n')}';
          } else {
            _tools = tools;
          }
        });
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (mounted) {
        setState(() {
          _checking = false;
          _cancelRequested = false;
          _cancellation = null;
        });
      }
    }
  }

  void _build({bool downloadMissing = false}) {
    if (_busy || _form.currentState?.validate() != true) return;
    try {
      final operation = widget.catalog.buildFromSource(
        EngineSourceBuildRequest(
          source: _source.text.trim(),
          name: _name.text.trim(),
          ref: _ref.text.trim().isEmpty ? null : _ref.text.trim(),
          cmakePath: _cmakePath,
          supportsSystemone: _isOmni ? false : _supportsSystemone,
          target: _target,
          family: _family,
        ),
      );
      if (_isOmni && downloadMissing) {
        for (final task in widget.catalog.omniEncoders.values) {
          unawaited(task.ensureInstalled());
        }
      }
      // The catalog owns the job and its error state after this form closes.
      unawaited(
        operation.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      );
      Navigator.pop(context, true);
    } catch (error) {
      setState(() => _error = error.toString());
    }
  }

  void _cancel() {
    setState(() => _cancelRequested = true);
    _cancellation?.cancel();
  }

  String _safe(String value) =>
      sealDebugJson({'message': value})['message'] as String;

  @override
  Widget build(BuildContext context) {
    final tools = _tools;
    return PopScope(
      canPop: !_busy,
      child: AlertDialog(
        title: const Text('从 Git 构建引擎'),
        content: SizedBox(
          width: 640,
          child: SingleChildScrollView(
            child: Form(
              key: _form,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    _isOmni
                        ? '获取源码，在此 Mac 上编译并登记新的 llama.cpp-omni 引擎。'
                        : '获取源码，在此 Mac 上编译并登记新的 llama.cpp 引擎。',
                  ),
                  const SizedBox(height: 6),
                  const Text('构建任务在下载页显示；登记后可给实例选择新引擎。'),
                  if (_isOmni) ...[
                    const SizedBox(height: 12),
                    const Text('MiniCPM-o 5.5 · 独立组件'),
                    StreamBuilder<void>(
                      stream: widget.catalog.downloadChanges,
                      builder: (context, _) => Column(
                        children: [
                          for (final task in widget.catalog.omniEncoders.values)
                            OmniEncoderRow(task: task),
                        ],
                      ),
                    ),
                    const Text('可单独下载或更新。关闭此窗口后，进度和重试入口保留在下载页。'),
                    const Divider(height: 24),
                    const Text('Omni 引擎 · 从源码构建'),
                  ],
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '引擎家族：${_familyLabel(_family)}',
                          key: const Key('engine-source-family'),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          '构建目标：$_target',
                          key: const Key('engine-source-target'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: const Key('engine-source-name'),
                    controller: _name,
                    enabled: !_busy,
                    decoration: const InputDecoration(labelText: '引擎名称'),
                    validator: (value) =>
                        value?.trim().isNotEmpty == true ? null : '请输入引擎名称',
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const Key('engine-source-address'),
                    controller: _source,
                    enabled: !_busy,
                    decoration: const InputDecoration(
                      labelText: '本地 Git 仓库路径或 GitHub 地址',
                    ),
                    validator: (value) =>
                        value?.trim().isNotEmpty == true ? null : '请输入仓库路径或地址',
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const Key('engine-source-ref'),
                    controller: _ref,
                    enabled: !_busy,
                    decoration: const InputDecoration(
                      labelText: '分支、标签或提交（可选）',
                      helperText: '留空使用仓库默认版本',
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    key: const Key('engine-source-cmake'),
                    controller: _cmake,
                    enabled: !_busy,
                    decoration: const InputDecoration(
                      labelText: 'CMake 名称或可执行文件路径',
                      helperText: '可填写本机 CMake 路径；留空自动查找',
                    ),
                    onChanged: (_) => setState(() => _tools = null),
                  ),
                  if (!_isOmni)
                    CheckboxListTile(
                      key: const Key('engine-source-systemone'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('此仓库与版本声明支持原生 JEV 接口'),
                      subtitle: const Text('通过 /v1/systemone 调用；实际不支持时显示引擎错误。'),
                      value: _supportsSystemone,
                      onChanged: _busy
                          ? null
                          : (value) => setState(() {
                              _supportsSystemone = value!;
                            }),
                    ),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      key: const Key('engine-source-check-tools'),
                      onPressed: _busy ? null : _checkTools,
                      icon: const Icon(Icons.checklist),
                      label: Text(_checking ? '正在检查工具…' : '检查编译工具'),
                    ),
                  ),
                  if (tools != null) ...[
                    Text(
                      tools.available ? '编译工具检查通过' : '缺少编译工具',
                      key: const Key('engine-source-tools-status'),
                    ),
                    for (final missing in tools.missing) Text(_safe(missing)),
                    if (tools.executables.containsKey('ccache'))
                      const Text('ccache · 已启用编译缓存')
                    else ...[
                      const Text(
                        'ccache · 可选，当前不可用，将直接编译。可通过 Homebrew 安装后重新检查。',
                      ),
                      const SelectableText('brew install ccache'),
                    ],
                    if (tools.executables.isNotEmpty)
                      ExpansionTile(
                        title: const Text('工具信息'),
                        children: [
                          for (final entry in tools.executables.entries)
                            ListTile(
                              title: Text(entry.key),
                              subtitle: SelectableText(
                                _safe(
                                  '${entry.value}\n${tools.versions[entry.key] ?? ''}',
                                ),
                              ),
                            ),
                        ],
                      ),
                  ],
                  if (_busy) const LinearProgressIndicator(),
                  if (_busy)
                    Text(
                      _cancelRequested ? '正在取消并收尾…' : '检查编译工具…',
                      key: const Key('engine-source-phase'),
                    ),
                  if (_error != null)
                    Text(
                      _safe(_error!),
                      key: const Key('engine-source-error'),
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          if (_busy)
            TextButton(
              key: const Key('engine-source-cancel'),
              onPressed: _cancelRequested ? null : _cancel,
              child: const Text('取消检查'),
            )
          else
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          if (_isOmni)
            OutlinedButton(
              onPressed: _busy || widget.catalog.sourceBuildActive
                  ? null
                  : () => _build(downloadMissing: true),
              child: const Text('构建并补齐组件'),
            ),
          FilledButton(
            key: const Key('engine-source-build'),
            onPressed: _busy || widget.catalog.sourceBuildActive
                ? null
                : _build,
            child: const Text('构建并登记'),
          ),
        ],
      ),
    );
  }
}
