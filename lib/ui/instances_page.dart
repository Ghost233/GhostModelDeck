import 'dart:async';

import 'package:flutter/material.dart';

import 'app_theme.dart';
import 'ane_preparation_progress.dart';
import '../engines/ane_cache.dart';
import '../engines/engine_labels.dart';
import '../engines/launch_instances.dart';
import 'ane_cache_dialog.dart';
import '../engines/splash_preparation.dart';
import '../gateway/jev_models.dart';
import '../storage/local_model_package.dart';
import 'model_run_dialog.dart';
import '../platform/native_bridge.dart';
import '../platform/sdk_service.dart';
import 'management_table.dart';
import '../engines/engine_runtime.dart';
import '../engines/llama_engine.dart' show LlamaInstallationStatus;
import '../engines/omni_engine.dart';
import '../engines/omni_engine_models.dart';

class InstancesPage extends StatefulWidget {
  const InstancesPage({
    super.key,
    required this.instances,
    this.initialArtifactId,
    this.onInitialArtifactHandled,
    this.prepare,
    this.startupSet,
    this.models,
    this.referenceLabels,
    this.runtimes,
  });
  final LaunchInstances instances;
  final String? initialArtifactId;
  final VoidCallback? onInitialArtifactHandled;
  final Future<void> Function()? prepare;
  final StartupModelSet? startupSet;
  final JevModels? models;
  final List<String> Function(LaunchInstance)? referenceLabels;

  /// Optional runtime override for focused endpoint display tests.
  final Iterable<EngineRuntime>? runtimes;
  @override
  State<InstancesPage> createState() => _InstancesPageState();
}

class _InstancesPageState extends State<InstancesPage> {
  final _working = <String>{};
  String? _error;
  String? _errorFile;
  ({LaunchInstance instance, MissingSplashTokenizer tokenizer})? _repair;
  String? _downloading;
  bool _preparing = true;
  StreamSubscription<void>? _startupChanges;
  @override
  void initState() {
    super.initState();
    _startupChanges = widget.startupSet?.changes.listen((_) {
      if (mounted) setState(() {});
    });
    unawaited(_prepare());
  }

  Future<void> _prepare() async {
    try {
      await widget.prepare?.call();
      await widget.startupSet?.load();
      if (!mounted) return;
      setState(() => _preparing = false);
      if (widget.initialArtifactId != null) {
        final artifact = widget.initialArtifactId;
        widget.onInitialArtifactHandled?.call();
        await _edit(artifactId: artifact);
      }
    } catch (error, stack) {
      await _showFailure(error, stack);
      if (mounted) {
        setState(() {
          _preparing = false;
        });
      }
    }
  }

  Future<void> _showFailure(
    Object error,
    StackTrace stack, {
    LaunchInstance? instance,
    MissingSplashTokenizer? retry,
  }) async {
    final tokenizer = error is MissingSplashTokenizer ? error : retry;
    String summary;
    String? path;
    try {
      final failure = await widget.instances.recordFailure(error, stack);
      path = failure.path;
      summary = error is MissingSplashTokenizer
          ? 'Splash 缺少兼容分词器。可从 Hugging Face 下载 ${MissingSplashTokenizer.repo} 的分词器，无需重新下载模型权重。'
          : failure.summary;
    } catch (loggingError) {
      summary = '${error.toString().split('\n').first}；完整错误保存失败：$loggingError';
    }
    if (!mounted) return;
    setState(() {
      _error = summary;
      _errorFile = path;
      _repair = instance != null && tokenizer != null
          ? (instance: instance, tokenizer: tokenizer)
          : null;
    });
  }

  @override
  void dispose() {
    unawaited(_startupChanges?.cancel());
    super.dispose();
  }

  @override
  void didUpdateWidget(InstancesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.startupSet != widget.startupSet) {
      unawaited(_startupChanges?.cancel());
      _startupChanges = widget.startupSet?.changes.listen((_) {
        if (mounted) setState(() {});
      });
    }
    if (widget.initialArtifactId != null &&
        oldWidget.initialArtifactId != widget.initialArtifactId) {
      final artifact = widget.initialArtifactId;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        widget.onInitialArtifactHandled?.call();
        unawaited(
          _edit(artifactId: artifact).catchError((Object error) {
            if (mounted) setState(() => _error = '$error');
          }),
        );
      });
    }
  }

  Future<void> _edit({LaunchInstance? existing, String? artifactId}) async {
    final store = widget.instances;
    final models = store.catalog.library.state.artifacts
        .where(
          (a) =>
              ['GGUF', 'Safetensors'].contains(a.format) &&
              a.architecture != 'clip' &&
              !RegExp(
                r'^mmproj(?:[-_.]|$)',
                caseSensitive: false,
              ).hasMatch(a.name),
        )
        .toList();
    var asset = existing == null
        ? artifactId == null
              ? models.firstOrNull
              : models.where((a) => a.id == artifactId).firstOrNull
        : models.where((a) => a.id == existing.artifactId).firstOrNull;
    if (asset == null && existing != null && models.isNotEmpty) {
      String? selected;
      final chosen = await showDialog<String>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
            key: const Key('instance-rebind-dialog'),
            title: const Text('重新关联目标模型'),
            content: SizedBox(
              width: 560,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('原模型文件已缺失或不能作为主模型，请明确选择新的目标模型。'),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<String>(
                    key: const Key('instance-rebind-choice'),
                    initialValue: selected,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '目标模型'),
                    items: [
                      for (final model in models)
                        DropdownMenuItem(
                          value: model.id,
                          child: Tooltip(
                            message: model.files.first.path,
                            child: Text(
                              model.name,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ),
                    ],
                    onChanged: (value) => update(() => selected = value),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                key: const Key('instance-rebind-confirm'),
                onPressed: selected == null
                    ? null
                    : () => Navigator.pop(dialogContext, selected),
                child: const Text('继续'),
              ),
            ],
          ),
        ),
      );
      if (!mounted || chosen == null) return;
      asset = models.where((model) => model.id == chosen).firstOrNull;
    }
    final selectedAsset = asset;
    if (selectedAsset == null) {
      setState(() => _error = '请先关联可用的主模型；缺失实例的配置继续保留');
      return;
    }
    final variant = LocalModelVariant(
      id: selectedAsset.id,
      label: '${selectedAsset.format} · ${selectedAsset.quantization ?? ''}',
      artifacts: [selectedAsset],
    );
    var modelName = existing?.publicName;
    await showDialog<void>(
      context: context,
      builder: (_) => ModelRunDialog(
        catalog: store.catalog,
        library: store.catalog.library,
        modelPackage: localModelPackageFromArtifact(
          selectedAsset,
          variant: variant,
        ),
        variant: variant,
        modelChoices: models,
        initialEngineId: existing?.engineId,
        initialConfiguration: existing?.configuration,
        initialName: existing?.name,
        initialModelName: existing?.publicName,
        onModelNameChanged: (value) => modelName = value,
        initialInstanceId: existing?.id,
        initialSplashAssemblyPath: existing?.splashAssembly,
        contextPreview: existing == null || widget.models == null
            ? null
            : (configuration, {resolvedContext}) =>
                  widget.models!.previewContextChange(
                    existing.id,
                    configuration,
                    resolvedContext: resolvedContext,
                  ),
        onSaveInstance: (name, engine, model, configuration) async {
          final keepSplash =
              existing?.splashAssembly != null &&
              configuration.family == EngineFamily.splash &&
              model.id == existing!.artifactId;
          await store.save(
            id: existing?.id,
            name: name,
            artifactId: model.id,
            engineId: engine,
            configuration: configuration,
            publicName: modelName,
            splashAssembly: keepSplash ? existing.splashAssembly : null,
            clearSplashAssembly: existing != null && !keepSplash,
          );
        },
      ),
    );
  }

  Future<void> _operate(
    String id,
    Future<void> Function() action, {
    MissingSplashTokenizer? download,
  }) async {
    if (!_working.add(id)) return;
    final store = widget.instances;
    final instance = store.find(id);
    final generation = store.catalog.runtimeGeneration;
    setState(() {
      _error = null;
      _errorFile = null;
      _repair = null;
      if (download != null) _downloading = id;
    });
    try {
      if (download != null) {
        await download.download();
        if (!mounted || store != widget.instances) return;
        setState(() => _downloading = null);
        if (store.find(id) != instance ||
            generation != store.catalog.runtimeGeneration) {
          throw StateError('分词器已下载，实例或引擎状态已变更，请手动运行');
        }
      }
      await action();
    } catch (error, stack) {
      await _showFailure(
        error,
        stack,
        instance: instance,
        retry: _downloading == id ? download : null,
      );
    } finally {
      _working.remove(id);
      if (_downloading == id) _downloading = null;
      if (mounted) setState(() {});
    }
  }

  Future<void> _editJevBudget(LaunchInstance definition) async {
    final input = TextEditingController(
      text: '${definition.jevRequestTimeoutSeconds}',
    );
    String? error;
    try {
      final seconds = await showDialog<int>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
            title: const Text('JEV 请求预算'),
            content: TextField(
              key: const Key('instance-jev-budget'),
              controller: input,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: '整轮请求预算（秒）',
                helperText: '默认 60 秒；保存后用于新的 HTTP/MCP 请求。',
                errorText: error,
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  final seconds = int.tryParse(input.text);
                  if (seconds == null || seconds < 1) {
                    update(() => error = '请输入正整数秒');
                  } else {
                    Navigator.pop(context, seconds);
                  }
                },
                child: const Text('保存'),
              ),
            ],
          ),
        ),
      );
      if (seconds == null) return;
      await _operate(definition.id, () async {
        final current = widget.instances.find(definition.id);
        if (current == null) throw StateError('实例已删除');
        await widget.instances.save(
          id: current.id,
          name: current.name,
          artifactId: current.artifactId,
          engineId: current.engineId,
          configuration: current.configuration,
          splashAssembly: current.splashAssembly,
          jevRequestTimeoutSeconds: seconds,
        );
      });
    } finally {
      input.dispose();
    }
  }

  Future<void> _delete(LaunchInstance definition) async {
    final refs = <String>[
      if (widget.startupSet?.entries.any(
            (e) => e.instanceId == definition.id,
          ) ==
          true)
        '应用启动加载集合',
      if (widget.models != null)
        for (final model in widget.models!.definitions)
          if (model.bindings.any((b) => b.instanceId == definition.id))
            '委员会「${model.name}」',
      if (widget.referenceLabels != null)
        ...widget.referenceLabels!(definition),
    ];
    final baseMessage = '删除“${definition.name}”的启动配置，保留模型和引擎文件。引用它的委员会将标红。';
    final contentText = refs.isEmpty
        ? baseMessage
        : '$baseMessage\n\n当前引用：${refs.join('、')}。';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('删除实例配置'),
        content: Text(contentText),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _operate(
        definition.id,
        () => widget.instances.delete(definition.id),
      );
    }
  }

  Future<void> _renamePublic(LaunchInstance definition) async {
    final input = TextEditingController(text: definition.publicName);
    String? error;
    var saving = false;
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => StatefulBuilder(
          builder: (context, update) => AlertDialog(
            title: const Text('修改调用名'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('保存后旧调用名立即失效，请同步更新客户端配置。实例显示名和运行参数保持。'),
                TextField(
                  controller: input,
                  enabled: !saving,
                  decoration: const InputDecoration(labelText: '公开调用名'),
                ),
                if (error != null)
                  Text(
                    error!,
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: Theme.of(context).colorScheme.error),
                  ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: saving ? null : () => Navigator.pop(dialogContext),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: saving
                    ? null
                    : () async {
                        update(() {
                          saving = true;
                          error = null;
                        });
                        try {
                          await widget.instances.renamePublicName(
                            definition.id,
                            input.text,
                          );
                          if (dialogContext.mounted) {
                            Navigator.pop(dialogContext);
                          }
                        } catch (failure) {
                          if (dialogContext.mounted) {
                            update(() {
                              saving = false;
                              error = failure is StateError
                                  ? failure.message
                                  : '$failure';
                            });
                          }
                        }
                      },
                child: const Text('保存'),
              ),
            ],
          ),
        ),
      );
    } finally {
      input.dispose();
    }
  }

  int? _parallelism(LaunchInstance definition) =>
      _runsFor(definition)
          .where((run) => run.hasLiveProcess)
          .map((run) => run.inferenceConcurrency)
          .nonNulls
          .firstOrNull ??
      definition.configuration.inferenceConcurrency;

  List<RuntimeInstance> _runsFor(LaunchInstance definition) {
    final runtimes = widget.runtimes;
    if (runtimes == null) return widget.instances.runsFor(definition.id);
    return [
      for (final runtime in runtimes)
        for (final run in runtime.runtimeInstances)
          if (run.launchInstanceId == definition.id) run,
    ];
  }

  String _stateLabel(LaunchInstance definition) {
    if (_preparing) return '准备中';
    final missing = widget.instances.missingReason(definition);
    String liveState(String state) =>
        missing == null ? state : '$state · $missing';
    final runs = _runsFor(definition);
    if (runs.any((run) => run.status == RuntimeInstanceStatus.stopping)) {
      return liveState('停止中');
    }
    if (runs.any((run) => run.status == RuntimeInstanceStatus.initializing)) {
      return liveState('初始化中');
    }
    if (widget.instances.isStarting(definition.id)) return liveState('启动中');
    if (runs.any(
      (run) =>
          run.status == RuntimeInstanceStatus.ready &&
          run.acceptingRequests &&
          run.hasLiveProcess,
    )) {
      return liveState('运行中');
    }
    if (missing != null) return missing;
    if (widget.instances.startErrorFor(definition.id) != null ||
        runs.any((run) => run.status == RuntimeInstanceStatus.failed)) {
      return '失败';
    }
    return runs.isEmpty ? '已保存' : '已停止';
  }

  Future<void> _showActualCommand(LaunchInstance definition) async {
    final command = widget.instances.actualCommand(definition.id);
    if (command == null) return;
    final origin = widget.instances.runningOrigin(definition.id);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('实际启动命令'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (origin != null)
                Text(
                  '实际运行 · ${engineDisplayName(origin)} · ${widget.instances.runningVersion(definition.id) ?? '版本未提供'}',
                ),
              SelectableText(command.displayText),
            ],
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

  Widget _tableActions(LaunchInstance definition) {
    final busy = _preparing || _working.contains(definition.id);
    final starting = widget.instances.isStarting(definition.id);
    final live = _runsFor(definition).any((run) => run.hasLiveProcess);
    final missing = _preparing
        ? null
        : widget.instances.missingReason(definition);
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        TextButton(
          key: ValueKey('instance-parameters:${definition.id}'),
          onPressed: busy ? null : () => _edit(existing: definition),
          child: const Text('编辑参数'),
        ),
        if (starting)
          TextButton(
            onPressed: () async {
              try {
                await widget.instances.stop(definition.id);
              } catch (error, stack) {
                await _showFailure(error, stack);
              }
            },
            child: const Text('取消启动'),
          )
        else if (live)
          TextButton(
            onPressed: busy
                ? null
                : () => _operate(
                    definition.id,
                    () => widget.instances.stop(definition.id),
                  ),
            child: const Text('停止'),
          )
        else
          TextButton(
            onPressed:
                busy ||
                    missing != null ||
                    !widget.instances.catalog.runtimeEnabled
                ? null
                : () => _operate(definition.id, () async {
                    await widget.instances.start(definition.id);
                  }),
            child: const Text('运行'),
          ),
        PopupMenuButton<String>(
          key: ValueKey('instance-more:${definition.id}'),
          tooltip: '更多',
          enabled: !busy,
          onSelected: (action) async {
            if (action == 'rename') {
              await _renamePublic(definition);
            } else if (action == 'copy') {
              await _operate(definition.id, () async {
                await widget.instances.copy(definition.id);
              });
            } else if (action == 'budget') {
              await _editJevBudget(definition);
            } else if (action == 'command') {
              await _showActualCommand(definition);
            } else if (action == 'coreai-cache') {
              final asset = widget.instances.catalog.library.state.artifacts
                  .where((a) => a.id == definition.artifactId)
                  .firstOrNull;
              if (asset != null) {
                final rules = widget.instances.catalog.parameterRecognitionFor(
                  definition.engineId,
                );
                await showAneCacheDialog(
                  context,
                  catalog: widget.instances.catalog,
                  asset: asset,
                  instances: widget.instances,
                  preferredEngineId: definition.engineId,
                  initialCtxSize:
                      definition.configuration.contextLengthFor(
                        recognition: rules,
                      ) ??
                      defaultAneCacheCtxSize,
                );
              }
            } else {
              await _delete(definition);
            }
          },
          itemBuilder: (_) {
            final engine = widget.instances.catalog.state.entries
                .where((e) => e.id == definition.engineId)
                .firstOrNull;
            final asset = widget.instances.catalog.library.state.artifacts
                .where((a) => a.id == definition.artifactId)
                .firstOrNull;
            final showCoreAiCache =
                engine?.family == EngineFamily.ghostAneEmbed &&
                engine?.status == LlamaInstallationStatus.installed &&
                asset != null &&
                isGhostAneCacheEligible(asset);
            return [
              const PopupMenuItem(value: 'rename', child: Text('修改调用名')),
              const PopupMenuItem(value: 'copy', child: Text('复制')),
              PopupMenuItem(
                value: 'budget',
                child: Text('JEV 预算 ${definition.jevRequestTimeoutSeconds} 秒'),
              ),
              if (showCoreAiCache)
                const PopupMenuItem(
                  value: 'coreai-cache',
                  child: Text('Core AI 缓存'),
                ),
              if (widget.instances.actualCommand(definition.id) != null)
                const PopupMenuItem(value: 'command', child: Text('实际启动命令')),
              PopupMenuItem(
                value: 'delete',
                enabled: !live && !starting,
                child: const Text('删除配置'),
              ),
            ];
          },
        ),
      ],
    );
  }

  Widget _omniEndpointBlock(
    LaunchInstances store,
    LaunchInstance instance,
    ThemeData theme,
  ) {
    OmniEngine? liveRuntime;
    for (final runtime in widget.runtimes ?? store.catalog.runtimes) {
      if (runtime is! OmniEngine) continue;
      final run = runtime.runtimeInstances
          .where(
            (value) =>
                value.launchInstanceId == instance.id && value.hasLiveProcess,
          )
          .firstOrNull;
      if (run != null) {
        liveRuntime = runtime;
        break;
      }
    }
    final endpoints = liveRuntime != null
        ? liveRuntime.endpointUrlsFor(instance.id)
        : OmniDefaults.nativeEndpoints;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${instance.name}${liveRuntime == null ? '（未运行，显示默认端点）' : '（运行中）'}',
          style: theme.textTheme.bodyMedium,
        ),
        for (var index = 0; index < endpoints.length; index++)
          SelectableText(
            endpoints[index],
            key: ValueKey('omni-endpoint:${instance.id}:$index'),
          ),
        Text(
          '不支持普通 OpenAI 端点（${OmniDefaults.unsupportedEndpoints.join('、')}）',
          key: ValueKey('omni-unsupported:${instance.id}'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.error,
          ),
        ),
      ],
    );
  }

  Widget _omniEndpoints(LaunchInstances store, List<LaunchInstance> instances) {
    final theme = Theme.of(context);
    return Container(
      key: const Key('omni-endpoints-panel'),
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLowest,
        border: Border.all(color: theme.colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Omni 原生端点', style: theme.textTheme.titleSmall),
          const SizedBox(height: 6),
          for (final instance in instances) ...[
            _omniEndpointBlock(store, instance, theme),
            const SizedBox(height: 8),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<void>(
    stream: widget.instances.changes,
    builder: (context, _) {
      final store = widget.instances;
      final definitions = store.definitions;
      final preparations = <Widget>[
        if (!_preparing)
          for (final definition in definitions)
            for (final run in _runsFor(definition))
              if (run.preparationStartedAt case final start?)
                AnePreparationProgress(
                  key: ValueKey((run.id, run.generation)),
                  name: definition.name,
                  startedAt: start,
                  progress: run.aneProgress,
                  phase: run.startupProgress ?? '正在加载模型…',
                ),
      ];
      final assets = {
        for (final asset in store.catalog.library.state.artifacts)
          asset.id: asset,
      };
      final engines = {
        for (final entry in store.catalog.state.entries) entry.id: entry,
      };
      final omniInstances = definitions
          .where(
            (value) => value.configuration.family == EngineFamily.llamaCppOmni,
          )
          .toList();
      String model(LaunchInstance value) =>
          _preparing ? '读取模型与引擎资源…' : assets[value.artifactId]?.name ?? '—';
      String engine(LaunchInstance value) => engines[value.engineId] == null
          ? '—'
          : engineDisplayName(engines[value.engineId]!);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          JevPageHeader(
            title: '实例',
            action: TextButton.icon(
              onPressed: _preparing ? null : () => _edit(),
              icon: const Icon(Icons.add),
              label: const Text('创建实例'),
            ),
          ),
          const Text('保存模型、引擎与参数的组合；同一组合可保存多份配置。保存不启动模型。'),
          if (_preparing) const LinearProgressIndicator(),
          if (preparations.isNotEmpty)
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 150),
              child: SingleChildScrollView(
                primary: false,
                child: Column(children: preparations),
              ),
            ),
          if (store.persistenceError case final error?)
            Text(
              error,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: Theme.of(context).colorScheme.error),
            ),
          if (_error != null)
            Text(
              _error!,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: Theme.of(context).colorScheme.error),
            ),
          if (_downloading != null) const Text('正在从 Hugging Face 下载兼容分词器…'),
          if (_repair case final repair?
              when store.find(repair.instance.id) == repair.instance)
            TextButton.icon(
              icon: const Icon(Icons.download_outlined),
              label: Text(
                '下载兼容分词器并重试「${repair.instance.name}」',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              onPressed:
                  _downloading != null ||
                      !store.catalog.runtimeEnabled ||
                      store.isStarting(repair.instance.id) ||
                      store
                          .runsFor(repair.instance.id)
                          .any((run) => run.hasLiveProcess)
                  ? null
                  : () => _operate(repair.instance.id, () async {
                      await store.start(repair.instance.id);
                    }, download: repair.tokenizer),
            ),
          if (_errorFile != null) ...[
            const Text('完整错误文件'),
            SelectableText(
              _errorFile!,
              key: const Key('instance-error-file'),
              maxLines: 1,
            ),
            TextButton.icon(
              icon: const Icon(Icons.folder_open),
              label: const Text('在 Finder 中显示'),
              onPressed: () async {
                try {
                  await const NativeBridge().revealInFinder(_errorFile!);
                } catch (error) {
                  if (mounted) setState(() => _error = 'Finder 打开失败：$error');
                }
              },
            ),
          ],
          if (omniInstances.isNotEmpty) ...[
            const SizedBox(height: 12),
            _omniEndpoints(store, omniInstances),
          ],
          const SizedBox(height: 12),
          Expanded(
            child: ManagementTable<LaunchInstance>(
              id: 'instances',
              items: definitions,
              rowKey: (value) => value.id,
              searchText: (value) =>
                  '${value.name} ${value.publicName} ${model(value)} ${engine(value)}',
              status: _stateLabel,
              emptyLabel: '关联模型和引擎后创建实例',
              columns: [
                ManagementColumn(
                  label: '实例名称',
                  minWidth: 180,
                  flex: 2,
                  compare: (a, b) => a.name.compareTo(b.name),
                  cell: (value) => Text(
                    value.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: _preparing || store.missingReason(value) == null
                          ? null
                          : Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
                ManagementColumn(
                  label: '模型名字',
                  minWidth: 180,
                  flex: 2,
                  compare: (a, b) => a.publicName.compareTo(b.publicName),
                  cell: (value) =>
                      SelectableText(value.publicName, maxLines: 2),
                ),
                ManagementColumn(
                  label: '对应模型',
                  minWidth: 200,
                  flex: 2,
                  compare: (a, b) => model(a).compareTo(model(b)),
                  cell: (value) => Tooltip(
                    message: model(value),
                    child: Text(
                      model(value),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                ManagementColumn(
                  label: '引擎',
                  minWidth: 180,
                  flex: 2,
                  compare: (a, b) => engine(a).compareTo(engine(b)),
                  cell: (value) => Tooltip(
                    message: engines[value.engineId] == null
                        ? '引擎缺失'
                        : engineSourceLabel(engines[value.engineId]!),
                    child: Text(
                      engine(value),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                ManagementColumn(
                  label: '上下文',
                  minWidth: 140,
                  flex: 0,
                  compare: (a, b) => (store.contextLengthFor(a.id) ?? -1)
                      .compareTo(store.contextLengthFor(b.id) ?? -1),
                  cell: (value) {
                    final applied = store.contextLengthFor(value.id);
                    final pending = store.catalog.contextLengthForConfiguration(
                      value.engineId,
                      value.configuration,
                    );
                    final label = '${applied ?? '—'}';
                    return Tooltip(
                      message: pending == null
                          ? '已生效上下文 $label；保存配置容量未确定，启动时由引擎核对。'
                          : '已生效上下文 $label；保存配置 $pending，修改后重启生效。',
                      child: Text(
                        label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  },
                ),
                ManagementColumn(
                  label: '并发',
                  minWidth: 90,
                  flex: 0,
                  compare: (a, b) =>
                      (_parallelism(a) ?? -1).compareTo(_parallelism(b) ?? -1),
                  cell: (value) => Tooltip(
                    message: '运行时显示已生效的并发；未运行时显示已保存设置。',
                    child: Text('${_parallelism(value) ?? '—'}'),
                  ),
                ),
                ManagementColumn(
                  label: '自启动',
                  minWidth: 100,
                  flex: 0,
                  compare: (a, b) =>
                      (widget.startupSet?.contains(a.id) == true ? 1 : 0)
                          .compareTo(
                            widget.startupSet?.contains(b.id) == true ? 1 : 0,
                          ),
                  cell: (value) => widget.startupSet == null
                      ? const Text('—')
                      : Checkbox(
                          key: ValueKey('instance-autostart:${value.id}'),
                          value: widget.startupSet!.contains(value.id),
                          onChanged: _preparing || _working.contains(value.id)
                              ? null
                              : (selected) => _operate(value.id, () async {
                                  if (selected == true) {
                                    await widget.startupSet!.add(value.id);
                                  } else {
                                    await widget.startupSet!.remove(value.id);
                                  }
                                }),
                        ),
                ),
                ManagementColumn(
                  label: '状态',
                  minWidth: 140,
                  flex: 0,
                  compare: (a, b) => _stateLabel(a).compareTo(_stateLabel(b)),
                  cell: (value) => Tooltip(
                    message:
                        store.startErrorFor(value.id) ?? _stateLabel(value),
                    child: Text(
                      _stateLabel(value),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                ManagementColumn(
                  label: '操作',
                  minWidth: 250,
                  flex: 0,
                  cell: _tableActions,
                ),
              ],
            ),
          ),
        ],
      );
    },
  );
}
