import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../storage/atomic_json_file.dart';
import 'llama_engine.dart';
import 'engine_source_build.dart';
import 'engine_runtime.dart';
import 'engine_logs.dart';
import 'engine_launch_configuration.dart';
import 'engine_parameter_recognition.dart';
import '../storage/model_library.dart';
import 'omlx_engine.dart';
import 'omni_engine.dart';
import 'omni_encoders.dart';
import 'omni_engine_models.dart';
import '../storage/model_use_registry.dart';
import 'splash_engine.dart';
import 'managed_engine_release.dart';
import 'runtime_release_installation.dart';

enum EngineSource { managed, linked }

typedef ManagedEngineUpdate = ({String version, bool updated});
typedef _ManagedVersion = ({String tag, String sha256, bool installed});

class ManagedEngineUpdateCandidate {
  const ManagedEngineUpdateCandidate._(this._id, this._release, this._baseline);

  final String _id;
  final ManagedEngineRelease _release;
  final _ManagedVersion _baseline;

  String get version => _release.artifactTag ?? _release.version;
}

class ModelLaunchOverrides {
  const ModelLaunchOverrides({this.enabled = false, this.configuration});
  final bool enabled;
  final EngineLaunchConfiguration? configuration;

  factory ModelLaunchOverrides.fromJson(Object? value) {
    if (value is! Map ||
        value['enabled'] is! bool ||
        !value.containsKey('configuration')) {
      throw const FormatException('模型启动配置无效');
    }
    final configuration = value['configuration'] == null
        ? null
        : EngineLaunchConfiguration.fromJson(value['configuration']);
    if (value['enabled'] == true && configuration == null) {
      throw const FormatException('模型独立启动配置缺失');
    }
    return ModelLaunchOverrides(
      enabled: value['enabled'] as bool,
      configuration: configuration,
    );
  }

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'configuration': configuration?.toJson(),
  };
}

class EngineRegistration {
  const EngineRegistration({
    required this.id,
    required this.name,
    required this.source,
    required this.status,
    this.family = EngineFamily.llamaCpp,
    this.version,
    this.path,
    this.sha256,
    this.archiveSha256,
    this.binarySha256,
    this.release,
    this.binaryVersion,
    this.omlxReceipt,
    this.sourceBuild,
    this.splashInstallation,
    this.error,
  });
  final String id;
  final String name;
  final EngineSource source;
  final EngineFamily family;
  final LlamaInstallationStatus status;
  final String? version;
  final String? path;

  /// Legacy digest: managed archive or linked executable. Prefer typed fields.
  final String? sha256;
  final String? archiveSha256;
  final String? binarySha256;
  final LlamaRelease? release;
  final LlamaBinaryVersion? binaryVersion;
  final OmlxReceipt? omlxReceipt;
  final Map<String, Object?>? sourceBuild;
  bool get isOfficialLlamaMainline {
    final source = sourceBuild?['source'];
    final ref = sourceBuild?['requested_ref'];
    if (source is! String ||
        ![
          null,
          'master',
          'refs/heads/master',
          'origin/master',
          'refs/remotes/origin/master',
          'HEAD',
          'origin/HEAD',
        ].contains(ref)) {
      return false;
    }
    return RegExp(
      r'^(?:https://github\.com/|git@github\.com:)ggml-org/llama\.cpp(?:\.git)?/?$',
      caseSensitive: false,
    ).hasMatch(source);
  }

  bool get isOfficialOmniMainline {
    final source = sourceBuild?['source'];
    final ref = sourceBuild?['requested_ref'];
    if (source is! String ||
        ![
          null,
          'main',
          'refs/heads/main',
          'origin/main',
          'refs/remotes/origin/main',
          'HEAD',
          'origin/HEAD',
        ].contains(ref)) {
      return false;
    }
    return RegExp(
      r'^(?:https://github\.com/|git@github\.com:)OpenBMB/llama\.cpp-omni(?:\.git)?/?$',
      caseSensitive: false,
    ).hasMatch(source);
  }

  final SplashInstallation? splashInstallation;
  String get installationId => id;
  final String? error;
}

class EngineCatalogState {
  const EngineCatalogState({
    this.entries = const [],
    this.busy = false,
    this.runtimeEnabled = true,
    this.runtimeTransition = false,
    this.runtimeError,
    this.error,
  });
  final List<EngineRegistration> entries;
  final bool busy;
  final bool runtimeEnabled;
  final bool runtimeTransition;
  final String? runtimeError;
  final String? error;

  List<EngineRegistration> get managementEntries => [
    for (final entry in entries)
      if (entry.status != LlamaInstallationStatus.absent ||
          entry.id != EngineCatalog.embeddingId)
        entry,
  ];
}

class EngineRun {
  const EngineRun(this.engine, this.instance);
  final EngineRegistration engine;
  final RuntimeInstance instance;
}

class EngineRemovalPlan {
  EngineRemovalPlan._(
    this._owner, {
    required this.entry,
    required List<String> paths,
    required this.sizeBytes,
    this._managed,
    this._omlx,
    this._linkedDigest,
  }) : paths = List.unmodifiable(paths);
  final Object _owner;
  final EngineRegistration entry;
  final List<String> paths;
  final int sizeBytes;
  final LlamaRemovalPlan? _managed;
  final OmlxRemovalPlan? _omlx;
  final String? _linkedDigest;
}

class _LinkedOmlx {
  const _LinkedOmlx(this.path, this.receipt, {this.error});
  final String path;
  final OmlxReceipt receipt;
  final String? error;
}

class EngineCatalog {
  EngineCatalog({
    required this.library,
    required this.officialEngine,
    this.logFiles,
    this.standardEngine,
    this.embeddingEngine,
    this.omlxEngine,
    this.releaseClient,
    this.sourceBuilder,
    this.splashIO,
    required this.useRegistry,
    required this.registryFile,
    EngineProcessIO? io,
    bool runtimeEnabled = true,
    this.onRuntimeOpened,
  }) : io = io ?? NativeEngineProcessIO(),
       _runtimeEnabled = runtimeEnabled {
    for (final source in runtimes.whereType<EngineLogSource>()) {
      source.engineLogs.files = logFiles;
    }
    if (!runtimeEnabled) {
      for (final runtime in runtimes) {
        _holdRuntime(runtime);
      }
    }
    for (final entry in _managed.entries) {
      entry.value.readLaunchConfigurationFrom(
        (artifactId) => launchConfigurationFor(entry.key, artifactId),
      );
      _subscriptions.add(entry.value.changes.listen((_) => _publish()));
    }
    _omlxSubscription = omlxEngine?.changes.listen((_) => _publish());
    _omlxTicks = omlxEngine?.downloadTicks.listen((_) => _publishDownload());
    _sourceSubscription = sourceBuilder?.changes.listen((progress) {
      if (_sourceOperation == null) return;
      _sourceProgress = progress.phase == EngineSourceBuildPhase.complete
          ? const EngineSourceBuildProgress(
              EngineSourceBuildPhase.inspecting,
              '登记编译结果…',
            )
          : progress;
      _publish();
    });
  }
  static const omlxId = 'official-omlx-v0.7.0';
  // Keep the stable ID used by saved instance configurations.
  static const officialId = 'official-llama-b11381';
  static final officialSourceRequest = EngineSourceBuildRequest(
    source: 'https://github.com/ggml-org/llama.cpp',
    name: 'llama.cpp · 官方主线',
    ref: 'master',
    cmakePath: 'cmake',
    supportsSystemone: true,
  );
  static final omniSourceRequest = EngineSourceBuildRequest(
    source: 'https://github.com/OpenBMB/llama.cpp-omni',
    name: 'llama.cpp-omni · 官方主线',
    ref: 'main',
    cmakePath: 'cmake',
    supportsSystemone: false,
    target: OmniDefaults.binaryName,
    family: EngineFamily.llamaCppOmni,
  );
  static const standardId = 'official-llama-v0.5.0';
  static const embeddingId = 'official-llama-b11457';
  Map<String, LlamaEngine> get _managed => {
    officialId: officialEngine,
    standardId: ?standardEngine,
    embeddingId: ?embeddingEngine,
  };
  Iterable<LlamaEngine> get _providers => [
    ..._managed.values,
    ..._linked.values,
  ];
  final ModelLibrary library;
  final LlamaEngine officialEngine;
  final EngineLogFiles? logFiles;
  final LlamaEngine? standardEngine;
  final LlamaEngine? embeddingEngine;
  final OmlxEngine? omlxEngine;
  final ManagedEngineReleaseClient? releaseClient;
  final _managedReleases = <String, ManagedEngineRelease>{};
  final _runtimeReleaseProgress = <String, EngineInstallProgress>{};
  final _runtimeReleaseCancellations = <String, DecisionCancellation>{};
  bool canUpdateManaged(String id) =>
      releaseClient != null &&
      (id == officialId ||
          id == omlxId && omlxEngine != null ||
          RuntimeReleaseChannel.forId(id) != null);
  bool managedOperationActive(String id) => _installations.containsKey(id);
  String canonicalManagedId(String id) =>
      [standardId, embeddingId].contains(id) && !_managed.containsKey(id)
      ? officialId
      : id;
  final EngineSourceBuilder? sourceBuilder;
  late final omniEncoders = {
    for (final kind in OmniEncoder.values)
      kind: OmniEncoderDownload(
        Directory('${registryFile.parent.path}/omni-encoders/5_5'),
        kind,
        _publishDownload,
      ),
  };
  Iterable<EngineRuntime> get runtimes => {
    ..._providers,
    ..._omni.values,
    ..._splash.values,
    ?omlxEngine,
  };
  final SplashProcessIO? splashIO;
  final _splash = <String, SplashEngine>{};
  final _splashSubscriptionsById =
      <String, StreamSubscription<SplashEngineState>>{};
  final _splashAdmissions = <SplashEngine, void Function()>{};
  StreamSubscription<OmlxState>? _omlxSubscription;
  StreamSubscription<void>? _omlxTicks;
  final _downloadChanges = StreamController<void>.broadcast();
  Stream<void> get downloadChanges => _downloadChanges.stream;
  final _linkedOmlx = <String, _LinkedOmlx>{};
  final ModelUseRegistry useRegistry;
  final File registryFile;
  final EngineProcessIO io;
  final _changes = StreamController<EngineCatalogState>.broadcast();
  final _linked = <String, LlamaEngine>{};
  final _omni = <String, OmniEngine>{};
  final _omniSubscriptions = <String, StreamSubscription<OmniEngineState>>{};
  final _names = <String, String>{};
  final _sourceBuilds = <String, Map<String, Object?>>{};
  final _preferredModelEngines = <String, String>{};
  String? preferredEngineFor(String artifactId) =>
      _preferredModelEngines[artifactId];

  EngineRegistration? launchEngineFor(
    LibraryArtifact? asset, {
    String? engineId,
  }) {
    final installed = state.entries.where(
      (entry) => entry.status == LlamaInstallationStatus.installed,
    );
    final preferred =
        engineId ?? (asset == null ? null : preferredEngineFor(asset.id));
    if (preferred != null) {
      final id = canonicalManagedId(preferred);
      return installed
          .where(
            (entry) =>
                entry.id == id &&
                ((entry.family != EngineFamily.ghostAneEmbed &&
                        entry.family != EngineFamily.llamaCppOmni) ||
                    asset == null ||
                    supportsModel(entry.family, asset)),
          )
          .firstOrNull;
    }
    final compatible = installed.where(
      (entry) =>
          entry.family != EngineFamily.llamaCppOmni &&
          (asset == null || supportsModel(entry.family, asset)),
    );
    if (asset?.kind == AssetKind.embedding) {
      final native = compatible
          .where((entry) => entry.family == EngineFamily.ghostAneEmbed)
          .firstOrNull;
      if (native != null && asset?.format == 'Safetensors') return native;
    }
    if (asset?.format == 'GGUF') {
      final release = compatible
          .where((entry) => entry.id == officialId)
          .firstOrNull;
      if (release != null) return release;
      final source = compatible
          .where((entry) => entry.isOfficialLlamaMainline)
          .lastOrNull;
      if (source != null) return source;
    }
    return compatible.firstOrNull;
  }

  static bool supportsModel(EngineFamily family, LibraryArtifact asset) =>
      switch (family) {
        EngineFamily.llamaCpp => asset.format == 'GGUF',
        EngineFamily.llamaCppOmni => asset.format == 'GGUF',
        EngineFamily.splash => ['GGUF', 'Safetensors'].contains(asset.format),
        EngineFamily.omlx => asset.format == 'Safetensors',
        EngineFamily.ghostAneEmbed => LlamaEngine.supportsGhostAneModel(asset),
      };

  final _launchDefaults = <String, EngineLaunchConfiguration>{};
  final _modelLaunchOverrides = <String, Map<String, ModelLaunchOverrides>>{};
  final _configurationVersions = <String, String?>{};
  final _subscriptions = <StreamSubscription<LlamaEngineState>>[];
  final _linkedSubscriptions = <String, StreamSubscription<LlamaEngineState>>{};
  Future<void> _operations = Future.value();
  final Future<void> Function()? onRuntimeOpened;
  bool _runtimeEnabled;
  int get runtimeGeneration => _runtimeIntent;
  bool get runtimeEnabled => _runtimeEnabled && !_shuttingDown;
  int _runtimeIntent = 0;
  Future<void>? _runtimeStopping;
  Future<void>? _runtimeOpening;
  String? _runtimeError;
  final _runtimeAdmissions = Map<EngineRuntime, void Function()>.identity();

  void requireRuntimeEnabled() {
    if (!runtimeEnabled) throw StateError('引擎总开关已关闭');
  }

  void _holdRuntime(EngineRuntime runtime) {
    _runtimeAdmissions.putIfAbsent(runtime, runtime.holdStartAdmission);
  }

  /// Runtime admission is independent of installation/configuration management.
  /// Off seals immediately; opening waits for the previous generation to drain.
  Future<void> setRuntimeEnabled(bool enabled) {
    if (_shuttingDown) return Future.error(StateError('引擎管理已退出'));
    if (enabled) {
      if (_runtimeEnabled &&
          (_runtimeError == null || !_runtimeError!.startsWith('自启动准备失败'))) {
        return Future.value();
      }
      if (_runtimeOpening != null) return _runtimeOpening!;
      final intent = ++_runtimeIntent;
      final operation = () async {
        await _runtimeStopping;
        if (intent != _runtimeIntent || _shuttingDown) return;
        if (_runtimeError != null && !_runtimeError!.startsWith('自启动准备失败')) {
          throw StateError(_runtimeError!);
        }
        _runtimeError = null;
        for (final release in _runtimeAdmissions.values) {
          release();
        }
        _runtimeAdmissions.clear();
        _runtimeEnabled = true;
        _publish();
        try {
          await onRuntimeOpened?.call();
        } catch (error) {
          if (intent == _runtimeIntent && !_shuttingDown) {
            _runtimeError = '自启动准备失败：$error';
            _publish();
          }
          rethrow;
        }
      }();
      late final Future<void> opening;
      opening = operation.whenComplete(() {
        if (identical(_runtimeOpening, opening)) _runtimeOpening = null;
        _publish();
      });
      _runtimeOpening = opening;
      _publish();
      return opening;
    }
    ++_runtimeIntent;
    // A later open must not reuse an earlier, now superseded open operation.
    _runtimeOpening = null;
    _runtimeEnabled = false;
    for (final runtime in runtimes) {
      _holdRuntime(runtime);
    }
    _publish();
    if (_runtimeStopping != null) return _runtimeStopping!;
    _runtimeError = null;
    // Do not cancel unrelated downloads, builds or catalog edits. All providers,
    // including registrations arriving later, remain held until explicit on.
    final work = runtimes
        .where(
          (runtime) => switch (runtime) {
            LlamaEngine engine => engine.hasLiveInstances,
            OmniEngine engine => engine.hasLiveInstances,
            SplashEngine engine => engine.hasLiveInstances,
            OmlxEngine engine => engine.hasLiveInstances,
            _ => runtime.runtimeInstances.any((run) => run.hasLiveProcess),
          },
        )
        .toList();
    final operation = Future.wait(work.map((runtime) => runtime.stopManaged()))
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            _runtimeError = '引擎停止未完成：$error';
            Error.throwWithStackTrace(error, stack);
          },
        );
    late final Future<void> stopping;
    stopping = operation.whenComplete(() {
      if (identical(_runtimeStopping, stopping)) _runtimeStopping = null;
      _publish();
    });
    _runtimeStopping = stopping;
    _publish();
    return stopping;
  }

  bool _loaded = false;
  bool _shuttingDown = false;
  Future<void>? _shutdown;
  bool _recycling = false;
  Future<void>? _recycle;
  final _admissionReleases = <EngineRuntime, void Function()>{};
  bool _busy = false;
  String? _error;
  final _installations = <String, Future<ManagedEngineUpdate?>>{};
  StreamSubscription<EngineSourceBuildProgress>? _sourceSubscription;
  Future<EngineRegistration>? _sourceOperation;
  EngineSourceBuildRequest? _sourceRequest;
  EngineSourceBuildProgress? _sourceProgress;
  DecisionCancellation? _sourceCancellation;
  String? _sourceLogPath;
  EngineSourceBuildRequest? get sourceBuildRequest => _sourceRequest;
  EngineSourceBuildProgress? get sourceBuildProgress => _sourceProgress;
  String? get sourceBuildLogPath => _sourceLogPath;
  bool get sourceBuildActive => _sourceOperation != null;
  void cancelSourceBuild() => _sourceCancellation?.cancel();

  Map<String, EngineInstallProgress> get installationTasks => {
    ..._runtimeReleaseProgress,
    if (omlxEngine?.installationProgress != null)
      omlxId: omlxEngine!.installationProgress!,
    for (final entry in _managed.entries)
      if (entry.value.installationProgress != null)
        entry.key: entry.value.installationProgress!,
  };
  void cancelInstallation(String id) {
    _runtimeReleaseCancellations[id]?.cancel();
    if (id == omlxId) {
      omlxEngine?.cancelInstallation();
    } else {
      _managed[id]?.cancelInstallation();
    }
  }

  Stream<EngineCatalogState> get changes => _changes.stream;
  EngineCatalogState get state => EngineCatalogState(
    busy: _busy,
    runtimeEnabled: runtimeEnabled,
    runtimeTransition: _runtimeStopping != null || _runtimeOpening != null,
    runtimeError: _runtimeError,
    error: _error,
    entries: List.unmodifiable([
      if (omlxEngine != null)
        EngineRegistration(
          id: omlxId,
          name: 'oMLX · ${omlxEngine!.release.version}',
          source: EngineSource.managed,
          family: EngineFamily.omlx,
          status: switch (omlxEngine!.state.status) {
            OmlxInstallationStatus.notInstalled =>
              LlamaInstallationStatus.absent,
            OmlxInstallationStatus.installing =>
              LlamaInstallationStatus.installing,
            OmlxInstallationStatus.installed =>
              LlamaInstallationStatus.installed,
            OmlxInstallationStatus.failed => LlamaInstallationStatus.failed,
          },
          path: omlxEngine!.bundle.path,
          version: omlxEngine!.state.status == OmlxInstallationStatus.installed
              ? omlxEngine!.state.receipt?.releaseLabel
              : null,
          omlxReceipt: omlxEngine!.state.receipt,
          archiveSha256: omlxEngine!.state.receipt?.dmgSha256,
          error: omlxEngine!.state.error,
        ),
      for (final row in _linkedOmlx.entries)
        EngineRegistration(
          id: row.key,
          name: _linkedOmlxDisplayName(row.value.receipt),
          source: EngineSource.linked,
          family: EngineFamily.omlx,
          status: row.value.error == null
              ? LlamaInstallationStatus.installed
              : LlamaInstallationStatus.failed,
          path: row.value.path,
          version: row.value.error == null
              ? row.value.receipt.releaseLabel
              : null,
          omlxReceipt: row.value.receipt,
          error: row.value.error,
        ),
      for (final entry in _managed.entries)
        EngineRegistration(
          id: entry.key,
          name:
              'llama.cpp · ${entry.value.release.artifactTag ?? entry.value.release.tag}',
          source: EngineSource.managed,
          status: entry.value.state.installation,
          version: entry.value.observedVersion,
          path: entry.value.executablePath,
          sha256: entry.value.release.sha256,
          archiveSha256: entry.value.release.sha256,
          binarySha256: entry.value.binarySha256,
          release: entry.value.release,
          binaryVersion: entry.value.binaryVersion,
          error: entry.value.state.error,
        ),
      if (releaseClient != null)
        for (final channel in RuntimeReleaseChannel.values)
          if (!_linked.containsKey(channel.id) &&
              !_splash.containsKey(channel.id))
            EngineRegistration(
              id: channel.id,
              name: channel.label,
              source: EngineSource.managed,
              family: channel.family,
              status: _registrationStatus(
                channel.id,
                LlamaInstallationStatus.absent,
              ),
            ),
      for (final entry in _linked.entries)
        EngineRegistration(
          id: entry.key,
          name: _names[entry.key]!,
          family: entry.value.family,
          source: _registrationSource(entry.key),
          status: _registrationStatus(
            entry.key,
            entry.value.state.installation,
          ),
          version:
              _managedReleases[entry.key]?.tag ?? entry.value.observedVersion,
          path: entry.value.linkedInstallation!.path,
          sha256: entry.value.linkedInstallation!.sha256,
          binarySha256: entry.value.binarySha256,
          binaryVersion: entry.value.binaryVersion,
          sourceBuild: _sourceBuilds[entry.key],
          error: entry.value.state.error,
        ),
      for (final entry in _omni.entries)
        EngineRegistration(
          id: entry.key,
          name: _names[entry.key]!,
          family: EngineFamily.llamaCppOmni,
          source: _registrationSource(entry.key),
          status: _registrationStatus(
            entry.key,
            entry.value.state.installation,
          ),
          version: entry.value.observedVersion,
          path: entry.value.linkedInstallation.path,
          sha256: entry.value.binarySha256,
          binarySha256: entry.value.binarySha256,
          sourceBuild: _sourceBuilds[entry.key],
          error: entry.value.state.error,
        ),
      for (final entry in _splash.entries)
        EngineRegistration(
          id: entry.key,
          name: RuntimeReleaseChannel.forId(entry.key)?.label ?? 'Splash',
          family: EngineFamily.splash,
          source: _registrationSource(entry.key),
          status: _registrationStatus(
            entry.key,
            entry.value.state.installation,
          ),
          path: entry.value.installation.root.path,
          version:
              _managedReleases[entry.key]?.tag ??
              entry.value.installation.observedVersion,
          splashInstallation: entry.value.installation,
          error: entry.value.state.error,
        ),
    ]),
  );
  EngineSource _registrationSource(String id) =>
      RuntimeReleaseChannel.forId(id) == null
      ? EngineSource.linked
      : EngineSource.managed;

  LlamaInstallationStatus _registrationStatus(
    String id,
    LlamaInstallationStatus fallback,
  ) => _runtimeReleaseProgress[id]?.active == true
      ? LlamaInstallationStatus.installing
      : fallback;

  Directory _runtimeReleaseRoot(RuntimeReleaseChannel channel) =>
      Directory('${registryFile.parent.path}/engines/github/${channel.id}');

  bool _validRuntimePath(
    RuntimeReleaseChannel channel,
    ManagedEngineRelease release,
    String path,
  ) {
    final prefix = '${_runtimeReleaseRoot(channel).path}/${release.tag}-';
    if (!path.startsWith(prefix)) return false;
    final suffix = path.substring(prefix.length);
    return (channel.family == EngineFamily.splash
            ? RegExp(r'^[a-zA-Z0-9]+/runtime$')
            : RegExp(r'^[a-zA-Z0-9]+/runtime/ghost-ane-embed$'))
        .hasMatch(suffix);
  }

  Future<T> _serial<T>(Future<T> Function() work) {
    if (_shuttingDown) return Future.error(StateError('引擎管理器正在退出'));
    if (_recycling) {
      return Future.error(const LlamaEngineException('引擎管理器正在回收'));
    }
    final result = _operations.then((_) async {
      if (_shuttingDown) throw StateError('引擎管理器正在退出');
      _busy = true;
      _error = null;
      _publish();
      try {
        return await work();
      } catch (error) {
        _error = error.toString();
        rethrow;
      } finally {
        _busy = false;
        _publish();
      }
    });
    _operations = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> refresh() => _serial(() async {
    await _load();
    final beforeLinked = jsonEncode([
      for (final provider in _linked.values)
        {
          'path': provider.linkedInstallation!.path,
          'version': provider.linkedInstallation!.version,
          'fingerprints': provider.linkedInstallation!.fingerprints,
        },
    ]);
    for (final provider in _providers) {
      if (provider.state.installation != LlamaInstallationStatus.installing) {
        await provider.refreshInstallation();
      }
    }
    for (final provider in _omni.values) {
      if (provider.state.installation != LlamaInstallationStatus.installing) {
        await provider.refreshInstallation();
      }
    }
    final afterLinked = jsonEncode([
      for (final provider in _linked.values)
        {
          'path': provider.linkedInstallation!.path,
          'version': provider.linkedInstallation!.version,
          'fingerprints': provider.linkedInstallation!.fingerprints,
        },
    ]);
    if (beforeLinked != afterLinked) await _save();
    final beforeSplash = jsonEncode([
      for (final entry in _splash.entries)
        {
          'id': entry.key,
          'installation': entry.value.installation.toJson(),
          'bindings': [
            for (final binding in entry.value.bindings) binding.toJson(),
          ],
        },
    ]);
    final beforeOmlx = jsonEncode([
      for (final row in _linkedOmlx.entries)
        {
          'id': row.key,
          'path': row.value.path,
          'receipt': row.value.receipt.toJson(),
        },
    ]);
    for (final provider in _splash.values) {
      await provider.refreshInstallation();
    }
    if (omlxEngine?.state.status != OmlxInstallationStatus.installing) {
      await omlxEngine?.refreshInstallation();
    }
    for (final row in _linkedOmlx.entries.toList()) {
      try {
        final receipt = await omlxEngine!.inspectLinked(
          Directory(row.value.path),
          previousReceipt: row.value.receipt,
        );
        _linkedOmlx[row.key] = _LinkedOmlx(row.value.path, receipt);
      } catch (_) {
        _linkedOmlx[row.key] = _LinkedOmlx(
          row.value.path,
          row.value.receipt,
          error: 'oMLX 关联 app 重新验证失败',
        );
      }
    }
    final afterSplash = jsonEncode([
      for (final entry in _splash.entries)
        {
          'id': entry.key,
          'installation': entry.value.installation.toJson(),
          'bindings': [
            for (final binding in entry.value.bindings) binding.toJson(),
          ],
        },
    ]);
    final afterOmlx = jsonEncode([
      for (final row in _linkedOmlx.entries)
        {
          'id': row.key,
          'path': row.value.path,
          'receipt': row.value.receipt.toJson(),
        },
    ]);
    if (beforeSplash != afterSplash || beforeOmlx != afterOmlx) {
      await _save();
    }
  });
  Future<void> _load() async {
    if (_loaded) return;
    if (await registryFile.exists()) {
      Object? value;
      try {
        value = jsonDecode(await registryFile.readAsString());
      } catch (_) {
        // FormatException embeds raw persisted input; never send it to the UI.
        throw const LlamaEngineException('引擎登记文件无效');
      }
      if (value is! Map ||
          ![1, 2, 3, 4, 5].contains(value['schema']) ||
          value['linked'] is! List) {
        throw const LlamaEngineException('引擎登记文件无效');
      }
      final preferred = value['preferredModelEngines'] ?? <String, String>{};
      if (preferred is! Map ||
          preferred.entries.any(
            (e) => e.key is! String || e.value is! String,
          )) {
        throw const LlamaEngineException('模型引擎选择登记无效');
      }
      // Parse completely before mutating ownership; malformed mixed-family rows
      // must leave both the existing schema-1 file and catalog unchanged.
      final cppRows = <String, (String, LinkedLlamaInstallation)>{};
      final omniRows = <String, (String, LinkedLlamaInstallation)>{};
      final nativeRows = <String, _LinkedOmlx>{};
      final splashRows =
          <String, (SplashInstallation, List<SplashModelBinding>)>{};
      final sourceRows = <String, Map<String, Object?>>{};
      final managedReleases = <String, ManagedEngineRelease>{};
      final savedReleases = value['managedReleases'];
      if (savedReleases != null) {
        if (savedReleases is! Map<String, Object?>) {
          throw const LlamaEngineException('主线引擎发行记录无效');
        }
        for (final entry in savedReleases.entries) {
          final release = ManagedEngineRelease.fromJson(entry.value);
          if (!(entry.key == officialId &&
                  release.family == EngineFamily.llamaCpp ||
              entry.key == omlxId && release.family == EngineFamily.omlx ||
              RuntimeReleaseChannel.forId(entry.key)?.accepts(release) ==
                  true)) {
            throw const LlamaEngineException('主线引擎发行与来源不符');
          }
          managedReleases[entry.key] = release;
        }
      }
      final launchDefaults = <String, EngineLaunchConfiguration>{};
      if ([3, 4, 5].contains(value['schema'])) {
        final configurations = value['launchDefaults'];
        if (configurations is! Map) {
          throw const LlamaEngineException('引擎启动配置登记无效');
        }
        for (final entry in configurations.entries) {
          if (entry.key is! String || (entry.key as String).isEmpty) {
            throw const LlamaEngineException('引擎启动配置登记无效');
          }
          try {
            launchDefaults[entry.key as String] =
                EngineLaunchConfiguration.fromJson(entry.value);
          } on FormatException {
            throw const LlamaEngineException('引擎启动配置登记无效');
          }
        }
      }
      final modelOverrides = <String, Map<String, ModelLaunchOverrides>>{};
      if ([4, 5].contains(value['schema'])) {
        final rows = value['modelLaunchOverrides'];
        if (rows is! Map) {
          throw const LlamaEngineException('模型启动配置登记无效');
        }
        for (final engine in rows.entries) {
          if (engine.key is! String ||
              (engine.key as String).isEmpty ||
              engine.value is! Map) {
            throw const LlamaEngineException('模型启动配置登记无效');
          }
          final selections = <String, ModelLaunchOverrides>{};
          for (final artifact in (engine.value as Map).entries) {
            if (artifact.key is! String || (artifact.key as String).isEmpty) {
              throw const LlamaEngineException('模型启动配置登记无效');
            }
            try {
              selections[artifact.key as String] =
                  ModelLaunchOverrides.fromJson(artifact.value);
            } on FormatException {
              throw const LlamaEngineException('模型启动配置登记无效');
            }
          }
          modelOverrides[engine.key as String] = Map.unmodifiable(selections);
        }
      }
      final ids = <String>{officialId, standardId, embeddingId, omlxId};
      final configurationVersions = <String, String?>{};
      final versions = value['configurationVersions'];
      if (versions != null) {
        if (versions is! Map) {
          throw const LlamaEngineException('启动配置来源版本无效');
        }
        for (final entry in versions.entries) {
          if (entry.key is! String ||
              (entry.key as String).isEmpty ||
              entry.value != null &&
                  (entry.value is! String || (entry.value as String).isEmpty)) {
            throw const LlamaEngineException('启动配置来源版本无效');
          }
          configurationVersions[entry.key as String] = entry.value as String?;
        }
      }
      for (final row in value['linked'] as List) {
        if (row is! Map ||
            row['id'] is! String ||
            !ids.add(row['id'] as String)) {
          throw const LlamaEngineException('关联引擎登记信息无效');
        }
        final channel = RuntimeReleaseChannel.forId(row['id'] as String);
        if (channel != null && managedReleases[channel.id] == null) {
          throw const LlamaEngineException('受管运行时缺少正式发行记录');
        }
        if (row['family'] == 'omlx') {
          if (channel != null) throw const LlamaEngineException('发行渠道与运行时不匹配');
          if (![2, 3, 4, 5].contains(value['schema']) ||
              omlxEngine == null ||
              row['path'] is! String ||
              row['name'] is! String) {
            throw const OmlxException('oMLX 登记信息无效或安装模块不可用');
          }
          nativeRows[row['id'] as String] = _LinkedOmlx(
            row['path'] as String,
            OmlxReceipt.fromJson(row['receipt']),
          );
          continue;
        }
        if (row['family'] == 'splash') {
          if (row['bindings'] is! List) {
            throw const LlamaEngineException('Splash 模型绑定登记无效');
          }
          final installation = SplashInstallation.fromJson(row['installation']);
          if (channel != null &&
              (channel.family != EngineFamily.splash ||
                  installation.kind != SplashInstallationKind.packaged ||
                  !_validRuntimePath(
                    channel,
                    managedReleases[channel.id]!,
                    installation.root.path,
                  ))) {
            throw const LlamaEngineException('Splash 受管安装记录不匹配');
          }
          splashRows[row['id'] as String] = (
            installation,
            (row['bindings'] as List).map(SplashModelBinding.fromJson).toList(),
          );
          continue;
        }
        if (row['family'] == 'llamaCppOmni') {
          if (channel != null) {
            throw const LlamaEngineException('发行渠道与运行时不匹配');
          }
          final id = row['id'] as String;
          if (row['name'] is! String ||
              row['path'] is! String ||
              row['version'] is! String ||
              row['fingerprints'] is! Map ||
              [officialId, standardId, embeddingId, omlxId].contains(id) ||
              _linked.containsKey(id) ||
              _omni.containsKey(id)) {
            throw const LlamaEngineException('关联引擎登记信息无效');
          }
          final data = row['sourceBuild'];
          if (data != null) {
            if (data is! Map<String, Object?> ||
                data['source'] is! String ||
                data['commit'] is! String ||
                !RegExp(r'^[a-f0-9]{40}$').hasMatch(data['commit'] as String) ||
                data['executable'] != row['path'] ||
                (data.containsKey('supports_systemone') &&
                    data['supports_systemone'] is! bool) ||
                (data.containsKey('target') &&
                    !_validBuildTarget(data['target']))) {
              throw const LlamaEngineException('源码构建登记来源无效');
            }
            sourceRows[id] = Map.unmodifiable(data);
          }
          final fingerprints = Map<String, String>.from(
            row['fingerprints'] as Map,
          );
          omniRows[id] = (
            row['name'] as String,
            LinkedLlamaInstallation(
              path: row['path'] as String,
              version: row['version'] as String,
              fingerprints: fingerprints,
              familyOverride: EngineFamily.llamaCppOmni,
            ),
          );
          continue;
        }
        if (row['family'] != null && row['family'] != 'llamaCpp') {
          throw const LlamaEngineException('引擎家族登记无效');
        }
        if (row['id'] is! String ||
            row['name'] is! String ||
            row['path'] is! String ||
            row['version'] is! String ||
            row['fingerprints'] is! Map ||
            [officialId, standardId, embeddingId].contains(row['id']) ||
            _linked.containsKey(row['id'])) {
          throw const LlamaEngineException('关联引擎登记信息无效');
        }
        if (channel != null &&
            (channel.family != EngineFamily.ghostAneEmbed ||
                row['sourceBuild'] != null ||
                !(row['version'] as String).startsWith('ghost-ane-embed ') ||
                !_validRuntimePath(
                  channel,
                  managedReleases[channel.id]!,
                  row['path'] as String,
                ))) {
          throw const LlamaEngineException('GhostAneEmbed 受管安装记录不匹配');
        }
        if (row['sourceBuild'] != null) {
          final data = row['sourceBuild'];
          if (data is! Map<String, Object?> ||
              data['source'] is! String ||
              data['commit'] is! String ||
              !RegExp(r'^[a-f0-9]{40}$').hasMatch(data['commit'] as String) ||
              data['executable'] != row['path'] ||
              (data.containsKey('supports_systemone') &&
                  data['supports_systemone'] is! bool) ||
              (data.containsKey('target') &&
                  !_validBuildTarget(data['target']))) {
            throw const LlamaEngineException('源码构建登记来源无效');
          }
          sourceRows[row['id'] as String] = Map.unmodifiable(data);
        }
        final fingerprints = Map<String, String>.from(
          row['fingerprints'] as Map,
        );
        cppRows[row['id'] as String] = (
          row['name'] as String,
          LinkedLlamaInstallation(
            path: row['path'] as String,
            version: row['version'] as String,
            fingerprints: fingerprints,
          ),
        );
      }
      final families = <String, EngineFamily>{
        for (final id in _managed.keys) id: EngineFamily.llamaCpp,
        if (omlxEngine != null) omlxId: EngineFamily.omlx,
        for (final row in cppRows.entries) row.key: row.value.$2.family,
        for (final row in omniRows.entries) row.key: EngineFamily.llamaCppOmni,
        for (final id in nativeRows.keys) id: EngineFamily.omlx,
        for (final id in splashRows.keys) id: EngineFamily.splash,
      };
      for (final entry in launchDefaults.entries) {
        final family = families[entry.key];
        if (family != null && entry.value.family != family) {
          throw const LlamaEngineException('引擎启动配置与登记家族不一致');
        }
      }
      for (final entry in modelOverrides.entries) {
        final family = families[entry.key];
        if (family != null &&
            entry.value.values.any(
              (selection) =>
                  selection.configuration != null &&
                  selection.configuration!.family != family,
            )) {
          throw const LlamaEngineException('模型启动配置与登记家族不一致');
        }
      }
      for (final row in cppRows.entries) {
        _register(
          row.key,
          row.value.$1,
          row.value.$2,
          sourceBuild: sourceRows[row.key],
        );
      }
      for (final row in omniRows.entries) {
        _registerOmni(
          row.key,
          row.value.$1,
          row.value.$2,
          sourceBuild: sourceRows[row.key],
        );
      }
      _linkedOmlx.addAll(nativeRows);
      for (final row in splashRows.entries) {
        _registerSplash(row.key, row.value.$1, row.value.$2);
      }
      _sourceBuilds.addAll(sourceRows);
      _preferredModelEngines.addAll(preferred.cast<String, String>());
      for (final entry in managedReleases.entries) {
        if (entry.key == officialId) {
          officialEngine.selectRelease(_llamaRelease(entry.value));
        } else if (entry.key == omlxId) {
          omlxEngine?.selectRelease(entry.value);
        }
      }
      _managedReleases.addAll(managedReleases);
      _launchDefaults.addAll(launchDefaults);
      _modelLaunchOverrides.addAll(modelOverrides);
      _configurationVersions.addAll(configurationVersions);
    }
    _loaded = true;
  }

  static bool _validBuildTarget(Object? target) =>
      target is String &&
      target.trim().isNotEmpty &&
      !target.startsWith('-') &&
      !target.contains('\u0000') &&
      !target.contains('/') &&
      !target.contains('\\');

  void _register(
    String id,
    String name,
    LinkedLlamaInstallation location, {
    Map<String, Object?>? sourceBuild,
  }) {
    final provider = LlamaEngine(
      library: library,
      installationDirectory: File(location.path).parent,
      io: io,
      useRegistry: useRegistry,
      linkedInstallation: location,
      installationId: id,
      sourceBuild: sourceBuild,
    );
    provider.readLaunchConfigurationFrom(
      (artifactId) => launchConfigurationFor(id, artifactId),
    );
    provider.engineLogs.files = logFiles;
    if (!runtimeEnabled) _holdRuntime(provider);
    if (_shuttingDown) provider.beginShutdown();
    if (_recycling) {
      _admissionReleases[provider] = provider.holdStartAdmission();
    }
    _linked[id] = provider;
    _names[id] = name;
    _linkedSubscriptions[id] = provider.changes.listen((_) => _publish());
  }

  void _registerOmni(
    String id,
    String name,
    LinkedLlamaInstallation location, {
    Map<String, Object?>? sourceBuild,
  }) {
    final provider = OmniEngine(
      library: library,
      linkedInstallation: location,
      installationId: id,
      io: io,
      sourceBuild: sourceBuild,
      runtimeRoot: Directory('${registryFile.parent.path}/omni-runtime/$id'),
      encoders: omniEncoders,
    );
    provider.engineLogs.files = logFiles;
    if (!runtimeEnabled) _holdRuntime(provider);
    if (_shuttingDown) provider.beginShutdown();
    if (_recycling) {
      _admissionReleases[provider] = provider.holdStartAdmission();
    }
    _omni[id] = provider;
    _names[id] = name;
    _omniSubscriptions[id] = provider.changes.listen((_) => _publish());
  }

  void _registerSplash(
    String id,
    SplashInstallation installation,
    List<SplashModelBinding> bindings,
  ) {
    final provider = SplashEngine(
      installation: installation,
      library: library,
      useRegistry: useRegistry,
      runtimeDirectory: Directory(
        '${registryFile.parent.path}/splash-runtime/$id',
      ),
      modelDirectory: Directory('${registryFile.parent.path}/splash-models'),
      io: splashIO,
      configurationFor: (artifact) => launchConfigurationFor(id, artifact),
      bindings: bindings,
      saveBinding: (binding) => _save(splashBinding: (id, binding)),
    );
    _splash[id] = provider;
    provider.engineLogs.files = logFiles;
    if (!runtimeEnabled) _holdRuntime(provider);
    if (_shuttingDown) provider.beginShutdown();
    if (_recycling) _splashAdmissions[provider] = provider.holdStartAdmission();
    _splashSubscriptionsById[id] = provider.changes.listen((_) => _publish());
  }

  Future<void> _save({
    String? excluding,
    Map<String, EngineLaunchConfiguration>? launchDefaults,
    Map<String, Map<String, ModelLaunchOverrides>>? modelLaunchOverrides,
    Map<String, String?>? configurationVersions,
    (String, SplashModelBinding)? splashBinding,
    Map<String, String>? preferredModelEngines,
    Map<String, ManagedEngineRelease>? managedReleases,
  }) async {
    final configurations = launchDefaults ?? _launchDefaults;
    final modelConfigurations = modelLaunchOverrides ?? _modelLaunchOverrides;
    final versions = configurationVersions ?? _configurationVersions;
    final preferredSource = preferredModelEngines ?? _preferredModelEngines;
    final preferred = excluding == null
        ? preferredSource
        : {
            for (final entry in preferredSource.entries)
              if (entry.value != excluding) entry.key: entry.value,
          };
    await AtomicJsonFile(registryFile).writeJson({
      if ((managedReleases ?? _managedReleases).isNotEmpty)
        'managedReleases': {
          for (final entry in (managedReleases ?? _managedReleases).entries)
            if (entry.key != excluding) entry.key: entry.value.toJson(),
        },
      'schema': versions.isNotEmpty
          ? 5
          : modelConfigurations.isNotEmpty
          ? 4
          : configurations.isNotEmpty
          ? 3
          : _linkedOmlx.keys.any((id) => id != excluding)
          ? 2
          : 1,
      if (configurations.isNotEmpty ||
          modelConfigurations.isNotEmpty ||
          versions.isNotEmpty)
        'launchDefaults': {
          for (final entry in configurations.entries)
            if (entry.key != excluding) entry.key: entry.value.toJson(),
        },
      if (modelConfigurations.isNotEmpty || versions.isNotEmpty)
        'modelLaunchOverrides': {
          for (final engine in modelConfigurations.entries)
            if (engine.key != excluding)
              engine.key: {
                for (final artifact in engine.value.entries)
                  artifact.key: artifact.value.toJson(),
              },
        },
      if (versions.isNotEmpty)
        'configurationVersions': {
          for (final entry in versions.entries)
            if (entry.key != excluding) entry.key: entry.value,
        },
      if (preferred.isNotEmpty) 'preferredModelEngines': preferred,
      'linked': [
        for (final entry in _splash.entries)
          if (entry.key != excluding)
            {
              'id': entry.key,
              'family': 'splash',
              'installation': entry.value.installation.toJson(),
              'bindings': [
                for (final binding in entry.value.bindings)
                  if (splashBinding?.$1 != entry.key ||
                      splashBinding?.$2.artifactId != binding.artifactId)
                    binding.toJson(),
                if (splashBinding?.$1 == entry.key) splashBinding!.$2.toJson(),
              ],
            },
        for (final entry in _linked.entries)
          if (entry.key != excluding)
            {
              'id': entry.key,
              'name': _names[entry.key],
              'path': entry.value.linkedInstallation!.path,
              'version': entry.value.linkedInstallation!.version,
              'fingerprints': entry.value.linkedInstallation!.fingerprints,
              if (_sourceBuilds.containsKey(entry.key))
                'sourceBuild': _sourceBuilds[entry.key],
            },
        for (final entry in _omni.entries)
          if (entry.key != excluding)
            {
              'id': entry.key,
              'name': _names[entry.key],
              'family': 'llamaCppOmni',
              'path': entry.value.linkedInstallation.path,
              'version': entry.value.linkedInstallation.version,
              'fingerprints': entry.value.linkedInstallation.fingerprints,
              if (_sourceBuilds.containsKey(entry.key))
                'sourceBuild': _sourceBuilds[entry.key],
            },
        for (final row in _linkedOmlx.entries)
          if (row.key != excluding)
            {
              'id': row.key,
              'name': _linkedOmlxDisplayName(row.value.receipt),
              'family': 'omlx',
              'path': row.value.path,
              'receipt': row.value.receipt.toJson(),
            },
      ],
    });
  }

  static String _linkedOmlxDisplayName(OmlxReceipt receipt) {
    final label = receipt.releaseLabel.trim();
    return label.isEmpty ? 'oMLX · 关联' : 'oMLX · 关联 $label';
  }

  EngineRegistration _configurationRegistration(String id) {
    final entry = state.entries.where((entry) => entry.id == id).singleOrNull;
    if (entry == null) throw const LlamaEngineException('引擎登记已变化');
    return entry;
  }

  final _parameterReads = <String, Future<void>>{};
  Future<void> readParameters(String id) {
    final pending = _parameterReads[id];
    if (pending != null) return pending;
    final operation = _readParameters(id);
    final tracked = operation.whenComplete(() {
      _parameterReads.remove(id);
    });
    _parameterReads[id] = tracked;
    return tracked;
  }

  Future<void> _readParameters(String id) async {
    final entry = await _serial(() async {
      await _load();
      return _configurationRegistration(id);
    });
    if (RuntimeReleaseChannel.forId(id) != null &&
        !_linked.containsKey(id) &&
        !_splash.containsKey(id)) {
      return;
    }
    if (entry.family == EngineFamily.llamaCpp ||
        entry.family == EngineFamily.ghostAneEmbed) {
      await providerFor(id).readParameters();
    } else if (entry.family == EngineFamily.llamaCppOmni) {
      await _omni[id]!.readParameters();
    } else if (entry.family == EngineFamily.splash) {
      await _splash[id]!.readParameters();
    } else if (entry.family == EngineFamily.omlx) {
      final receipt = await omlxEngine!.readParameters(
        Directory(entry.path!),
        previousReceipt: entry.omlxReceipt,
      );
      await _serial(() async {
        if (entry.source == EngineSource.linked &&
            _linkedOmlx[id]?.path == entry.path) {
          _linkedOmlx[id] = _LinkedOmlx(entry.path!, receipt);
          await _save();
        }
      });
    }
    _publish();
  }

  EngineParameterRecognition parameterRecognitionFor(String id) {
    final entry = _configurationRegistration(id);
    if (RuntimeReleaseChannel.forId(id) != null &&
        !_linked.containsKey(id) &&
        !_splash.containsKey(id)) {
      return EngineParameterRecognition.builtIn(family: entry.family);
    }
    if (entry.family == EngineFamily.llamaCpp ||
        entry.family == EngineFamily.ghostAneEmbed) {
      return providerFor(id).parameterRecognition;
    }
    if (entry.family == EngineFamily.llamaCppOmni) {
      return _omni[id]?.parameterRecognition ??
          EngineParameterRecognition.builtIn(family: entry.family);
    }
    if (entry.family == EngineFamily.splash) {
      return _splash[id]!.state.recognition;
    }
    final receipt = entry.omlxReceipt;
    final current = receipt?.parameterRecognition;
    if (entry.status == LlamaInstallationStatus.installed &&
        receipt != null &&
        current != null &&
        current.family == entry.family &&
        current.executablePath == '${entry.path}/Contents/MacOS/omlx-cli' &&
        current.contentFingerprint == receipt.bundleManifestSha256) {
      return current;
    }
    return EngineParameterRecognition.builtIn(
      family: entry.family,
      notice: '当前 oMLX 帮助不可用；使用内置规则，未知参数保留并交由引擎处理。',
    );
  }

  Map<String, Map<String, ModelLaunchOverrides>>
  get configuredLaunchOverrides => Map.unmodifiable(_modelLaunchOverrides);

  EngineLaunchConfiguration launchDefaultsFor(String id) {
    final entry = _configurationRegistration(id);
    return _launchDefaults[id] ??
        EngineLaunchConfiguration(family: entry.family);
  }

  String? configurationVersionNoticeFor(String id) {
    final entry = _configurationRegistration(id);
    final source = _configurationVersions[id];
    final current = entry.version;
    if (source == null || current == null) return null;
    final previous = LlamaBinaryVersion.parse(source);
    final observed = LlamaBinaryVersion.parse(current);
    final unchanged =
        entry.family == EngineFamily.llamaCpp &&
            previous != null &&
            observed != null
        ? previous.semanticVersion == observed.semanticVersion &&
              previous.build == observed.build &&
              previous.commit == observed.commit &&
              previous.platform == observed.platform
        : source == current;
    return unchanged ? null : '参数来源版本已变化；已保留原表单与参数文本，请核对当前帮助。';
  }

  Map<String, String?> _versionsForSave(String id) {
    final versions = {..._configurationVersions};
    final current = _configurationRegistration(id).version;
    versions.putIfAbsent(id, () => current);
    return versions;
  }

  void _requireConfigurationFamily(
    String id,
    EngineLaunchConfiguration configuration,
  ) {
    if (_configurationRegistration(id).family != configuration.family) {
      throw const LlamaEngineException('启动配置与引擎家族不一致');
    }
  }

  Future<void> saveLaunchDefaults(
    String id,
    EngineLaunchConfiguration configuration,
  ) => _serial(() async {
    await _load();
    _requireConfigurationFamily(id, configuration);
    if (configuration.drafter != null) {
      throw ArgumentError('drafter 必须在模型或实例配置中选择，不能设置为引擎全局默认值');
    }
    if (configuration.generation.values.isNotEmpty) {
      throw ArgumentError('生成默认值必须在实例配置中保存');
    }
    final versions = _versionsForSave(id);
    await _save(
      launchDefaults: {..._launchDefaults, id: configuration},
      configurationVersions: versions,
    );
    _launchDefaults[id] = configuration;
    _configurationVersions.addAll(versions);
  });

  ModelLaunchOverrides modelLaunchOverridesFor(String id, String artifactId) {
    _configurationRegistration(id);
    return _modelLaunchOverrides[id]?[artifactId] ??
        const ModelLaunchOverrides();
  }

  EngineLaunchConfiguration launchConfigurationFor(
    String id,
    String artifactId,
  ) {
    final selection = modelLaunchOverridesFor(id, artifactId);
    return selection.enabled ? selection.configuration! : launchDefaultsFor(id);
  }

  Future<void> setModelLaunchMode(
    String id,
    String artifactId, {
    required bool independent,
    bool preferEngine = false,
  }) => _serial(() async {
    await _load();
    _requireModelConfigurationTarget(id, artifactId);
    final previous = modelLaunchOverridesFor(id, artifactId);
    await _saveModelSelection(
      id,
      artifactId,
      ModelLaunchOverrides(
        enabled: independent,
        configuration:
            previous.configuration ??
            (independent ? launchDefaultsFor(id) : null),
      ),
      preferEngine: preferEngine,
    );
  });

  Future<void> saveModelLaunchOverrides(
    String id,
    String artifactId,
    EngineLaunchConfiguration configuration, {
    bool preferEngine = false,
  }) => _serial(() async {
    await _load();
    _requireModelConfigurationTarget(id, artifactId);
    _requireConfigurationFamily(id, configuration);
    await _saveModelSelection(
      id,
      artifactId,
      ModelLaunchOverrides(enabled: true, configuration: configuration),
      preferEngine: preferEngine,
    );
  });

  void _requireModelConfigurationTarget(String id, String artifactId) {
    final family = _configurationRegistration(id).family;
    if (!library.state.artifacts.any(
      (asset) => asset.id == artifactId && supportsModel(family, asset),
    )) {
      throw LlamaEngineException(
        family == EngineFamily.llamaCpp || family == EngineFamily.llamaCppOmni
            ? '请选择当前模型库中的 GGUF 变体'
            : family == EngineFamily.splash
            ? '请选择当前模型库中的 GGUF 或 Safetensors 变体'
            : family == EngineFamily.ghostAneEmbed
            ? '请选择 GhostAneEmbed 支持的 Gemma 或 WeMM 嵌入模型'
            : '请选择当前模型库中的 Safetensors 变体；仅保存配置',
      );
    }
  }

  Future<void> _saveModelSelection(
    String id,
    String artifactId,
    ModelLaunchOverrides selection, {
    bool preferEngine = false,
  }) async {
    final selections = {...?_modelLaunchOverrides[id], artifactId: selection};
    final versions = _versionsForSave(id);
    await _save(
      modelLaunchOverrides: {..._modelLaunchOverrides, id: selections},
      preferredModelEngines: preferEngine
          ? {..._preferredModelEngines, artifactId: id}
          : null,
      configurationVersions: versions,
    );
    if (preferEngine) _preferredModelEngines[artifactId] = id;
    _modelLaunchOverrides[id] = Map.unmodifiable(selections);
    _configurationVersions.addAll(versions);
  }

  Future<EngineRegistration> buildFromSource(
    EngineSourceBuildRequest request, {
    DecisionCancellation? cancellation,
  }) {
    final existing = _sourceOperation;
    final current = _sourceRequest;
    if (existing != null) {
      if (current != null &&
          current.source == request.source &&
          current.ref == request.ref &&
          current.name == request.name &&
          current.cmakePath == request.cmakePath &&
          current.supportsSystemone == request.supportsSystemone &&
          current.target == request.target &&
          current.family == request.family) {
        return existing;
      }
      return Future.error(
        const EngineSourceBuildException('已有源码构建，请在下载页等待或取消'),
      );
    }
    final token = cancellation ?? DecisionCancellation();
    _sourceRequest = request;
    _sourceCancellation = token;
    _sourceLogPath = null;
    _sourceProgress = const EngineSourceBuildProgress(
      EngineSourceBuildPhase.validating,
      '准备源码构建…',
    );
    final operation =
        _serial(() async {
          await _load();
          final builder = sourceBuilder;
          if (builder == null) throw const LlamaEngineException('源码构建模块未配置');
          return builder;
        }).then((builder) async {
          if (token.isCancelled) throw const EngineSourceBuildCancelled();
          final result = await builder.build(request, token);
          _sourceLogPath = result.logPath;
          if (_shuttingDown || token.isCancelled) {
            try {
              await builder.removeManagedBuildDirectory(result.provenance);
            } catch (_) {}
            throw const EngineSourceBuildCancelled();
          }
          return _serial(() async {
            final id =
                'source-${List.generate(20, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
            final isOmni = request.family == EngineFamily.llamaCppOmni;
            if (isOmni) {
              _registerOmni(
                id,
                request.name,
                result.installation,
                sourceBuild: result.provenance,
              );
            } else {
              _register(
                id,
                request.name,
                result.installation,
                sourceBuild: result.provenance,
              );
            }
            _sourceBuilds[id] = result.provenance;
            var saved = false;
            try {
              if (isOmni) {
                await _omni[id]!.refreshInstallation();
                if (_shuttingDown || token.isCancelled) {
                  throw const EngineSourceBuildCancelled();
                }
                if (_omni[id]!.state.installation !=
                    LlamaInstallationStatus.installed) {
                  throw LlamaEngineException(
                    _omni[id]!.state.error ?? '源码构建产物核验失败',
                  );
                }
              } else {
                await _linked[id]!.refreshInstallation();
                if (_shuttingDown || token.isCancelled) {
                  throw const EngineSourceBuildCancelled();
                }
                if (_linked[id]!.state.installation !=
                    LlamaInstallationStatus.installed) {
                  throw LlamaEngineException(
                    _linked[id]!.state.error ?? '源码构建产物核验失败',
                  );
                }
              }
              await _save();
              saved = true;
              if (_shuttingDown || token.isCancelled) {
                throw const EngineSourceBuildCancelled();
              }
            } catch (error, stack) {
              Object? rollbackError;
              if (saved) {
                try {
                  await _save(excluding: id);
                } catch (failure) {
                  rollbackError = failure;
                }
              }
              await _linkedSubscriptions.remove(id)?.cancel();
              _linked.remove(id)?.close();
              await _omniSubscriptions.remove(id)?.cancel();
              _omni.remove(id)?.close();
              _names.remove(id);
              _sourceBuilds.remove(id);
              if (rollbackError == null) {
                try {
                  await builder.removeManagedBuildDirectory(result.provenance);
                } catch (_) {}
              }
              if (rollbackError != null) {
                Error.throwWithStackTrace(
                  EngineSourceBuildException(
                    '$error；源码引擎登记回滚失败：$rollbackError',
                    logPath: result.logPath,
                  ),
                  stack,
                );
              }
              rethrow;
            }
            return state.entries.singleWhere((entry) => entry.id == id);
          });
        });
    final tracked = operation
        .then(
          (entry) {
            _sourceProgress = const EngineSourceBuildProgress(
              EngineSourceBuildPhase.complete,
              '引擎已登记',
            );
            return entry;
          },
          onError: (Object error, StackTrace stack) {
            if (error is EngineSourceBuildException) {
              _sourceLogPath = error.logPath;
            }
            _sourceProgress = EngineSourceBuildProgress(
              error is EngineSourceBuildCancelled
                  ? EngineSourceBuildPhase.cancelled
                  : EngineSourceBuildPhase.failed,
              error.toString(),
            );
            Error.throwWithStackTrace(error, stack);
          },
        )
        .whenComplete(() {
          _sourceOperation = null;
          _sourceCancellation = null;
          _publish();
        });
    _sourceOperation = tracked;
    _publish();
    return tracked;
  }

  Future<void> installOfficial({File? verifiedArchive}) =>
      installManaged(officialId, verifiedArchive: verifiedArchive);
  Future<void> redownloadManaged(String id, {File? verifiedArchive}) =>
      installManaged(id, verifiedArchive: verifiedArchive, redownload: true);

  Future<ManagedEngineUpdateCandidate?> checkManagedUpdate(String id) async {
    await _serial(_load);
    final release = await _latestManagedRelease(id);
    final current = _managedVersion(id);
    return _matchesManagedRelease(current, release)
        ? null
        : ManagedEngineUpdateCandidate._(id, release, current);
  }

  Future<ManagedEngineUpdate?> updateManaged(
    String id, {
    File? verifiedArchive,
    ManagedEngineUpdateCandidate? candidate,
  }) {
    if (!canUpdateManaged(id)) {
      return Future.error(const LlamaEngineException('该来源不支持主线更新'));
    }
    return _installManaged(
      id,
      verifiedArchive: verifiedArchive,
      checkLatest: true,
      candidate: candidate,
    );
  }

  Future<ManagedEngineRelease> _latestManagedRelease(String id) {
    if (!canUpdateManaged(id)) throw const LlamaEngineException('该来源不支持主线更新');
    final channel = RuntimeReleaseChannel.forId(id);
    if (channel != null) return releaseClient!.latestRuntime(channel);
    final family = id == omlxId ? EngineFamily.omlx : EngineFamily.llamaCpp;
    return releaseClient!.latest(family);
  }

  _ManagedVersion _managedVersion(String id) {
    if (RuntimeReleaseChannel.forId(id) != null) {
      final release = _managedReleases[id];
      final installed =
          _linked[id]?.state.installation ?? _splash[id]?.state.installation;
      return (
        tag: release?.tag ?? '',
        sha256: release?.sha256 ?? '',
        installed: installed == LlamaInstallationStatus.installed,
      );
    }
    final cpp = _managed[id];
    if (cpp != null) {
      return (
        tag: cpp.release.tag,
        sha256: cpp.release.sha256,
        installed: cpp.state.installation == LlamaInstallationStatus.installed,
      );
    }
    final omlx = omlxEngine!;
    return (
      tag: omlx.release.tag,
      sha256: omlx.release.sha256,
      installed: omlx.state.status == OmlxInstallationStatus.installed,
    );
  }

  bool _matchesManagedRelease(
    _ManagedVersion current,
    ManagedEngineRelease release,
  ) =>
      current.installed &&
      current.tag == release.tag &&
      current.sha256 == release.sha256;

  LlamaRelease _llamaRelease(ManagedEngineRelease release) {
    final build = int.parse(release.artifactTag!.substring(1));
    return LlamaRelease(
      tag: release.tag,
      artifactTag: release.artifactTag,
      expectedBuild: build,
      commit: release.commit!,
      url: release.url,
      sha256: release.sha256,
      sizeBytes: release.sizeBytes,
      supportsSystemone: build >= 11773,
      installationVersionTimeout: const Duration(seconds: 60),
    );
  }

  Future<ManagedEngineUpdate> _installRuntimeRelease(
    RuntimeReleaseChannel channel,
    File? archive,
    ManagedEngineUpdateCandidate? checked, {
    required bool redownload,
  }) async {
    final id = channel.id;
    if (checked != null && checked._id != id) {
      throw const LlamaEngineException('所选版本与引擎渠道不匹配');
    }
    final previous = _managedReleases[id];
    final release =
        checked?._release ??
        (redownload ? previous : null) ??
        await _latestManagedRelease(id);
    final current = _managedVersion(id);
    if (checked != null && checked._baseline != current) {
      throw const LlamaEngineException('引擎版本已变化，请重新检查更新');
    }
    if (previous != null &&
        previous.tag == release.tag &&
        previous.sha256 != release.sha256) {
      throw const LlamaEngineException('同一发行标签的摘要已改变，请使用新版本标签');
    }
    if (!redownload && _matchesManagedRelease(current, release)) {
      return (version: release.tag, updated: false);
    }
    assertRedownloadable(id);
    final cancellation = DecisionCancellation();
    _runtimeReleaseCancellations[id] = cancellation;
    final timing = EngineInstallTiming(id);
    void progress(EngineInstallProgress value) {
      timing.enter(value.phase.name);
      final previous = _runtimeReleaseProgress[id];
      _runtimeReleaseProgress[id] = value;
      if (value.phase == EngineInstallPhase.downloading &&
          previous?.phase == value.phase) {
        _publishDownload();
      } else {
        _publish();
      }
    }

    progress(
      EngineInstallProgress(
        EngineInstallPhase.downloading,
        total: release.sizeBytes,
      ),
    );
    Directory? staged;
    var registered = false;
    try {
      staged = await stageRuntimeRelease(
        root: _runtimeReleaseRoot(channel),
        channel: channel,
        release: release,
        cancellation: cancellation,
        progress: progress,
        verifiedArchive: archive,
      );
      timing.enter('inspection');
      SplashInstallation? splash;
      LinkedLlamaInstallation? native;
      if (channel.family == EngineFamily.splash) {
        final manifest = jsonDecode(
          await File('${staged.path}/release.json').readAsString(),
        );
        if (manifest is! Map || manifest['version'] != release.version) {
          throw const FormatException('Splash 包版本与发布标签不匹配');
        }
        splash = await SplashEngine.inspectInstallation(staged, io: splashIO);
        final architecture = await io.run('/usr/bin/lipo', [
          '-archs',
          splash.nativeBinary.path,
        ], timeout: const Duration(seconds: 10));
        if (architecture.exitCode != 0 ||
            architecture.stdout.trim() != 'arm64') {
          throw const FormatException('Splash 发布包须使用 macOS arm64 引擎');
        }
      } else {
        native = await inspectLinkedLlama(
          File('${staged.path}/ghost-ane-embed'),
          io,
        );
        if (native.family != channel.family ||
            native.version != 'ghost-ane-embed ${release.version}') {
          throw const FormatException('GhostAneEmbed 版本与发布标签不匹配');
        }
        final architecture = await io.run('/usr/bin/lipo', [
          '-archs',
          native.path,
        ], timeout: const Duration(seconds: 10));
        if (architecture.exitCode != 0 ||
            architecture.stdout.trim() != 'arm64') {
          throw const FormatException('GhostAneEmbed 发布包须使用 macOS arm64 引擎');
        }
      }
      timing.enter('registration');
      await _serial(() async {
        if (cancellation.isCancelled || _managedVersion(id) != current) {
          throw const LlamaEngineException('受管引擎安装已取消或登记发生变化');
        }
        assertRedownloadable(id);
        final oldNative = _linked[id];
        final oldSplash = _splash[id];
        final oldRuntime = (oldNative as EngineRuntime?) ?? oldSplash;
        final releaseOld = oldRuntime?.holdStartAdmission();
        final oldNativeSubscription = _linkedSubscriptions[id];
        final oldSplashSubscription = _splashSubscriptionsById[id];
        try {
          if (splash != null) {
            _registerSplash(
              id,
              splash,
              oldSplash?.bindings.toList() ?? const [],
            );
          } else {
            _register(id, channel.label, native!);
          }
          final newRuntime = runtimeFor(id);
          final releaseNew = newRuntime.holdStartAdmission();
          try {
            if (newRuntime is LlamaEngine) {
              await newRuntime.refreshInstallation();
            } else if (newRuntime is SplashEngine) {
              await newRuntime.refreshInstallation();
            }
            if (cancellation.isCancelled) {
              throw const LlamaEngineException('已取消引擎安装');
            }
            if (state.entries.singleWhere((entry) => entry.id == id).error !=
                null) {
              throw const LlamaEngineException('发行包未通过引擎安装检查');
            }
            await _save(managedReleases: {..._managedReleases, id: release});
            _managedReleases[id] = release;
            registered = true;
          } catch (_) {
            _runtimeAdmissions.remove(newRuntime)?.call();
            if (newRuntime is LlamaEngine) {
              await _linkedSubscriptions.remove(id)?.cancel();
              _linked.remove(id);
              _names.remove(id);
              newRuntime.close();
              if (oldNative != null) {
                _linked[id] = oldNative;
                _names[id] = channel.label;
                _linkedSubscriptions[id] = oldNativeSubscription!;
              }
            } else if (newRuntime is SplashEngine) {
              await _splashSubscriptionsById.remove(id)?.cancel();
              _splash.remove(id);
              await newRuntime.close();
              if (oldSplash != null) {
                _splash[id] = oldSplash;
                _splashSubscriptionsById[id] = oldSplashSubscription!;
              }
            }
            rethrow;
          } finally {
            releaseNew();
          }
          if (oldRuntime != null) _runtimeAdmissions.remove(oldRuntime)?.call();
          await oldNativeSubscription?.cancel();
          await oldSplashSubscription?.cancel();
          oldNative?.close();
          await oldSplash?.close();
        } finally {
          releaseOld?.call();
        }
      });
      progress(
        EngineInstallProgress(
          EngineInstallPhase.complete,
          received: release.sizeBytes,
          total: release.sizeBytes,
        ),
      );
      return (version: release.tag, updated: true);
    } catch (error) {
      if (staged != null && !registered) {
        await staged.parent.delete(recursive: true);
      }
      progress(
        EngineInstallProgress(
          cancellation.isCancelled
              ? EngineInstallPhase.cancelled
              : EngineInstallPhase.failed,
          total: release.sizeBytes,
          error: '$error',
        ),
      );
      rethrow;
    } finally {
      _runtimeReleaseCancellations.remove(id);
    }
  }

  Future<ManagedEngineUpdate> _installLatestManaged(
    String id,
    File? archive,
    ManagedEngineUpdateCandidate? checked,
  ) async {
    if (!canUpdateManaged(id)) throw const LlamaEngineException('该来源不支持主线更新');
    if (checked != null && checked._id != id) {
      throw const LlamaEngineException('所选版本与引擎不匹配');
    }
    final candidate = checked?._release ?? await _latestManagedRelease(id);
    final version = candidate.artifactTag ?? candidate.tag;
    if (_shuttingDown || _recycling) {
      throw const LlamaEngineException('引擎安装准入已关闭');
    }
    final current = _managedVersion(id);
    if (_matchesManagedRelease(current, candidate)) {
      return (version: version, updated: false);
    }
    if (checked != null && checked._baseline != current) {
      throw const LlamaEngineException('引擎版本已变化，请重新检查更新');
    }
    assertRedownloadable(id);
    final cpp = _managed[id];
    final omlx = id == omlxId ? omlxEngine : null;
    final oldCpp = cpp?.release;
    final oldOmlx = omlx?.release;
    final releaseAdmission =
        cpp?.holdStartAdmission() ?? omlx!.holdStartAdmission();
    try {
      OmlxRemovalPlan? oldOmlxPlan;
      var oldOmlxPlanFailed = false;
      if (omlx != null && oldOmlx!.version != candidate.version) {
        // The API may update before the engine-management page has refreshed.
        await omlx.refreshInstallation();
        if (omlx.state.status == OmlxInstallationStatus.installed) {
          try {
            oldOmlxPlan = await omlx.prepareRemoval();
          } catch (_) {
            // Do not prevent an update just because old bytes cannot be owned.
            oldOmlxPlanFailed = true;
          }
        } else if (omlx.state.status == OmlxInstallationStatus.failed) {
          oldOmlxPlanFailed = true;
        }
      }
      try {
        if (cpp != null) {
          cpp.selectRelease(_llamaRelease(candidate));
          await cpp.install(verifiedArchive: archive);
        } else {
          omlx!.selectRelease(candidate);
          await omlx.install(verifiedArtifact: archive);
        }
        await _serial(() async {
          final updated = {..._managedReleases, id: candidate};
          await _save(managedReleases: updated);
          _managedReleases.addAll(updated);
        });
      } catch (error, stack) {
        try {
          if (cpp != null) {
            cpp.selectRelease(oldCpp!);
            await cpp.refreshInstallation();
          } else {
            omlx!.selectRelease(oldOmlx!);
            await omlx.refreshInstallation();
          }
        } catch (rollback) {
          throw LlamaEngineException('引擎更新失败：$error；恢复原安装状态失败：$rollback');
        }
        Error.throwWithStackTrace(error, stack);
      }
      if (oldOmlxPlanFailed) {
        throw const OmlxException('oMLX 新版本已安装，但旧版本无法安全确认，未自动清理');
      }
      if (oldOmlxPlan != null) {
        try {
          await _serial(
            () => omlx!.removeSupersededInstallation(
              oldOmlxPlan!,
              protectedPaths: _linkedOmlx.values.map((row) => row.path).toSet(),
            ),
          );
        } catch (_) {
          throw const OmlxException('oMLX 新版本已安装，但旧版本仍被使用或无法安全清理');
        }
      }
    } finally {
      releaseAdmission();
    }
    return (version: version, updated: true);
  }

  void assertRedownloadable(String id) {
    if (RuntimeReleaseChannel.forId(id) != null) {
      if (_linked[id]?.hasLiveInstances == true ||
          _splash[id]?.hasLiveInstances == true) {
        throw const LlamaEngineException('请先停止该引擎的模型实例');
      }
      return;
    }
    if (id == omlxId && omlxEngine != null) {
      omlxEngine!.assertRemovable();
      return;
    }
    final provider = _managed[id];
    if (provider == null) throw const LlamaEngineException('关联引擎由外部维护');
    if (provider.hasLiveInstances) {
      throw const LlamaEngineException('请先停止该引擎的模型实例');
    }
  }

  Future<void> installManaged(
    String id, {
    File? verifiedArchive,
    bool redownload = false,
    bool checkLatest = false,
  }) => _installManaged(
    id,
    verifiedArchive: verifiedArchive,
    redownload: redownload,
    checkLatest: checkLatest,
  );

  Future<ManagedEngineUpdate?> _installManaged(
    String id, {
    File? verifiedArchive,
    bool redownload = false,
    bool checkLatest = false,
    ManagedEngineUpdateCandidate? candidate,
  }) {
    if (_installations.containsKey(id)) return _installations[id]!;
    final operation =
        _serial<Future<ManagedEngineUpdate?> Function()>(() async {
          await _load();
          final channel = RuntimeReleaseChannel.forId(id);
          if (channel != null) {
            return () => _installRuntimeRelease(
              channel,
              verifiedArchive,
              candidate,
              redownload: redownload,
            );
          }
          if (canUpdateManaged(id) &&
              (checkLatest || verifiedArchive == null && !redownload)) {
            return () => _installLatestManaged(id, verifiedArchive, candidate);
          }
          if (id == omlxId && omlxEngine != null) {
            return () async {
              await (redownload
                  ? omlxEngine!.redownload(verifiedArtifact: verifiedArchive)
                  : omlxEngine!.install(verifiedArtifact: verifiedArchive));
              return null;
            };
          }
          final provider = _managed[id];
          if (provider == null) throw const LlamaEngineException('请选择受管引擎安装');
          return () async {
            await (redownload
                ? provider.redownload(verifiedArchive: verifiedArchive)
                : provider.install(verifiedArchive: verifiedArchive));
            return null;
          };
        }).then((install) {
          if (_shuttingDown || _recycling) {
            if (id == omlxId) throw const OmlxException('oMLX 安装准入已关闭');
            throw const LlamaEngineException('引擎安装准入已关闭');
          }
          return install();
        });
    final tracked = operation
        .catchError((Object error, StackTrace stack) {
          _error = error.toString();
          _publish();
          Error.throwWithStackTrace(error, stack);
        })
        .whenComplete(() {
          _installations.remove(id);
          _publish();
        });
    _installations[id] = tracked;
    _publish();
    return tracked;
  }

  Future<EngineRegistration> link(String path) => _serial(() async {
    await _load();
    if (await File('$path/server/server.py').exists() &&
        await File('$path/install/launcher.py').exists()) {
      final installation = await SplashEngine.inspectInstallation(
        Directory(path),
        io: splashIO,
      );
      if (_shuttingDown || _recycling) {
        throw const SplashEngineException('Splash 关联已取消');
      }
      if (_splash.values.any(
        (engine) => engine.installation.root.path == installation.root.path,
      )) {
        throw const SplashEngineException('该 Splash 仓库已关联');
      }
      final id =
          'splash-${List.generate(20, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
      _registerSplash(id, installation, const []);
      try {
        await _save();
      } catch (_) {
        await _splashSubscriptionsById.remove(id)?.cancel();
        await _splash.remove(id)!.close();
        rethrow;
      }
      return state.entries.singleWhere((entry) => entry.id == id);
    }
    final type = await FileSystemEntity.type(path);
    if (path.endsWith('.app') ||
        await File('$path/Contents/Info.plist').exists()) {
      final inspector = omlxEngine;
      if (inspector == null) throw const OmlxException('oMLX 安装模块未配置');
      final app = Directory(await Directory(path).resolveSymbolicLinks());
      if (app.path == inspector.bundle.path ||
          _linkedOmlx.values.any((row) => row.path == app.path)) {
        throw const OmlxException('该 oMLX app 已登记或由本应用管理');
      }
      final receipt = await inspector.inspectLinked(app);
      if (_shuttingDown || _recycling) throw const OmlxException('oMLX 关联已取消');
      final id =
          'omlx-${List.generate(20, (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
      _linkedOmlx[id] = _LinkedOmlx(app.path, receipt);
      try {
        await _save();
      } catch (_) {
        _linkedOmlx.remove(id);
        rethrow;
      }
      return state.entries.singleWhere((entry) => entry.id == id);
    }
    final File binary;
    final bool isOmniBinary;
    if (type == FileSystemEntityType.directory) {
      final ghost = File('$path/ghost-ane-embed');
      final omni = File('$path/${OmniDefaults.binaryName}');
      if (await ghost.exists()) {
        binary = ghost;
        isOmniBinary = false;
      } else if (await omni.exists()) {
        binary = omni;
        isOmniBinary = true;
      } else {
        binary = File('$path/llama-server');
        isOmniBinary = false;
      }
    } else {
      final selected = File(path);
      final name = selected.uri.pathSegments
          .where((value) => value.isNotEmpty)
          .lastOrNull;
      final sibling = File(
        '${selected.parent.path}/${OmniDefaults.binaryName}',
      );
      if (name == OmniDefaults.binaryName || await sibling.exists()) {
        binary = name == OmniDefaults.binaryName ? selected : sibling;
        isOmniBinary = true;
      } else {
        binary = selected;
        isOmniBinary = false;
      }
    }
    final location = isOmniBinary
        ? await inspectLinkedOmni(binary, io)
        : await inspectLinkedLlama(binary, io);
    for (final provider in _managed.values) {
      final managed = File(
        '${provider.installationDirectory.path}/${provider.release.tag}/llama-server',
      );
      if (await managed.exists() &&
          await managed.resolveSymbolicLinks() == location.path) {
        throw const LlamaEngineException('该引擎已由本应用管理');
      }
    }
    if (_linked.values.any(
          (provider) => provider.linkedInstallation!.path == location.path,
        ) ||
        _omni.values.any(
          (provider) => provider.linkedInstallation.path == location.path,
        ) ||
        _managed.values.any(
          (provider) => provider.executablePath == location.path,
        )) {
      throw const LlamaEngineException('该引擎已登记');
    }
    final id = List.generate(
      20,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    if (location.family == EngineFamily.llamaCppOmni) {
      _registerOmni(
        id,
        'llama.cpp-omni · ${File(location.path).parent.uri.pathSegments.where((value) => value.isNotEmpty).last}',
        location,
      );
    } else {
      _register(
        id,
        location.family == EngineFamily.ghostAneEmbed
            ? 'GhostAneEmbed'
            : 'llama.cpp · ${File(location.path).parent.uri.pathSegments.where((value) => value.isNotEmpty).last}',
        location,
      );
    }
    try {
      if (location.family == EngineFamily.llamaCppOmni) {
        await _omni[id]!.refreshInstallation();
        final refreshed = _omni[id]!;
        if (refreshed.state.installation != LlamaInstallationStatus.installed) {
          throw LlamaEngineException(refreshed.state.error ?? '关联引擎刷新验证失败');
        }
      } else {
        await _linked[id]!.refreshInstallation();
        final refreshed = _linked[id]!;
        if (refreshed.state.installation != LlamaInstallationStatus.installed) {
          throw LlamaEngineException(refreshed.state.error ?? '关联引擎刷新验证失败');
        }
      }
      await _save();
    } catch (_) {
      await _linkedSubscriptions.remove(id)?.cancel();
      _linked.remove(id)?.close();
      await _omniSubscriptions.remove(id)?.cancel();
      _omni.remove(id)?.close();
      _names.remove(id);
      rethrow;
    }
    return state.entries.singleWhere((entry) => entry.id == id);
  });
  Future<EngineRemovalPlan> prepareRemoval(String id) => _serial(() async {
    final entry = state.entries.singleWhere((value) => value.id == id);
    final channel = RuntimeReleaseChannel.forId(id);
    if (channel != null) {
      assertRedownloadable(id);
      final path = _runtimePackagePath(channel, entry.path);
      return EngineRemovalPlan._(
        this,
        entry: entry,
        paths: [path.path],
        sizeBytes: 0,
      );
    }
    if (entry.family == EngineFamily.splash) {
      if (_splash[id]!.hasLiveInstances) {
        throw const SplashEngineException('请先停止该引擎的模型实例');
      }
      return EngineRemovalPlan._(
        this,
        entry: entry,
        paths: const [],
        sizeBytes: 0,
      );
    }
    if (entry.family == EngineFamily.omlx) {
      omlxEngine!.assertRemovable();
      if (entry.source == EngineSource.managed) {
        final plan = await omlxEngine!.prepareRemoval();
        return EngineRemovalPlan._(
          this,
          entry: entry,
          paths: [plan.bundlePath],
          sizeBytes: plan.sizeBytes,
          omlx: plan,
        );
      }
      final digest = await omlxEngine!.linkedDigest(Directory(entry.path!));
      return EngineRemovalPlan._(
        this,
        entry: entry,
        paths: const [],
        sizeBytes: 0,
        linkedDigest: digest,
      );
    }
    if (entry.family == EngineFamily.llamaCppOmni) {
      final provider = _omni[id];
      if (provider == null) throw const LlamaEngineException('引擎登记已变化');
      if (provider.hasLiveInstances) {
        throw const LlamaEngineException('请先停止该引擎的模型实例');
      }
      return EngineRemovalPlan._(
        this,
        entry: entry,
        paths: const [],
        sizeBytes: 0,
      );
    }
    if (providerFor(id).hasLiveInstances) {
      throw const LlamaEngineException('请先停止该引擎的模型实例');
    }
    if (entry.source == EngineSource.managed) {
      final plan = await providerFor(id).prepareRemoval();
      return EngineRemovalPlan._(
        this,
        entry: entry,
        paths: plan.files,
        sizeBytes: plan.sizeBytes,
        managed: plan,
      );
    }
    return EngineRemovalPlan._(
      this,
      entry: entry,
      paths: const [],
      sizeBytes: 0,
    );
  });
  Future<void> remove(EngineRemovalPlan plan, {required bool confirmed}) =>
      _serial(() async {
        if (!confirmed) return;
        if (!identical(plan._owner, this)) {
          throw const LlamaEngineException('删除计划不属于当前引擎管理器');
        }
        final channel = RuntimeReleaseChannel.forId(plan.entry.id);
        if (channel != null) {
          await _removeRuntimeRelease(channel, plan);
          return;
        }
        if (plan.entry.family == EngineFamily.splash) {
          final provider = _splash[plan.entry.id];
          if (provider == null ||
              provider.installation.root.path != plan.entry.path) {
            throw const SplashEngineException('Splash 解除关联计划已失效');
          }
          final release = provider.holdStartAdmission();
          try {
            await provider.detachLinked(
              persistRemoval: () => _save(excluding: plan.entry.id),
            );
            _forgetLaunchConfiguration(plan.entry.id);
            await _splashSubscriptionsById.remove(plan.entry.id)?.cancel();
            _splash.remove(plan.entry.id);
            await provider.close();
          } finally {
            release();
          }
          return;
        }
        if (plan.entry.family == EngineFamily.omlx) {
          final release = omlxEngine!.holdStartAdmission();
          try {
            omlxEngine!.assertRemovable();
            final current = state.entries
                .where((e) => e.id == plan.entry.id)
                .firstOrNull;
            if (current == null ||
                current.path != plan.entry.path ||
                current.omlxReceipt?.bundleManifestSha256 !=
                    plan.entry.omlxReceipt?.bundleManifestSha256) {
              throw const OmlxException('oMLX 删除计划已失效');
            }
            if (plan.entry.source == EngineSource.managed) {
              await omlxEngine!.removeInstallation(
                plan._omlx!,
                confirmed: true,
              );
              final removed = _purgePreferredEngine(plan.entry.id);
              if (removed) await _save();
            } else {
              if (await omlxEngine!.linkedDigest(Directory(current.path!)) !=
                  plan._linkedDigest) {
                throw const OmlxException('oMLX 解除关联前内容变化');
              }
              await _save(excluding: current.id);
              _forgetLaunchConfiguration(current.id);
              _linkedOmlx.remove(current.id);
            }
            return;
          } finally {
            release();
          }
        }
        if (plan.entry.family == EngineFamily.llamaCppOmni) {
          final provider = _omni[plan.entry.id];
          if (provider == null) {
            throw const LlamaEngineException('引擎登记已变化');
          }
          final releaseAdmission = provider.holdStartAdmission();
          try {
            await provider.detachLinked(
              persistRemoval: () => _save(excluding: plan.entry.id),
            );
            _forgetLaunchConfiguration(plan.entry.id);
            await _omniSubscriptions.remove(plan.entry.id)?.cancel();
            _omni.remove(plan.entry.id);
            final removedSource = _sourceBuilds.remove(plan.entry.id);
            _names.remove(plan.entry.id);
            provider.close();
            if (removedSource != null) {
              try {
                await sourceBuilder?.removeManagedBuildDirectory(removedSource);
              } catch (_) {}
            }
          } finally {
            releaseAdmission();
          }
          return;
        }
        final provider = providerFor(plan.entry.id);
        if (plan.entry.source == EngineSource.managed) {
          await provider.removeInstallation(plan._managed!, confirmed: true);
          final removed = _purgePreferredEngine(plan.entry.id);
          if (removed) await _save();
          return;
        }
        final releaseAdmission = provider.holdStartAdmission();
        try {
          await provider.detachLinked(
            persistRemoval: () => _save(excluding: plan.entry.id),
          );
          _forgetLaunchConfiguration(plan.entry.id);
          await _linkedSubscriptions.remove(plan.entry.id)?.cancel();
          _linked.remove(plan.entry.id);
          final removedSource = _sourceBuilds.remove(plan.entry.id);
          _names.remove(plan.entry.id);
          provider.close();
          if (removedSource != null) {
            try {
              await sourceBuilder?.removeManagedBuildDirectory(removedSource);
            } catch (_) {}
          }
        } finally {
          releaseAdmission();
        }
      });

  Directory _runtimePackagePath(RuntimeReleaseChannel channel, String? path) {
    final release = _managedReleases[channel.id];
    if (path == null ||
        release == null ||
        !_validRuntimePath(channel, release, path)) {
      throw const LlamaEngineException('受管引擎路径或发行登记不匹配');
    }
    final runtime = channel.family == EngineFamily.splash
        ? Directory(path)
        : File(path).parent;
    return runtime.parent;
  }

  Future<void> _removeRuntimeRelease(
    RuntimeReleaseChannel channel,
    EngineRemovalPlan plan,
  ) async {
    final id = channel.id;
    final entry = state.entries.singleWhere((value) => value.id == id);
    final directory = _runtimePackagePath(channel, entry.path);
    if (entry.path != plan.entry.path || plan.paths.single != directory.path) {
      throw const LlamaEngineException('引擎卸载计划已变化');
    }
    if (_installations.containsKey(id)) {
      throw const LlamaEngineException('引擎安装正在进行');
    }
    assertRedownloadable(id);
    if (await directory.exists() &&
        await directory.resolveSymbolicLinks() != directory.path) {
      throw const LlamaEngineException('受管目录已变化');
    }
    final native = _linked[id];
    final splash = _splash[id];
    final runtime = runtimeFor(id);
    final release = runtime.holdStartAdmission();
    try {
      if (native != null) {
        await native.detachLinked(persistRemoval: () => _save(excluding: id));
        await _linkedSubscriptions.remove(id)?.cancel();
        _linked.remove(id);
        _names.remove(id);
        native.close();
      } else {
        await splash!.detachLinked(persistRemoval: () => _save(excluding: id));
        await _splashSubscriptionsById.remove(id)?.cancel();
        _splash.remove(id);
        await splash.close();
      }
      _runtimeAdmissions.remove(runtime)?.call();
      _managedReleases.remove(id);
      _runtimeReleaseProgress.remove(id);
      _forgetLaunchConfiguration(id);
      final hasLinkedUse = state.entries.any(
        (entry) => entry.path?.startsWith('${directory.path}/') == true,
      );
      if (!hasLinkedUse && await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } finally {
      release();
    }
  }

  bool _purgePreferredEngine(String id) {
    final before = _preferredModelEngines.length;
    _preferredModelEngines.removeWhere((_, engineId) => engineId == id);
    return _preferredModelEngines.length != before;
  }

  void _forgetLaunchConfiguration(String id) {
    _launchDefaults.remove(id);
    _modelLaunchOverrides.remove(id);
    _configurationVersions.remove(id);
    _purgePreferredEngine(id);
  }

  int? contextLengthForConfiguration(
    String engineId,
    EngineLaunchConfiguration configuration,
  ) {
    final entry = state.entries
        .where((entry) => entry.id == engineId)
        .singleOrNull;
    if (entry == null ||
        entry.status != LlamaInstallationStatus.installed ||
        entry.family != configuration.family) {
      return null;
    }
    return configuration.contextLengthFor(
      recognition: parameterRecognitionFor(engineId),
    );
  }

  /// The live owner is independent of a saved instance's next engine selection.
  EngineRuntime? runningOwnerFor(String launchInstanceId) => runtimes
      .where(
        (runtime) => runtime.runtimeInstances.any(
          (run) =>
              run.launchInstanceId == launchInstanceId && run.hasLiveProcess,
        ),
      )
      .singleOrNull;

  EngineRuntime runtimeFor(String id) {
    if (_splash.containsKey(id)) return _splash[id]!;
    if (_omni.containsKey(id)) return _omni[id]!;
    if (id == omlxId || _linkedOmlx.containsKey(id)) {
      final pool = omlxEngine;
      if (pool == null) {
        throw const OmlxException('oMLX 未安装或未登记，没有可调用模型能力');
      }
      return pool;
    }
    return providerFor(id);
  }

  Future<SplashModelBinding> bindSplashModel(
    String id,
    String artifactId,
    Directory assembly,
  ) => _serial(() async {
    await _load();
    final provider = _splash[id];
    if (provider == null) throw const SplashEngineException('Splash 登记已变化');
    return provider.bindModel(artifactId, assembly);
  });

  LlamaEngine providerFor(String id) {
    final provider = _managed[id] ?? _linked[id];
    if (provider == null) throw const LlamaEngineException('引擎登记已变化');
    return provider;
  }

  List<EngineRun> runsFor(Iterable<String> artifactIds) {
    final ids = artifactIds.toSet();
    return [
      for (final entry in state.entries)
        if (entry.family != EngineFamily.omlx &&
            (RuntimeReleaseChannel.forId(entry.id) == null ||
                _linked.containsKey(entry.id) ||
                _splash.containsKey(entry.id)))
          for (final instance in runtimeFor(entry.id).runtimeInstances)
            if (ids.contains(instance.artifactId)) EngineRun(entry, instance),
    ];
  }

  Future<void> stopManaged() {
    if (_recycle != null) return _recycle!;
    _recycling = true;
    for (final cancellation in _runtimeReleaseCancellations.values) {
      cancellation.cancel();
    }
    final releaseOmlx = omlxEngine?.holdInstallationAdmission();
    final initial = _providers.toSet();
    for (final provider in initial) {
      _admissionReleases[provider] = provider.holdStartAdmission();
    }
    final errors = <Object>[];
    Future<void> stop(LlamaEngine provider) async {
      try {
        await provider.stopManaged();
      } catch (error) {
        errors.add(error);
      }
    }

    // Cancel accepted starts immediately, but keep admission held after each
    // provider finishes. Drain preaccepted catalog work before late enrollment.
    final stops = initial.map(stop).toList();
    final initialSplash = _splash.values.toSet();
    for (final provider in initialSplash) {
      _splashAdmissions[provider] = provider.holdStartAdmission();
      stops.add(
        provider.stopManaged().catchError((Object error) {
          errors.add(error);
        }),
      );
    }
    final initialOmni = _omni.values.toSet();
    for (final provider in initialOmni) {
      _admissionReleases[provider] = provider.holdStartAdmission();
      stops.add(
        provider.stopManaged().catchError((Object error) {
          errors.add(error);
        }),
      );
    }
    if (omlxEngine != null) {
      stops.add(
        omlxEngine!.stopManaged().catchError((Object error) {
          errors.add(error);
        }),
      );
    }
    final accepted = _operations;
    final operation = () async {
      await accepted;
      stops.addAll(_providers.where((p) => !initial.contains(p)).map(stop));
      for (final provider in _splash.values.where(
        (p) => !initialSplash.contains(p),
      )) {
        stops.add(
          provider.stopManaged().catchError((Object error) {
            errors.add(error);
          }),
        );
      }
      for (final provider in _omni.values.where(
        (p) => !initialOmni.contains(p),
      )) {
        stops.add(
          provider.stopManaged().catchError((Object error) {
            errors.add(error);
          }),
        );
      }
      await Future.wait(stops);
      if (errors.isNotEmpty) {
        throw LlamaEngineException('引擎回收未完成：${errors.join('; ')}');
      }
    }();
    _recycle = operation.whenComplete(() {
      releaseOmlx?.call();
      for (final release in _admissionReleases.values) {
        release();
      }
      _admissionReleases.clear();
      for (final release in _splashAdmissions.values) {
        release();
      }
      _splashAdmissions.clear();
      _recycling = false;
      _recycle = null;
    });
    return _recycle!;
  }

  void beginShutdown() {
    ++_runtimeIntent;
    _shuttingDown = true;
    cancelSourceBuild();
    for (final cancellation in _runtimeReleaseCancellations.values) {
      cancellation.cancel();
    }
    sourceBuilder?.cancelBuild();
    omlxEngine?.beginShutdown();
    for (final provider in _splash.values) {
      provider.beginShutdown();
    }
    for (final provider in _providers) {
      provider.beginShutdown();
    }
    for (final provider in _omni.values) {
      provider.beginShutdown();
    }
  }

  Future<void> shutdown() {
    if (_shutdown != null) return _shutdown!;
    beginShutdown();
    final operation = _drainAndStop();
    _shutdown = operation;
    // Keep admission permanently closed, but let failed owned cleanup retry.
    unawaited(
      operation.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          if (identical(_shutdown, operation)) _shutdown = null;
        },
      ),
    );
    return operation;
  }

  Future<void> _drainAndStop() async {
    final errors = <Object>[];
    try {
      await Future.wait(omniEncoders.values.map((e) => e.close()));
      await sourceBuilder?.close();
    } catch (error) {
      errors.add(error);
    }
    await _sourceOperation?.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    await _operations;
    await Future.wait([
      for (final channel in RuntimeReleaseChannel.values)
        if (_installations[channel.id] case final operation?)
          operation.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    ]);
    for (final provider in _splash.values) {
      try {
        await provider.shutdown();
      } catch (error) {
        errors.add(error);
      }
    }
    for (final provider in _providers) {
      try {
        await provider.shutdown();
      } catch (error) {
        errors.add(error);
      }
    }
    for (final provider in _omni.values) {
      try {
        await provider.shutdown();
      } catch (error) {
        errors.add(error);
      }
    }
    try {
      await omlxEngine?.shutdown();
    } catch (error) {
      errors.add(error);
    }
    if (errors.isNotEmpty) throw StateError('引擎管理器退出未完成：${errors.join('; ')}');
  }

  void _publishDownload() {
    if (!_downloadChanges.isClosed) _downloadChanges.add(null);
  }

  void _publish() {
    _publishDownload();
    if (!_changes.isClosed) _changes.add(state);
  }

  void close() {
    for (final encoder in omniEncoders.values) {
      unawaited(encoder.close());
    }
    unawaited(_sourceSubscription?.cancel());
    for (final subscription in _splashSubscriptionsById.values) {
      unawaited(subscription.cancel());
    }
    _splashSubscriptionsById.clear();
    for (final provider in _splash.values) {
      unawaited(provider.close());
    }
    _omlxTicks?.cancel();
    _downloadChanges.close();
    _omlxSubscription?.cancel();
    omlxEngine?.close();
    for (final subscription in _subscriptions) {
      subscription.cancel();
    }
    for (final subscription in _linkedSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    _linkedSubscriptions.clear();
    for (final provider in _linked.values) {
      provider.close();
    }
    for (final subscription in _omniSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    _omniSubscriptions.clear();
    for (final provider in _omni.values) {
      provider.close();
    }
    _changes.close();
  }
}
