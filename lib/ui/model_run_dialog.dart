import 'dart:async';

import 'package:flutter/material.dart';

import '../engines/engine_catalog.dart';
import '../engines/engine_labels.dart';
import '../engines/engine_launch_configuration.dart';
import 'engine_launch_editor.dart';
import 'parameter_editor.dart';
import 'splash_memory_panel.dart';
import '../engines/splash_engine.dart';
import '../engines/model_launch_test.dart';
import '../engines/engine_runtime.dart';
import '../engines/llama_engine.dart' show LlamaInstallationStatus;
import '../storage/local_model_package.dart';
import '../engines/model_launch_draft_controller.dart';
import '../storage/model_library.dart';

Future<void> showModelRunDialog(
  BuildContext context, {
  required EngineCatalog catalog,
  required ModelLibrary library,
  required LocalModelPackage modelPackage,
  required LocalModelVariant variant,
}) => showDialog<void>(
  context: context,
  barrierDismissible: true,
  builder: (_) => ModelRunDialog(
    catalog: catalog,
    library: library,
    modelPackage: modelPackage,
    variant: variant,
  ),
);

class ModelRunDialog extends StatefulWidget {
  const ModelRunDialog({
    super.key,
    required this.catalog,
    required this.library,
    required this.modelPackage,
    required this.variant,
    this.modelChoices,
    this.initialEngineId,
    this.initialConfiguration,
    this.initialName,
    this.initialModelName,
    this.onModelNameChanged,
    this.initialSplashAssemblyPath,
    this.initialInstanceId,
    this.onSaveInstance,
    this.contextPreview,
  });
  final EngineCatalog catalog;
  final ModelLibrary library;
  final LocalModelPackage modelPackage;
  final LocalModelVariant variant;
  final List<LibraryArtifact>? modelChoices;
  final String? initialEngineId;
  final EngineLaunchConfiguration? initialConfiguration;
  final String? initialName;
  final String? initialModelName;
  final ValueChanged<String>? onModelNameChanged;
  final String? initialInstanceId;
  final String? initialSplashAssemblyPath;
  final List<({String label, int? before, int? after})> Function(
    EngineLaunchConfiguration, {
    int? Function()? resolvedContext,
  })?
  contextPreview;
  final Future<void> Function(
    String name,
    String engineId,
    LibraryArtifact artifact,
    EngineLaunchConfiguration configuration,
  )?
  onSaveInstance;
  @override
  State<ModelRunDialog> createState() => _ModelRunDialogState();
}

class _ModelRunDialogState extends State<ModelRunDialog> {
  late final ModelLaunchDraftController _controller;
  late final _instanceName = TextEditingController(
    text: widget.initialName ?? widget.modelPackage.name,
  );
  late final _modelName = TextEditingController(
    text: widget.initialModelName ?? '',
  );
  final _argumentText = TextEditingController();

  @override
  void initState() {
    super.initState();
    _controller = ModelLaunchDraftController(
      catalog: widget.catalog,
      initialPackage: widget.modelPackage,
      initialVariant: widget.variant,
      initialEngineId: widget.initialEngineId,
      initialInstanceId: widget.initialInstanceId,
      initialConfiguration: widget.initialConfiguration,
      initialSplashAssemblyPath: widget.initialSplashAssemblyPath,
      modelChoices: widget.modelChoices,
      onSaveInstance: widget.onSaveInstance,
    )..addListener(_syncArgumentText);
    _controller.start();
  }

  void _syncArgumentText() {
    if (_argumentText.text != _controller.argumentText) {
      _argumentText.value = TextEditingValue(
        text: _controller.argumentText,
        selection: TextSelection.collapsed(
          offset: _controller.argumentText.length,
        ),
      );
    }
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_syncArgumentText)
      ..dispose();
    _instanceName.dispose();
    _modelName.dispose();
    _argumentText.dispose();
    super.dispose();
  }

  Future<void> _submit({required bool test}) async {
    final shouldPop = await _controller.submit(
      test: test,
      instanceName: _instanceName.text,
    );
    if (shouldPop && mounted) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final theme = Theme.of(context);
        final entries = widget.catalog.state.entries
            .where((e) => e.status == LlamaInstallationStatus.installed)
            .toList();
        final asset = _controller.configurationAsset;
        final (:draft, :generationError) = _controller.evaluateDraft();
        final entry = entries
            .where((e) => e.id == _controller.engineId)
            .firstOrNull;
        final check = asset == null || draft == null
            ? null
            : _controller.drafterCheckFor(entry?.id, asset.id, draft);
        final impact = draft == null || _controller.previewBlocked
            ? const <({String label, int? before, int? after})>[]
            : widget.contextPreview?.call(
                    draft,
                    resolvedContext: () => entry == null
                        ? null
                        : widget.catalog.contextLengthForConfiguration(
                            entry.id,
                            draft,
                          ),
                  ) ??
                  const <({String label, int? before, int? after})>[];
        final busy = _controller.working || _controller.loading;
        final decisionModel = asset?.kind == AssetKind.decision;
        final choices = widget.modelChoices;
        final splash =
            entry?.family == EngineFamily.splash &&
                asset != null &&
                asset.kind != AssetKind.embedding
            ? widget.catalog.runtimeFor(entry!.id)
            : null;
        return PopScope(
          canPop: !_controller.working,
          child: Dialog(
            insetPadding: const EdgeInsets.all(24),
            child: SizedBox(
              width: splash is SplashEngine ? 1250 : 1160,
              height: (MediaQuery.sizeOf(context).height - 72)
                  .clamp(400, 850)
                  .toDouble(),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(22, 18, 22, 14),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            widget.onSaveInstance == null ? '运行模型' : '实例配置',
                            style: theme.textTheme.titleLarge,
                          ),
                        ),
                        if (_controller.loading || _controller.detectingVision)
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                      ],
                    ),
                    const SizedBox(height: 15),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (widget.onSaveInstance != null) ...[
                          Expanded(
                            child: TextField(
                              key: const Key('launch-instance-name'),
                              controller: _instanceName,
                              enabled: !busy,
                              decoration: const InputDecoration(
                                labelText: '实例名称',
                              ),
                            ),
                          ),
                          const SizedBox(width: 14),
                        ],
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            key: ValueKey('instance-engine:${entry?.id}'),
                            initialValue: entry?.id,
                            hint: widget.initialEngineId == null
                                ? null
                                : const Text('已保存的引擎不可用，请选择引擎'),
                            isExpanded: true,
                            isDense: false,
                            decoration: const InputDecoration(
                              labelText: '推理引擎',
                            ),
                            itemHeight: null,
                            selectedItemBuilder: (context) => [
                              for (final e in entries)
                                Align(
                                  alignment: Alignment.centerLeft,
                                  child: Text(
                                    '${engineDisplayName(e)} · ${engineVersionLabel(e.version)}',
                                    softWrap: true,
                                    overflow: TextOverflow.visible,
                                    style: theme.textTheme.bodyMedium,
                                  ),
                                ),
                            ],
                            items: [
                              for (final e in entries)
                                DropdownMenuItem(
                                  value: e.id,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        engineDisplayName(e),
                                        softWrap: true,
                                        overflow: TextOverflow.visible,
                                        style: theme.textTheme.bodyMedium,
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        '${engineVersionLabel(e.version)} · ${engineSourceLabel(e)}',
                                        softWrap: true,
                                        overflow: TextOverflow.visible,
                                        style: theme.textTheme.bodySmall,
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                            onChanged: busy
                                ? null
                                : (id) => unawaited(
                                    _controller.selectEngine(
                                      id,
                                      userSelected: true,
                                    ),
                                  ),
                          ),
                        ),
                        if (choices != null && choices.isNotEmpty) ...[
                          const SizedBox(width: 14),
                          Expanded(
                            child: DropdownButtonFormField<String>(
                              key: ValueKey('instance-model:${asset?.id}'),
                              initialValue:
                                  choices.any((a) => a.id == asset?.id)
                                  ? asset?.id
                                  : null,
                              isExpanded: true,
                              isDense: false,
                              itemHeight: null,
                              decoration: const InputDecoration(
                                labelText: '目标模型',
                              ),
                              items: [
                                for (final a in choices)
                                  DropdownMenuItem(
                                    value: a.id,
                                    child: Text(
                                      a.name,
                                      softWrap: true,
                                      overflow: TextOverflow.visible,
                                    ),
                                  ),
                              ],
                              onChanged: busy
                                  ? null
                                  : (id) {
                                      if (id != null) {
                                        unawaited(_controller.selectModel(id));
                                      }
                                    },
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (widget.initialModelName != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: TextField(
                          key: const Key('launch-model-name'),
                          controller: _modelName,
                          onChanged: widget.onModelNameChanged,
                          enabled: !busy,
                          decoration: const InputDecoration(
                            labelText: '模型名字',
                            helperText: '客户端使用的 model 名字。修改后请同步更新客户端配置。',
                          ),
                        ),
                      ),
                    if (choices == null)
                      Padding(
                        padding: const EdgeInsets.only(top: 9),
                        child: Text(
                          '${_controller.package.name} · ${_controller.variant.label}',
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    const SizedBox(height: 15),
                    Expanded(
                      child: draft == null || asset == null
                          ? Center(
                              child: Text(
                                _controller.loading ? '正在读取配置…' : '请先安装或关联引擎',
                              ),
                            )
                          : ParameterEditor(
                              key: ValueKey(
                                'parameter-editor:${_controller.engineId}/${asset.id}',
                              ),
                              family: draft.family,
                              formValues: _controller.formValues,
                              initialFormValues:
                                  _controller.baseline?.formValues ?? const {},
                              generationValues: _controller.generationValues,
                              initialGenerationValues:
                                  _controller.baseline?.generation.values ??
                                  const {},
                              drafter: _controller.drafter,
                              initialDrafter: _controller.baseline?.drafter,
                              splashModel: draft.family == EngineFamily.splash
                                  ? asset
                                  : null,
                              splashVision:
                                  draft.family == EngineFamily.splash &&
                                      asset.kind != AssetKind.embedding
                                  ? _controller.splashVision
                                  : null,
                              initialSplashVision:
                                  draft.family == EngineFamily.splash &&
                                      asset.kind != AssetKind.embedding
                                  ? _controller.baseline?.splashVision
                                  : null,
                              splashVisionUsesProjector: asset.format == 'GGUF',
                              actualSplashVision: _controller.actualVisionFor(
                                widget.initialInstanceId,
                              ),
                              onSplashVisionChanged:
                                  _controller.changeSplashVision,
                              detectingSplashVision:
                                  _controller.detectingVision,
                              splashVisionDetectionError:
                                  _controller.visionDetectionError,
                              check: check,
                              actualDrafter: _controller.actualDrafterFor(
                                widget.initialInstanceId,
                              ),
                              legacyDrafter: _controller.legacyDrafter,
                              recognition: entry == null
                                  ? null
                                  : widget.catalog.parameterRecognitionFor(
                                      entry.id,
                                    ),
                              command: _controller.preview,
                              enabled: !busy,
                              showGeneration:
                                  draft.family != EngineFamily.llamaCppOmni &&
                                  asset.kind != AssetKind.embedding &&
                                  !decisionModel,
                              showDrafter:
                                  draft.family != EngineFamily.omlx &&
                                  draft.family != EngineFamily.llamaCppOmni &&
                                  asset.kind != AssetKind.embedding,
                              decisionModel: decisionModel,
                              capacityChanges: impact,
                              memoryPreview: splash is SplashEngine
                                  ? SplashMemoryPreview.forDraft(
                                      splash,
                                      asset,
                                      draft,
                                    )
                                  : null,
                              onFormChanged: _controller.setFormValues,
                              onGenerationChanged:
                                  _controller.setGenerationValues,
                              onDrafterSourceConfirmed:
                                  _controller.markLegacyDrafterResolved,
                              onDrafterChanged: _controller.setDrafter,
                              onCheckDrafter: _controller.checkDrafter,
                              argumentEditor: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  TextField(
                                    key: const Key('engine-argument-text'),
                                    controller: _argumentText,
                                    enabled: !busy,
                                    minLines: 3,
                                    maxLines: 7,
                                    onChanged: _controller.setArgumentText,
                                    decoration: InputDecoration(
                                      labelText: '可选启动参数文本',
                                      helperText: '已知参数可直接在各分组设置；同名调优项仍为文本优先。',
                                      errorText: _controller.previewBlocked
                                          ? _controller.error
                                          : null,
                                      errorMaxLines: 3,
                                    ),
                                  ),
                                  const SizedBox(height: 15),
                                  if (_controller.preview != null)
                                    EngineLaunchCommandView(
                                      command: _controller.preview!,
                                    ),
                                ],
                              ),
                            ),
                    ),
                    if (_controller.working)
                      const LinearProgressIndicator(minHeight: 2),
                    if (generationError != null ||
                        _controller.error != null ||
                        _controller.result != null)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Text(
                          generationError ??
                              _controller.error ??
                              _controller.result!,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color:
                                generationError != null ||
                                    _controller.error != null
                                ? theme.colorScheme.error
                                : null,
                          ),
                        ),
                      ),
                    const Divider(height: 18),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '保存配置不启动模型；生成默认值用于下一次请求。\n'
                            '${asset?.kind != AssetKind.embedding && !decisionModel ? '测试运行仅本次输出上限 $modelLaunchTestMaxTokens token，只验证能否返回正文（Splash 与 llama.cpp 关闭思考）。' : ''}'
                            '临时测试实例完成后停止，不改保存配置。',
                            style: theme.textTheme.bodySmall,
                          ),
                        ),
                        TextButton(
                          onPressed: _controller.working
                              ? (_controller.canCancelTest
                                    ? _controller.cancelTest
                                    : null)
                              : () => Navigator.pop(context),
                          child: Text(
                            _controller.working
                                ? (_controller.testing
                                      ? '取消测试'
                                      : _controller.saving
                                      ? '取消'
                                      : '取消检查')
                                : '取消',
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          onPressed:
                              busy ||
                                  _controller.detectingVision ||
                                  entry == null ||
                                  _controller.previewBlocked ||
                                  generationError != null ||
                                  !widget.catalog.runtimeEnabled
                              ? null
                              : () => _submit(test: true),
                          child: const Text('测试运行'),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed:
                              busy ||
                                  _controller.detectingVision ||
                                  entry == null ||
                                  draft == null ||
                                  asset == null ||
                                  generationError != null
                              ? null
                              : () => _submit(test: false),
                          child: Text(_controller.saving ? '保存中…' : '保存'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
