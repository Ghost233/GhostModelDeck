import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../storage/application_configuration.dart';
import '../benchmarks/benchmark_game_work.dart';
import '../benchmarks/benchmark_resources.dart';
import '../benchmarks/benchmark_run_store.dart';
import '../benchmarks/benchmark_runner.dart';
import '../gateway/council.dart';
import '../gateway/council_mcp.dart';
import '../storage/download_preferences.dart';
import '../storage/download_task_controller.dart';
import '../engines/engine_catalog.dart';
import '../engines/engine_source_build.dart';
import '../storage/hf_model_browser.dart';
import '../gateway/jev_playground.dart';
import '../engines/launch_instances.dart';
import '../storage/library_directory_settings.dart';
import '../engines/llama_engine.dart';
import '../engines/managed_engine_release.dart';
import 'manager_lifecycle.dart';
import '../storage/model_downloader.dart';
import '../storage/model_library.dart';
import '../gateway/model_routers.dart';
import '../storage/model_use_registry.dart';
import '../platform/native_bridge.dart';
import '../engines/omlx_engine.dart';
import '../gateway/prefill_operation_ledger.dart';
import '../gateway/public_gateway.dart';
import '../gateway/public_model_names.dart';
import '../gateway/public_prefill_route.dart';
import '../gateway/public_prefill_service.dart';
import 'runtime_autostart.dart';
import '../platform/sdk_service.dart';
import '../ui/software_update_pane.dart';
import 'update_checker.dart';
import 'update_download_service.dart';
import 'version_status_bridge.dart';

/// Top-level pages in the desktop workspace `IndexedStack` order.
enum AppPage {
  modelSearch,
  downloadTasks,
  library,
  engines,
  settings,
  council,
  mcp,
  jevPlayground,
  llmPlayground,
  benchmark,
  embedding,
  instances,
  runtimeMonitor,
  modelConnections,
  modelRouters,
}

/// Composition root, navigation state, and lifecycle controller for the app shell.
class AppShellController extends ChangeNotifier {
  AppShellController({
    this.native = const NativeBridge(),
    LibraryDirectorySettings? settings,
    DownloadPreferences? preferences,
    StartupModelSet? startupSet,
    void Function(int code)? onExit,
  }) : _settings = settings ?? LibraryDirectorySettings.user(),
       _preferences = preferences ?? DownloadPreferences.user(),
       _startupSet = startupSet ?? StartupModelSet.user(),
       _onExit = onExit ?? exit {
    _browser = HfModelBrowser(
      cacheDirectory: Directory('${_settings.file.parent.path}/hf-cache'),
    );
    _downloads = DownloadTaskController(
      downloader: _downloader,
      preferences: _preferences,
    );
    _useRegistry = ModelUseRegistry(_library);
    _officialEngine = LlamaEngine(
      library: _library,
      installationDirectory: Directory(
        '${_settings.file.parent.path}/engines/llama.cpp',
      ),
      useRegistry: _useRegistry,
      release: mainlineLlamaRelease,
      installationId: EngineCatalog.officialId,
    );
    _omlxEngine = OmlxEngine(
      library: _library,
      useRegistry: _useRegistry,
      installationDirectory: Directory(
        '${_settings.file.parent.path}/engines/omlx',
      ),
    );
    _engines = EngineCatalog(
      runtimeEnabled: false,
      onRuntimeOpened: () => _autostart.startSelected(),
      onRuntimeClosing: () => _benchmarks.cancel(),
      library: _library,
      officialEngine: _officialEngine,
      releaseClient: ManagedEngineReleaseClient(),
      omlxEngine: _omlxEngine,
      useRegistry: _useRegistry,
      registryFile: File('${_settings.file.parent.path}/engines.json'),
      sourceBuilder: EngineSourceBuilder(
        Directory('${_settings.file.parent.path}/engines/source'),
      ),
    );
    _instances = LaunchInstances(
      catalog: _engines,
      file: File('${_settings.file.parent.path}/launch-instances.json'),
      names: _publicNames,
    );
    _autostart = RuntimeAutostart(
      instances: _instances,
      settings: _startupSet,
      prepare: prepareInstanceResources,
    );
    _modelRouters = ModelRouters(
      file: File('${_settings.file.parent.path}/model-routers.json'),
      instances: _instances,
      loadNames: () => _council.models.load(),
    );
    _council = CouncilController(
      catalog: _engines,
      modelRegistryFile: File('${_settings.file.parent.path}/jev_models.json'),
      scenarioRegistryFile: File(
        '${_settings.file.parent.path}/model-scenarios.json',
      ),
      publicNames: _publicNames,
      launchInstances: _instances,
      modelRouters: _modelRouters,
    );
    _mcp = CouncilMcpServer(controller: _council);
    _publicRoutes = PublicModelRoutes(
      library: _library,
      instances: _instances,
      scenarios: _council.scenarios,
      modelRouters: _modelRouters,
      runtimes: [_officialEngine, _omlxEngine],
      runtimeSources: () => _engines.runtimes.toList(),
      registryFile: File('${_settings.file.parent.path}/public_models.json'),
    );
    _publicGateway = PublicGatewayServer(
      routes: _publicRoutes,
      jevModels: _council.models,
      prefillServiceFactory: () async {
        final ledger = await PrefillOperationLedger.open(
          File('${_settings.file.parent.path}/prefill-operations.json'),
        );
        try {
          final resolver = PublicPrefillRouteResolver(
            routes: _publicRoutes,
            ledger: ledger,
            jevModels: _council.models,
          );
          return PublicPrefillService(
            ledger: ledger,
            resolve: resolver.resolve,
            resolveCancellable: resolver.resolve,
            enabled: true,
          );
        } catch (_) {
          await ledger.close();
          rethrow;
        }
      },
    );
    _benchmarkResources = BenchmarkResources(
      Directory('${_settings.file.parent.path}/benchmark-cache'),
    );
    _benchmarkGameWork = BenchmarkGameWork(
      Directory('${_settings.file.parent.path}/benchmark-game-cache'),
    );
    _benchmarks = BenchmarkRunner(
      requireRuntimeEnabled: _engines.requireRuntimeEnabled,
      client: JevPlayground(gateway: _publicGateway, mcp: _mcp),
      store: BenchmarkRunStore(
        directory: Directory('${_settings.file.parent.path}/benchmark-runs'),
      ),
      models: _council.models,
    );
    // #28 版本状况桥：与设置页共用 UpdateChecker 查询；当前版本读取包信息
    // 缓存值，未就绪时桥如实按查询失败回报。
    _versionStatusBridge = VersionStatusBridge(
      currentVersion: () => _appVersion,
      checkForUpdates: (version) =>
          UpdateChecker(currentVersion: version).check(),
    );
    _launcherService = LauncherInferenceService(
      library: _library,
      engines: _engines,
      gateway: _publicGateway,
      mcp: _mcp,
      startupSet: _startupSet,
      instances: _instances,
      // 窗口激活最小原生 seam；原生窗口行为验证属 #19 范围。原生未实现时
      // MissingPluginException 真实上抛，不假装窗口已激活。
      onOpenWindow: native.activateMainWindow,
      onSetEntryManaged: native.setEntryManaged,
      onVersionStatus: _versionStatusBridge.query,
      prepareResources: prepareInstanceResources,
    );
    _lifecycle = ManagerLifecycle(
      instances: _instances,
      modelRouters: _modelRouters,
      startupSet: _startupSet,
      council: _council,
      mcp: _mcp,
      engines: _engines,
      downloader: _downloader,
      gateway: _publicGateway,
      launcher: _launcherService,
      benchmarks: _benchmarks,
      benchmarkResources: _benchmarkResources,
      benchmarkGameWork: _benchmarkGameWork,
    );
  }

  final NativeBridge native;
  final LibraryDirectorySettings _settings;
  final DownloadPreferences _preferences;
  final _downloader = ModelDownloader();
  final _library = ModelLibrary();
  late final HfModelBrowser _browser;
  late final DownloadTaskController _downloads;
  late final ModelUseRegistry _useRegistry;
  late final LlamaEngine _officialEngine;
  late final OmlxEngine _omlxEngine;
  late final EngineCatalog _engines;
  late final LaunchInstances _instances;
  late final ModelRouters _modelRouters;
  final _publicNames = PublicModelNames();
  String? _instanceArtifact;
  late final CouncilController _council;
  late final CouncilMcpServer _mcp;
  late final PublicModelRoutes _publicRoutes;
  late final PublicGatewayServer _publicGateway;
  late final BenchmarkResources _benchmarkResources;
  late final BenchmarkGameWork _benchmarkGameWork;
  late final BenchmarkRunner _benchmarks;
  final StartupModelSet _startupSet;
  final void Function(int code) _onExit;
  late final RuntimeAutostart _autostart;
  late final LauncherInferenceService _launcherService;
  late final ManagerLifecycle _lifecycle;
  late final VersionStatusBridge _versionStatusBridge;

  String? _libraryPath;
  List<String> _libraryPaths = [];
  String? _settingsError;
  String? _appVersion;
  bool _loadingSettings = false;
  bool _shuttingDown = false;
  bool _launcherConnected = false;
  bool _disposed = false;
  final _signalSubscriptions = <StreamSubscription<ProcessSignal>>[];

  AppPage _page = AppPage.modelSearch;
  AppPage _enginePage = AppPage.modelSearch;
  AppPage _playgroundPage = AppPage.llmPlayground;
  AppPage _jevPage = AppPage.jevPlayground;
  int _workspaceTabIndex = 0;
  int _capabilityTabIndex = 0;
  final _openedPages = <AppPage>{AppPage.modelSearch};

  DownloadPreferences get preferences => _preferences;
  ModelLibrary get library => _library;
  HfModelBrowser get browser => _browser;
  DownloadTaskController get downloads => _downloads;
  EngineCatalog get engines => _engines;
  LaunchInstances get instances => _instances;
  ModelRouters get modelRouters => _modelRouters;
  CouncilController get council => _council;
  CouncilMcpServer get mcp => _mcp;
  PublicModelRoutes get publicRoutes => _publicRoutes;
  PublicGatewayServer get publicGateway => _publicGateway;
  BenchmarkResources get benchmarkResources => _benchmarkResources;
  BenchmarkGameWork get benchmarkGameWork => _benchmarkGameWork;
  BenchmarkRunner get benchmarks => _benchmarks;
  StartupModelSet get startupSet => _startupSet;

  String? get libraryPath => _libraryPath;
  List<String> get libraryPaths => _libraryPaths;
  String? get settingsError => _settingsError;
  String? get instanceArtifact => _instanceArtifact;
  AppPage get page => _page;
  int get workspaceTabIndex => _workspaceTabIndex;
  int get capabilityTabIndex => _capabilityTabIndex;

  bool isPageOpened(AppPage target) => _openedPages.contains(target);

  void start() {
    native.setPrepareToQuitHandler(_shutDownServices);
    _watchTerminationSignals();
    unawaited(loadSettings());
    unawaited(_loadAppVersion());
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<List<String>> _shutDownServices() async {
    _shuttingDown = true;
    final failures = <String>[];
    try {
      await _lifecycle.shutdown();
    } catch (error) {
      failures.add('服务收尾：$error');
    }
    return failures;
  }

  void _watchTerminationSignals() {
    for (final signal in [ProcessSignal.sigterm, ProcessSignal.sigint]) {
      try {
        _signalSubscriptions.add(
          signal.watch().listen((_) => unawaited(_quitForSignal())),
        );
      } on Object {
        // 当前平台或测试环境不支持监听该信号。
      }
    }
  }

  Future<void> _quitForSignal() async {
    if (_shuttingDown) return;
    final failures = await _shutDownServices();
    _onExit(failures.isEmpty ? 0 : 1);
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (_disposed) return;
      _appVersion = info.version;
      _notify();
    } catch (_) {}
  }

  SoftwareUpdateConfig? softwareUpdateConfig() {
    final version = _appVersion;
    if (version == null) return null;
    return SoftwareUpdateConfig(
      currentVersion: version,
      checkForUpdates: () => UpdateChecker(currentVersion: version).check(),
      downloadUpdate: (update, {onProgress, confirmBeforeInstall}) {
        final sha256 = update.sha256;
        if (sha256 == null) {
          return Future.value(const UpdateDownloadFailed('发布缺少校验摘要，无法安全下载'));
        }
        return UpdateDownloadService().downloadUpdate(
          source: update.downloadUrl,
          version: update.version,
          expectedSha256: sha256,
          expectedSizeBytes: update.sizeBytes,
          onProgress: onProgress,
          confirmBeforeInstall: confirmBeforeInstall,
        );
      },
    );
  }

  Future<void> loadSettings() async {
    if (_loadingSettings || _shuttingDown) return;
    _loadingSettings = true;
    if (_settingsError != null) {
      _settingsError = null;
      _notify();
    }
    try {
      await ApplicationConfiguration(directory: _settings.file.parent)
          .prepare();
      final directories = await _settings.loadDirectories();
      final path = directories.downloadPath;
      await _preferences.load();
      await _startupSet.load();
      await _instances.load();
      if (_disposed || _shuttingDown) return;
      unawaited(_mcp.start().catchError((Object _) {}));
      // Public and SDK discovery must not read the previous configuration.
      unawaited(_publicGateway.start().catchError((Object _) {}));
      if (!_launcherConnected) {
        _launcherConnected = true;
        _launcherService.connect();
      }
      _libraryPath = path;
      _libraryPaths = directories.libraryPaths;
      _settingsError = null;
      _notify();
      unawaited(
        _autostart.initialize().catchError((Object error) {
          if (_disposed) return;
          _settingsError = '自启动失败：$error';
          _notify();
        }),
      );
    } catch (error) {
      if (!_disposed) {
        _settingsError = '设置读取失败：$error';
        _notify();
      }
    } finally {
      _loadingSettings = false;
    }
  }

  void clearSettingsError() {
    if (_settingsError == null) return;
    _settingsError = null;
    _notify();
  }

  Future<void> prepareInstanceResources() =>
      _instances.prepareResources(_libraryPaths.map(Directory.new).toList());

  Future<String?> pickLibraryDirectory() => native.pickLibraryDirectory();

  Future<String?> pickEngineDirectory() => native.pickEngineDirectory();

  Future<String> saveDirectory(String path) async {
    final directories = await _settings.saveDirectories(
      ModelDirectories(
        downloadPath: path,
        libraryPaths: [..._libraryPaths, path],
      ),
    );
    final saved = directories.downloadPath;
    _libraryPath = saved;
    _libraryPaths = directories.libraryPaths;
    _settingsError = null;
    _notify();
    if (!_openedPages.contains(AppPage.library)) {
      await _library.scanPaths(directories.libraryPaths);
    }
    return saved;
  }

  Future<void> saveLibraryPaths(List<String> paths) async {
    final directories = await _settings.saveDirectories(
      ModelDirectories(downloadPath: _libraryPath!, libraryPaths: paths),
    );
    _libraryPaths = directories.libraryPaths;
    _notify();
    if (!_openedPages.contains(AppPage.library)) {
      await _library.scanPaths(directories.libraryPaths);
    }
  }

  void navigate(AppPage target) {
    _page = target;
    _openedPages.add(target);
    if ((target.index <= AppPage.mcp.index ||
            target.index >= AppPage.instances.index) &&
        target != AppPage.settings) {
      _enginePage = target;
      _workspaceTabIndex = 0;
    } else if (target.index >= AppPage.jevPlayground.index) {
      _playgroundPage = target;
      _capabilityTabIndex = switch (target) {
        AppPage.llmPlayground => 0,
        AppPage.embedding => 2,
        _ => 1,
      };
      if (target == AppPage.jevPlayground || target == AppPage.benchmark) {
        _jevPage = target;
      }
    }
    _notify();
  }

  void selectWorkspace(int index) {
    _workspaceTabIndex = index;
    _page = index == 0 ? _enginePage : _playgroundPage;
    _openedPages.add(_page);
    _notify();
  }

  void selectCapability(int index) {
    _capabilityTabIndex = index;
    _playgroundPage = switch (index) {
      0 => AppPage.llmPlayground,
      1 => _jevPage,
      _ => AppPage.embedding,
    };
    _page = _playgroundPage;
    _openedPages.add(_page);
    _notify();
  }

  void openCreateInstance(String artifactId) {
    _instanceArtifact = artifactId;
    navigate(AppPage.instances);
  }

  void clearInitialArtifact() {
    if (_instanceArtifact == null) return;
    _instanceArtifact = null;
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final subscription in _signalSubscriptions) {
      unawaited(subscription.cancel());
    }
    _signalSubscriptions.clear();
    native.clearHandler();
    // 只关闭 SDK 通信，不回收业务；明确退出的完整收尾走 ManagerLifecycle。
    unawaited(_launcherService.dispose().catchError((Object _) {}));
    _browser.close();
    unawaited(_benchmarks.close().catchError((Object _) {}));
    unawaited(_benchmarks.store.close().catchError((Object _) {}));
    unawaited(_benchmarkResources.close().catchError((Object _) {}));
    unawaited(_benchmarkGameWork.close().catchError((Object _) {}));
    // Explicit native shutdown awaits the original failure via ManagerLifecycle.
    unawaited(_downloader.close().catchError((Object _) {}));
    _mcp.close();
    _publicGateway.close();
    _publicRoutes.close();
    unawaited(_modelRouters.close().catchError((Object _) {}));
    unawaited(_instances.close().catchError((Object _) {}));
    unawaited(_startupSet.close().catchError((Object _) {}));
    unawaited(_council.close().catchError((Object _) {}));
    _engines.close();
    _officialEngine.close();
    _library.close();
    _preferences.dispose();
    super.dispose();
  }
}
