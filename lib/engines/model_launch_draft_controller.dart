import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'engine_catalog.dart';
import 'engine_launch_configuration.dart';
import 'engine_runtime.dart';
import 'generation_configuration.dart';
import 'llama_engine.dart';
import '../storage/local_model_package.dart';
import 'model_launch_test.dart';
import '../storage/model_library.dart';
import 'omlx_engine.dart';
import 'splash_engine.dart';
import 'splash_preparation.dart';

/// Holds launch-dialog draft state, engine switching, previewing, and submission.
class ModelLaunchDraftController extends ChangeNotifier {
  ModelLaunchDraftController({
    required this.catalog,
    required LocalModelPackage initialPackage,
    required LocalModelVariant initialVariant,
    this.initialEngineId,
    this.initialInstanceId,
    this.initialConfiguration,
    this.initialSplashAssemblyPath,
    this.modelChoices,
    this.onSaveInstance,
  }) : _package = initialPackage,
       _variant = initialVariant,
       _initialVariantId = initialVariant.id;

  final EngineCatalog catalog;
  final String? initialEngineId;
  final String? initialInstanceId;
  final EngineLaunchConfiguration? initialConfiguration;
  final String? initialSplashAssemblyPath;
  final List<LibraryArtifact>? modelChoices;
  final Future<void> Function(
    String name,
    String engineId,
    LibraryArtifact asset,
    EngineLaunchConfiguration configuration,
  )?
  onSaveInstance;

  LocalModelPackage _package;
  LocalModelVariant _variant;
  final String _initialVariantId;
  final _drafts =
      <
        String,
        ({EngineLaunchConfiguration configuration, bool legacyDrafter})
      >{};
  String? _engineId;
  String? _error;
  bool _working = false;
  bool _testing = false;
  bool _saving = false;
  bool _loading = true;
  EngineLaunchCommand? _preview;
  bool _previewBlocked = false;
  final _formValues = <String, String>{};
  Map<String, Object?> _generationValues = {};
  EngineLaunchConfiguration? _baseline;
  String _argumentText = '';
  DrafterConfiguration? _drafter;
  SplashVision _splashVision = (enabled: false, projector: null);
  final _visionDefaultsChecked = <String>{};
  int _visionDetectionGeneration = 0;
  bool _detectingVision = false;
  String? _visionDetectionError;
  bool _legacyDrafter = false;
  EngineLaunchConfiguration? _defaults;
  DecisionCancellation? _testCancellation;
  String? _result;
  int _previewGeneration = 0;
  bool _engineExplicitlySelected = false;
  bool _disposed = false;
  StreamSubscription<EngineCatalogState>? _catalogChanges;

  LocalModelPackage get package => _package;
  LocalModelVariant get variant => _variant;
  String? get engineId => _engineId;
  String? get error => _error;
  bool get working => _working;
  bool get testing => _testing;
  bool get saving => _saving;
  bool get loading => _loading;
  EngineLaunchCommand? get preview => _preview;
  bool get previewBlocked => _previewBlocked;
  Map<String, String> get formValues => _formValues;
  Map<String, Object?> get generationValues => _generationValues;
  EngineLaunchConfiguration? get baseline => _baseline;
  String get argumentText => _argumentText;
  DrafterConfiguration? get drafter => _drafter;
  SplashVision get splashVision => _splashVision;
  bool get detectingVision => _detectingVision;
  String? get visionDetectionError => _visionDetectionError;
  bool get legacyDrafter => _legacyDrafter;
  bool get canCancelTest => _testCancellation != null;
  String? get result => _result;

  LibraryArtifact? get configurationAsset => _variant.artifacts
      .where((asset) => ['GGUF', 'Safetensors'].contains(asset.format))
      .singleOrNull;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void start() {
    _catalogChanges = catalog.changes.listen((_) => _notify());
    unawaited(refresh());
  }

  ({EngineLaunchConfiguration? draft, String? generationError})
  evaluateDraft() {
    if (_defaults == null) return (draft: null, generationError: null);
    GenerationConfiguration generation;
    String? generationError;
    try {
      generation = GenerationConfiguration.fromJson(_generationValues);
      generation.nativeValues(splash: _defaults!.family == EngineFamily.splash);
    } on FormatException catch (error) {
      generationError = error.message;
      generation =
          _baseline?.generation ?? const GenerationConfiguration.empty();
    }
    return (
      draft: EngineLaunchConfiguration(
        family: _defaults!.family,
        formValues: _formValues,
        argumentText: _argumentText,
        drafter: _drafter,
        splashVision: _splashVision,
        generation: generation,
      ),
      generationError: generationError,
    );
  }

  EngineLaunchConfiguration? get _draft => evaluateDraft().draft;

  void _loadDraft(String? engineId) {
    _visionDetectionGeneration++;
    _detectingVision = false;
    _visionDetectionError = null;
    _formValues.clear();
    final asset = configurationAsset;
    _defaults = engineId == null ? null : catalog.launchDefaultsFor(engineId);
    if (_defaults == null || asset == null) return;
    final remembered = _drafts['$engineId/${asset.id}'];
    final saved =
        remembered?.configuration ??
        (initialEngineId == engineId && _initialVariantId == _variant.id
            ? initialConfiguration
            : null);
    final config =
        saved ??
        (onSaveInstance == null
            ? catalog.launchConfigurationFor(engineId!, asset.id)
            : _defaults!);
    _formValues.addAll(config.formValues);
    if (config.family == EngineFamily.splash &&
        saved == null &&
        onSaveInstance != null &&
        initialInstanceId == null &&
        usesSplashQ4hLauncherDefault(asset)) {
      _formValues.putIfAbsent('--kv-format', () => 'q4h');
    }
    _generationValues = Map<String, Object?>.from(config.generation.values);
    _baseline = config;
    _argumentText = config.argumentText;
    _drafter = config.drafter ?? config.legacyLlamaDrafter;
    _splashVision = config.splashVision;
    _legacyDrafter =
        remembered?.legacyDrafter == true ||
        (config.drafter == null && config.legacyLlamaDrafter != null);
    _result = null;
  }

  Future<void> refresh() async {
    try {
      if (onSaveInstance == null) await catalog.refresh();
      if (_disposed) return;
      final engineId = catalog
          .launchEngineFor(configurationAsset, engineId: initialEngineId)
          ?.id;
      _engineId = engineId;
      _loadDraft(engineId);
      if (engineId != null) await catalog.readParameters(engineId);
      final preview = await _previewFor(engineId);
      if (_disposed) return;
      _engineId = engineId;
      _preview = preview;
      _loading = false;
      _notify();
      unawaited(_detectVision(initialize: true));
    } catch (error) {
      if (_disposed) return;
      _error = error.toString();
      _previewBlocked = error is LaunchArgumentTextException;
      _loading = false;
      _notify();
    }
  }

  Future<EngineLaunchCommand?> _previewFor(String? engineId) async {
    if (engineId == null) return null;
    final entry = catalog.state.entries.singleWhere(
      (entry) => entry.id == engineId,
    );
    final assets = _variant.artifacts
        .where((asset) => ['GGUF', 'Safetensors'].contains(asset.format))
        .toList();
    if (assets.length != 1) return null;
    if (entry.family == EngineFamily.splash) {
      final runtime = catalog.runtimeFor(engineId) as SplashEngine;
      if (_drafter == null) {
        final migrated = await runtime.drafterConfigurationFor(
          assets.single.id,
          previous:
              initialEngineId == engineId &&
                  _initialVariantId == _variant.id &&
                  initialSplashAssemblyPath != null
              ? Directory(initialSplashAssemblyPath!)
              : null,
        );
        if (_disposed ||
            _engineId != engineId ||
            configurationAsset?.id != assets.single.id) {
          return null;
        }
        _drafter = migrated;
        _legacyDrafter = migrated.enabled;
      }
      return runtime.previewLaunch(assets.single.id, configuration: _draft);
    }
    if (entry.family == EngineFamily.omlx) {
      return (catalog.runtimeFor(engineId) as OmlxEngine).previewLaunch(
        _draft!,
        sourceBundle: Directory(entry.path!),
        recognition: catalog.parameterRecognitionFor(engineId),
      );
    }
    return catalog
        .providerFor(engineId)
        .previewLaunch(assets.single.id, configuration: _draft);
  }

  Future<void> selectEngine(
    String? engineId, {
    bool rememberCurrent = true,
    bool userSelected = false,
  }) async {
    if (userSelected) _engineExplicitlySelected = true;
    final (:draft, :generationError) = evaluateDraft();
    if (generationError != null) {
      _error = generationError;
      _notify();
      return;
    }
    if (rememberCurrent &&
        _engineId != null &&
        configurationAsset != null &&
        draft != null) {
      _drafts['$_engineId/${configurationAsset!.id}'] = (
        configuration: draft,
        legacyDrafter: _legacyDrafter,
      );
    }
    _engineId = engineId;
    _preview = null;
    _loading = true;
    _error = null;
    _previewBlocked = false;
    _notify();
    final generation = ++_previewGeneration;
    _loadDraft(engineId);
    try {
      if (engineId != null) await catalog.readParameters(engineId);
      final preview = await _previewFor(engineId);
      if (!_disposed && generation == _previewGeneration) {
        _preview = preview;
      }
    } catch (error) {
      if (!_disposed && generation == _previewGeneration) {
        _error = error.toString();
        _previewBlocked = error is LaunchArgumentTextException;
      }
    } finally {
      if (!_disposed && generation == _previewGeneration) {
        _loading = false;
        _notify();
        unawaited(_detectVision(initialize: true));
      }
    }
  }

  void changeSplashVision(SplashVision value) {
    _splashVision = value;
    _detectingVision = false;
    _visionDetectionError = null;
    _notify();
    unawaited(_detectVision());
  }

  Future<void> _detectVision({bool initialize = false}) async {
    final generation = ++_visionDetectionGeneration;
    final engineId = _engineId;
    final asset = configurationAsset;
    if (initialize && initialInstanceId != null) return;
    if (_defaults?.family != EngineFamily.splash ||
        engineId == null ||
        asset == null ||
        asset.kind == AssetKind.embedding) {
      return;
    }
    final useDefault =
        initialize &&
        onSaveInstance != null &&
        _visionDefaultsChecked.add('$engineId/${asset.id}') &&
        !_splashVision.enabled;
    if (!useDefault &&
        (!_splashVision.enabled ||
            _splashVision.projector != null ||
            asset.format != 'GGUF')) {
      return;
    }
    _detectingVision = true;
    _notify();
    try {
      final runtime = catalog.runtimeFor(engineId) as SplashEngine;
      final vision = useDefault
          ? await runtime.detectVision(asset)
          : (
              enabled: true,
              projector: await runtime.detectVisionProjector(asset),
            );
      if (_disposed || generation != _visionDetectionGeneration) return;
      _splashVision = vision;
      _notify();
    } catch (error) {
      if (_disposed || generation != _visionDetectionGeneration) return;
      if (useDefault) {
        _splashVision = (enabled: false, projector: null);
      } else {
        _visionDetectionError = error is StateError
            ? error.message.toString()
            : '无法自动识别视觉投影文件，请手动选择。';
      }
      _notify();
    } finally {
      if (!_disposed && generation == _visionDetectionGeneration) {
        _detectingVision = false;
        _notify();
      }
    }
  }

  Future<void> selectModel(String id) async {
    final (:draft, :generationError) = evaluateDraft();
    if (generationError != null) {
      _error = generationError;
      _notify();
      return;
    }
    final current = configurationAsset;
    if (_engineId != null && current != null && draft != null) {
      _drafts['$_engineId/${current.id}'] = (
        configuration: draft,
        legacyDrafter: _legacyDrafter,
      );
    }
    final asset = modelChoices!.singleWhere((a) => a.id == id);
    _variant = LocalModelVariant(
      id: asset.id,
      label: '${asset.format} · ${asset.quantization ?? ''}',
      artifacts: [asset],
    );
    _package = localModelPackageFromArtifact(
      asset,
      variant: _variant,
      fallbackDirectoryPath: _package.directoryPath,
    );
    _notify();
    final engine = catalog.launchEngineFor(
      asset,
      engineId: _engineExplicitlySelected ? _engineId : initialEngineId,
    );
    await selectEngine(engine?.id, rememberCurrent: false);
  }

  Future<void> checkDrafter() async {
    final engineId = _engineId;
    final asset = configurationAsset;
    final configuration = _draft;
    if (_working ||
        engineId == null ||
        asset == null ||
        configuration == null) {
      return;
    }
    _working = true;
    _error = null;
    _notify();
    try {
      if (_legacyDrafter) {
        throw StateError('旧草稿绑定待修复：请重新选择本地来源，或关闭草稿模型');
      }
      _testCancellation = DecisionCancellation();
      final runtime = catalog.runtimeFor(engineId);
      if (runtime is SplashEngine) {
        await runtime.prepareModelBinding(
          asset.id,
          configuration: configuration,
          cancellation: _testCancellation,
        );
      } else if (runtime is LlamaEngine) {
        await runtime.checkDrafterFiles(asset.id, configuration);
        if (_testCancellation!.isCancelled) throw StateError('草稿文件检查已取消');
      }
    } catch (error) {
      if (!_disposed) _error = error.toString();
    } finally {
      _testCancellation = null;
      if (!_disposed) {
        _working = false;
        _notify();
      }
    }
  }

  void setFormValues(Map<String, String> values) {
    _formValues
      ..clear()
      ..addAll(values);
    unawaited(updatePreview());
  }

  void markLegacyDrafterResolved() {
    _legacyDrafter = false;
  }

  void setGenerationValues(Map<String, Object?> values) {
    _generationValues = values;
    unawaited(updatePreview());
  }

  void setDrafter(DrafterConfiguration? value) {
    _drafter = value;
    unawaited(updatePreview());
  }

  void setArgumentText(String text) {
    _argumentText = text;
    unawaited(updatePreview());
  }

  Future<void> updatePreview() async {
    final generation = ++_previewGeneration;
    _notify();
    try {
      final preview = await _previewFor(_engineId);
      if (!_disposed && generation == _previewGeneration) {
        _preview = preview;
        _previewBlocked = false;
        _error = null;
        _notify();
      }
    } catch (error) {
      if (!_disposed && generation == _previewGeneration) {
        _preview = null;
        _error = error.toString();
        _previewBlocked = error is LaunchArgumentTextException;
        _notify();
      }
    }
  }

  void cancelTest() {
    _testCancellation?.cancel();
  }

  /// Returns `true` when submission completed and the dialog should close.
  Future<bool> submit({
    required bool test,
    required String instanceName,
  }) async {
    final id = _engineId;
    final asset = configurationAsset;
    final (:draft, :generationError) = evaluateDraft();
    if (_working ||
        _loading ||
        _detectingVision ||
        id == null ||
        asset == null ||
        draft == null ||
        generationError != null) {
      return false;
    }
    _working = true;
    _testing = test;
    _saving = !test;
    _error = null;
    _result = null;
    _notify();
    try {
      if (_legacyDrafter) {
        throw StateError('旧草稿绑定待修复：请重新选择本地来源，或关闭草稿模型');
      }
      if (draft.drafter != null) {
        DrafterConfiguration.fromJson(draft.drafter!.toJson());
      }
      if (draft.splashVision.enabled || draft.splashVision.projector != null) {
        EngineLaunchConfiguration.fromJson(draft.toJson());
      }
      if (test) draft.validateArgumentText();
      if (test) {
        _testCancellation = DecisionCancellation();
        final result = await testModelLaunch(
          catalog: catalog,
          engineId: id,
          artifact: asset,
          configuration: draft,
          cancellation: _testCancellation!,
        );
        if (!_disposed) _result = result;
        return false;
      } else if (onSaveInstance != null) {
        await onSaveInstance!(instanceName, id, asset, draft);
        return true;
      } else {
        if (draft.drafter == null &&
            draft.generation.values.isEmpty &&
            draft.loadingIdentity == _defaults!.loadingIdentity) {
          await catalog.setModelLaunchMode(
            id,
            asset.id,
            independent: false,
            preferEngine: true,
          );
        } else {
          await catalog.saveModelLaunchOverrides(
            id,
            asset.id,
            draft,
            preferEngine: true,
          );
        }
        return true;
      }
    } catch (error) {
      if (!_disposed) {
        _error = error is StateError ? error.message : error.toString();
      }
      return false;
    } finally {
      _testCancellation = null;
      if (!_disposed) {
        _working = false;
        _testing = false;
        _saving = false;
        _notify();
      }
    }
  }

  DrafterCheck? drafterCheckFor(
    String? engineId,
    String assetId,
    EngineLaunchConfiguration draft,
  ) {
    if (engineId == null) return null;
    final runtime = catalog.runtimeFor(engineId);
    if (runtime is SplashEngine) return runtime.drafterCheckFor(assetId, draft);
    if (runtime is LlamaEngine) return runtime.drafterCheckFor(assetId, draft);
    return null;
  }

  String? actualVisionFor(String? instanceId) {
    if (instanceId == null) return null;
    final activeRuntime = catalog.runningOwnerFor(instanceId);
    return activeRuntime is SplashEngine
        ? activeRuntime.actualVisionFor(instanceId)
        : null;
  }

  DrafterCheck? actualDrafterFor(String? instanceId) {
    if (instanceId == null) return null;
    final activeRuntime = catalog.runningOwnerFor(instanceId);
    if (activeRuntime is SplashEngine) {
      return activeRuntime.actualDrafterFor(instanceId);
    }
    if (activeRuntime is LlamaEngine) {
      return activeRuntime.actualDrafterFor(instanceId);
    }
    return null;
  }

  String? actualCompactFor(String? instanceId) {
    if (instanceId == null) return null;
    final activeRuntime = catalog.runningOwnerFor(instanceId);
    return activeRuntime is SplashEngine
        ? activeRuntime.actualCompactFor(instanceId)
        : null;
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_catalogChanges?.cancel());
    _testCancellation?.cancel();
    super.dispose();
  }
}
