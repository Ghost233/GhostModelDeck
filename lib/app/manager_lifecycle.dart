import '../benchmarks/benchmark_game_work.dart';
import '../benchmarks/benchmark_resources.dart';
import '../benchmarks/benchmark_runner.dart';
import '../gateway/council.dart';
import '../gateway/council_mcp.dart';
import '../engines/engine_catalog.dart';
import '../storage/model_downloader.dart';
import '../gateway/model_routers.dart';
import '../gateway/public_gateway.dart';
import '../platform/sdk_service.dart';
import '../engines/launch_instances.dart';

enum ManagerLifecycleState { running, stopping, stopped, failed }

class ManagerLifecycle {
  ManagerLifecycle({
    required this.council,
    required this.mcp,
    required this.engines,
    required this.downloader,
    this.gateway,
    this.launcher,
    this.benchmarks,
    this.benchmarkResources,
    this.benchmarkGameWork,
    this.instances,
    this.modelRouters,
    this.startupSet,
  });
  final CouncilController council;
  final CouncilMcpServer mcp;
  final EngineCatalog engines;
  final ModelDownloader downloader;
  final PublicGatewayServer? gateway;
  final BenchmarkRunner? benchmarks;
  final BenchmarkResources? benchmarkResources;
  final BenchmarkGameWork? benchmarkGameWork;
  final LaunchInstances? instances;
  final ModelRouters? modelRouters;
  final StartupModelSet? startupSet;

  /// MacLauncher SDK 连接：仅明确退出时收尾（dispose 只关通信不回收业务）。
  final LauncherInferenceService? launcher;
  ManagerLifecycleState state = ManagerLifecycleState.running;
  String? error;
  Future<void>? _shutdown;
  bool _begun = false;
  final _completed = <String>{};
  final _early = <String, Future<void>>{};

  /// One attempt for this graph. A successful attempt is cached and shared by
  /// repeated calls. A failed attempt is forgotten, so a later quit retries
  /// only the steps that have not completed; it never grants the native shell
  /// permission to exit by itself.
  Future<void> shutdown() {
    final existing = _shutdown;
    if (existing != null) return existing;
    state = ManagerLifecycleState.stopping;
    error = null;
    if (!_begun) {
      _begun = true;
      for (final step in _earlySteps) {
        final started = step.$2();
        started.ignore();
        _early[step.$1] = started;
      }
      council.beginShutdown();
      instances?.beginShutdown();
      engines.beginShutdown();
      // 公开 API 先于引擎排空封入场并取消在途请求，不复制引擎许可逻辑。
      gateway?.beginShutdown();
      final downloads = downloader.close();
      downloads.ignore();
      _early['下载'] = downloads;
    }
    late final Future<void> attempt;
    attempt = _finish().catchError((Object failure, StackTrace stack) {
      if (identical(_shutdown, attempt)) _shutdown = null;
      Error.throwWithStackTrace(failure, stack);
    });
    return _shutdown = attempt;
  }

  List<(String, Future<void> Function())> get _earlySteps => [
    ('基准记录', () => benchmarks?.close() ?? Future<void>.value()),
    ('历史读取', () => benchmarks?.store.close() ?? Future<void>.value()),
    ('基准资源', () => benchmarkResources?.close() ?? Future<void>.value()),
    ('游戏资源', () => benchmarkGameWork?.close() ?? Future<void>.value()),
  ];

  Future<void> _finish() async {
    final failures = <String>[];
    final steps = <(String, Future<void> Function())>[
      ..._earlySteps,
      ('MCP', mcp.stop),
      ('公开 API', () => gateway?.stop() ?? Future<void>.value()),
      ('模型路由', () => modelRouters?.close() ?? Future<void>.value()),
      ('委员会', council.shutdown),
      ('引擎', engines.shutdown),
      ('实例配置', () => instances?.close() ?? Future<void>.value()),
      ('启动集合', () => startupSet?.close() ?? Future<void>.value()),
      // 业务全部收尾后才交还启动器入口并断开 SDK；SDK dispose 本身从不回收业务。
      ('启动器连接', () => launcher?.dispose() ?? Future<void>.value()),
      ('下载', downloader.close),
    ];
    for (final step in steps) {
      if (_completed.contains(step.$1)) continue;
      try {
        // The first attempt awaits the work started synchronously above.
        // Retries run the step again.
        await (_early.remove(step.$1) ?? step.$2());
        _completed.add(step.$1);
      } catch (failure) {
        failures.add('${step.$1}：$failure');
      }
    }
    if (failures.isNotEmpty) {
      state = ManagerLifecycleState.failed;
      error = failures.join('; ');
      throw StateError('退出收尾未完成：$error');
    }
    state = ManagerLifecycleState.stopped;
  }
}
