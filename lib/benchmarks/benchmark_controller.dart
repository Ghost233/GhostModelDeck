import 'dart:async';

import 'package:flutter/foundation.dart';

import 'benchmark_game_work.dart';
import 'benchmark_resources.dart';
import 'benchmark_run_store.dart';
import 'benchmark_runner.dart';
import '../gateway/jev_playground.dart';
import '../platform/native_bridge.dart';

/// Holds benchmark configuration, execution, history pagination, and file state.
class BenchmarkController extends ChangeNotifier {
  BenchmarkController({
    required this.resources,
    required this.runner,
    this.gameWork,
    this.native = const NativeBridge(),
  });

  final BenchmarkResources resources;
  final BenchmarkRunner runner;
  final BenchmarkGameWork? gameWork;
  final NativeBridge native;

  static const int pageSize = 20;
  static const Map<String, String> _questionNames = {
    'decidebench': 'DecideBench',
    'jeval': 'JEVal',
    'coherence': '一致性 JevBench',
    'adversarial': 'JevAdvBench',
  };

  late final StreamSubscription<BenchmarkRun> _subscription;
  late final StreamSubscription<BenchmarkResourceProgress?>
  _resourceSubscription;
  StreamSubscription<Map<String, Object?>>? _gameSubscription;

  List<JevDiscoveredModel> _targets = const [];
  String? _model;
  final _selected = <String>{};
  String _channelChoice = 'http';
  String _suiteChoice = 'decidebench';
  final _selectedSuites = <String>{'decidebench'};
  Map<String, Object?>? _suiteMetadata = BenchmarkResources.identity;
  bool _metadataLoading = false;
  String? _metadataError;
  int _evaluationIndex = 0;
  int _resultPage = 0;
  int _comparisonPage = 0;
  bool _discovering = true;
  bool _starting = false;
  BenchmarkRun? _record;
  List<BenchmarkRun> _history = const [];
  bool _historyLoading = true;
  String? _historyListError;
  String? _historyError;
  bool _viewingHistory = false;
  int _historySelection = 0;
  int _detail = 0;
  int _detailPage = 0;
  int _historyPage = 0;
  int _detailGeneration = 0;
  BenchmarkHistorySession? _historySession;
  // ignore: cancel_subscriptions -- cancelled in closeHistory()/dispose
  StreamSubscription<Object?>? _historyProgressSubscription;
  String? _historyOwnerId;
  bool _historyDetailsLoading = false;
  bool _detailLoading = false;
  List<Map<String, Object?>> _detailRows = const [];
  List<String> _sourceFiles = const [];
  int _sourcePage = 0;
  int _sourceSelection = 0;
  String? _exportedFile;
  String? _activeFilesId;
  List<String> _activeFiles = const [];
  int _filesGeneration = 0;
  bool _fileBusy = false;
  String? _fileStatus;
  String? _error;
  DecisionCancellation? _discoveryToken;
  bool _disposed = false;

  Map<String, String> get suiteNames => {
    ..._questionNames,
    if (gameWork != null) 'jevman': 'Jevman',
  };

  List<String> get batchSuites =>
      suiteNames.keys.where(_selectedSuites.contains).toList();
  bool get onlyGames =>
      batchSuites.length == 1 && batchSuites.single == 'jevman';
  Set<String> get selectedSuites => _selectedSuites;
  String get suiteChoice => _suiteChoice;
  String get channelChoice => _channelChoice;
  List<JevDiscoveredModel> get targets => _targets;
  String? get model => _model;
  Set<String> get selectedTargets => _selected;
  Map<String, Object?>? get suiteMetadata => _suiteMetadata;
  bool get metadataLoading => _metadataLoading;
  String? get metadataError => _metadataError;
  int get evaluationIndex => _evaluationIndex;
  int get resultPage => _resultPage;
  int get comparisonPage => _comparisonPage;
  bool get discovering => _discovering;
  BenchmarkRun? get record => _record;
  List<BenchmarkRun> get history => _history;
  bool get historyLoading => _historyLoading;
  String? get historyListError => _historyListError;
  String? get historyError => _historyError;
  int get historySelection => _historySelection;
  int get detail => _detail;
  int get detailPage => _detailPage;
  int get historyPage => _historyPage;
  BenchmarkHistorySession? get historySession => _historySession;
  String? get historyOwnerId => _historyOwnerId;
  bool get historyDetailsLoading => _historyDetailsLoading;
  bool get detailLoading => _detailLoading;
  List<Map<String, Object?>> get detailRows => _detailRows;
  List<String> get sourceFiles => _sourceFiles;
  int get sourcePage => _sourcePage;
  String? get exportedFile => _exportedFile;
  String? get activeFilesId => _activeFilesId;
  List<String> get activeFiles => _activeFiles;
  bool get fileBusy => _fileBusy;
  String? get fileStatus => _fileStatus;
  String? get error => _error;

  String suiteScale(String id) => switch (id) {
    'jevman' => '100 局',
    'jeval' => '11257 题',
    'coherence' => '10320 请求',
    'adversarial' => '11368 请求',
    _ => '400 题',
  };

  String get batchScale => batchSuites
      .map(
        (id) =>
            '${batchSuites.length > 1 ? '${suiteNames[id]} ' : ''}${suiteScale(id)}',
      )
      .join(' · ');

  bool get gameMode => _suiteChoice == 'jevman';
  String get fullScale => suiteScale(_suiteChoice);

  String get scaleDescription => switch (_suiteChoice) {
    'jevman' => '100 局 · 原局时限 300 秒 · 决策 2 秒 / warmup 30 秒',
    'jeval' => '11257 题 · 58 个原来源 · choice / noul / score',
    'coherence' => '10320 原冻结请求 · 12000 关系测试 · 240 案例 / 50 关系',
    'adversarial' => '11368 请求 · 812 干净题 / 9744 原扰动 / 812 重复控制',
    _ => '400 题 / 200 对 · 默认上游 JEV 示例模板',
  };

  List<JevPlaygroundMode> get _channels => switch (_channelChoice) {
    'mcp' => [JevPlaygroundMode.mcp],
    'both' => [JevPlaygroundMode.http, JevPlaygroundMode.mcp],
    _ => [JevPlaygroundMode.http],
  };

  BenchmarkResourceProgress? get progress => resources.progress;

  String get resourceStatus => gameMode
      ? _gameResourceStatus
      : switch (resources.status) {
          BenchmarkResourceStatus.idle => '固定原题尚未准备；开始时下载或重新核验缓存。',
          BenchmarkResourceStatus.preparing =>
            '资源准备中 · ${progress?.currentPath ?? '校验固定版本原题'}',
          BenchmarkResourceStatus.ready =>
            resources.suiteId == _suiteChoice
                ? '原题及摘要核验完成 · $fullScale；新批次会重新校验缓存。'
                : '此题集尚未重新核验；开始时校验固定版本原题缓存。',
          BenchmarkResourceStatus.cancelled => '资源准备已取消；未开始模型评测。',
          BenchmarkResourceStatus.failed =>
            '准备失败（未计入模型失败）：${resources.lastError}',
        };

  String get _gameResourceStatus => switch (gameWork?.status) {
    BenchmarkGamePreparationStatus.preparing =>
      '游戏资源准备中 · ${gameWork?.progress?.phase ?? "核验固定原版本"}',
    BenchmarkGamePreparationStatus.ready => '固定游戏及 Mac arm64 运行时摘要核验完成 · 100 局',
    BenchmarkGamePreparationStatus.cancelled => '游戏资源准备已取消；未开始模型评测。',
    BenchmarkGamePreparationStatus.failed =>
      '游戏准备失败（未计入模型失败）：${gameWork?.lastError}',
    _ => '固定游戏及 Mac arm64 运行时尚未准备；开始时下载或核验缓存。',
  };

  bool get preparing =>
      resources.preparing ||
      gameWork?.status == BenchmarkGamePreparationStatus.preparing;

  bool get busy => _starting || preparing || runner.running;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void start() {
    _record = runner.current;
    if (runner.selectedSuiteIds.isNotEmpty) {
      _selectedSuites
        ..clear()
        ..addAll(runner.selectedSuiteIds);
    }
    final activeSuite =
        gameWork?.status == BenchmarkGamePreparationStatus.preparing
        ? 'jevman'
        : resources.preparing
        ? resources.suiteId
        : _record?.suite['id'];
    if (activeSuite is String && suiteNames.containsKey(activeSuite)) {
      _suiteChoice = activeSuite;
      if (activeSuite != 'decidebench') {
        unawaited(loadSuiteMetadata(activeSuite));
      }
    }
    _resourceSubscription = resources.changes.listen((_) {
      _notify();
      if (!resources.preparing) unawaited(loadSourceFiles());
    });
    _gameSubscription = gameWork?.changes.listen((_) => _notify());
    _subscription = runner.changes.listen((record) {
      if (_disposed) return;
      if (!_viewingHistory) {
        _record = record;
        _notify();
      }
      if (!_viewingHistory &&
          _historySession == null &&
          _activeFilesId != record.id) {
        unawaited(_loadActiveFiles(record));
      }
      if (record.status != BenchmarkRunStatus.running) {
        unawaited(loadHistory());
        if (!_viewingHistory && _historyOwnerId != record.id) {
          unawaited(viewRun(record));
        }
      }
    });
    unawaited(discover());
    unawaited(loadHistory());
    unawaited(loadSourceFiles());
    if (_record != null && _record!.status == BenchmarkRunStatus.running) {
      unawaited(_loadActiveFiles(_record!));
    }
    if (_record != null && _record!.status != BenchmarkRunStatus.running) {
      unawaited(viewRun(_record!));
    }
  }

  void notifyUiChanged() => _notify();

  void toggleSuite(String key, bool selected) {
    if (selected) {
      _selectedSuites.add(key);
    } else {
      _selectedSuites.remove(key);
    }
    _notify();
  }

  void selectSuiteChoice(String id) {
    _suiteChoice = id;
    _sourceFiles = const [];
    _sourcePage = 0;
    _notify();
    unawaited(loadSuiteMetadata(id));
  }

  void setSourcePage(int page) {
    _sourcePage = page;
    _notify();
  }

  void setHistoryPage(int page) {
    _historyPage = page;
    _notify();
  }

  void setChannelChoice(String value) {
    _channelChoice = value;
    _notify();
    unawaited(discover());
  }

  void selectSingleModel(String? model) {
    _model = model;
    _selected.clear();
    if (model != null) _selected.add(model);
    _notify();
  }

  void toggleSelectedModel(String id, bool selected) {
    if (selected) {
      _selected.add(id);
    } else {
      _selected.remove(id);
    }
    _notify();
  }

  void setResultPage(int page) {
    _resultPage = page;
    _notify();
  }

  void setComparisonPage(int page) {
    _comparisonPage = page;
    _notify();
  }

  void selectEvaluationIndex(int index) {
    _evaluationIndex = index;
    _detail = 0;
    _detailPage = 0;
    _detailGeneration++;
    _detailRows = const [];
    _notify();
  }

  Future<void> loadSuiteMetadata(String id) async {
    if (id == 'decidebench') {
      _suiteMetadata = BenchmarkResources.identity;
      _metadataLoading = false;
      _metadataError = null;
      _notify();
      unawaited(loadSourceFiles());
      return;
    }
    _suiteMetadata = null;
    _metadataLoading = true;
    _metadataError = null;
    _notify();
    try {
      final metadata = await BenchmarkResources.questionManifest(id);
      if (!_disposed && _suiteChoice == id) {
        _suiteMetadata = metadata;
        _notify();
        unawaited(loadSourceFiles());
      }
    } catch (error) {
      if (!_disposed && _suiteChoice == id) {
        _metadataError = '无法读取固定题源元信息：$error';
        _notify();
      }
    } finally {
      if (!_disposed && _suiteChoice == id) {
        _metadataLoading = false;
        _notify();
      }
    }
  }

  Future<void> discover() async {
    _discoveryToken?.cancel();
    final token = DecisionCancellation();
    _discoveryToken = token;
    _discovering = true;
    _error = null;
    _notify();
    try {
      List<JevDiscoveredModel>? targets;
      for (final channel in _channels) {
        final found = await runner.targets(
          channel: channel,
          cancellation: token,
        );
        targets = targets == null
            ? found
            : targets
                  .where(
                    (target) => !runner.client.discoveryExcludesTarget(
                      channel,
                      found,
                      target.id,
                      source: target.source,
                    ),
                  )
                  .toList();
      }
      if (!_disposed && identical(token, _discoveryToken)) {
        _targets = targets ?? const [];
        _selected.removeWhere(
          (name) => !_targets.any((target) => target.id == name),
        );
        if (!_targets.any((target) => target.id == _model)) _model = null;
        _notify();
      }
    } catch (error) {
      if (!_disposed && identical(token, _discoveryToken)) {
        _targets = const [];
        _model = null;
        _selected.clear();
        _error = '所选公开通道发现失败：$error';
        _notify();
      }
    } finally {
      if (!_disposed && identical(token, _discoveryToken)) {
        _discovering = false;
        _discoveryToken = null;
        _notify();
      }
    }
  }

  Future<void> startRun(Duration? deadlineInput) async {
    final names = _selected.toList();
    final suiteIds = batchSuites;
    final channels = _channels;
    final deadline = onlyGames ? const Duration(seconds: 2) : deadlineInput;
    if (busy || names.isEmpty || suiteIds.isEmpty || deadline == null) return;
    _starting = true;
    _error = null;
    _historySelection++;
    _viewingHistory = false;
    _record = null;
    _fileStatus = null;
    _detail = 0;
    _evaluationIndex = 0;
    _resultPage = 0;
    _comparisonPage = 0;
    _detailPage = 0;
    _exportedFile = null;
    _activeFilesId = null;
    _activeFiles = const [];
    _filesGeneration++;
    _notify();
    unawaited(
      closeHistory().catchError((Object error) {
        if (!_disposed) {
          _historyError = '历史读取收尾失败：$error';
          _notify();
        }
      }),
    );
    try {
      await runner.runSelected(
        suiteIds: suiteIds,
        resources: resources,
        gameWork: gameWork,
        modelNames: names,
        channels: channels,
        timeout: deadline,
      );
    } on BenchmarkResourceCancelled {
      // The resource owner publishes its terminal cancellation to every page.
    } catch (error) {
      if (!_disposed) {
        _error =
            resources.status == BenchmarkResourceStatus.failed ||
                gameWork?.status == BenchmarkGamePreparationStatus.failed
            ? '无法开始准备：$error'
            : '评测失败：$error';
        _notify();
      }
    } finally {
      if (!_disposed) {
        _starting = false;
        _notify();
      }
    }
  }

  Future<void> loadHistory() async {
    try {
      final history = await runner.store.list();
      final corrupt = history.where((r) => r.isCorrupt).toList();
      if (!_disposed) {
        _history = history;
        _historyListError = corrupt.isEmpty
            ? null
            : '历史读取失败：发现 ${corrupt.length} 条损坏记录（${corrupt.first.corruptionMessage}）';
        final lastPage = history.isEmpty ? 0 : (history.length - 1) ~/ pageSize;
        if (_historyPage > lastPage) _historyPage = lastPage;
        _notify();
      }
    } catch (error) {
      if (!_disposed) {
        _historyListError = '历史读取失败：$error';
        _notify();
      }
    } finally {
      if (!_disposed) {
        _historyLoading = false;
        _notify();
      }
    }
  }

  Future<void> deleteCorrupt(String id) async {
    if (_fileBusy) return;
    _fileBusy = true;
    _fileStatus = null;
    _notify();
    try {
      if (_historyOwnerId == id) {
        await closeHistory();
      }
      await runner.store.deleteCorrupt(id);
      if (!_disposed) {
        _fileStatus = '已删除损坏记录：$id';
        _notify();
      }
      await loadHistory();
    } catch (error) {
      if (!_disposed) {
        _fileStatus = '删除失败：$error';
        _notify();
      }
    } finally {
      if (!_disposed) {
        _fileBusy = false;
        _notify();
      }
    }
  }

  Future<void> viewRun(BenchmarkRun selected) async {
    final selection = ++_historySelection;
    if (selected.isCorrupt) {
      await closeHistory();
      if (!_disposed && selection == _historySelection) {
        _viewingHistory = false;
        _record = null;
        _historyDetailsLoading = false;
        _historyError = selected.corruptionMessage;
        _notify();
      }
      return;
    }
    try {
      final closing = closeHistory();
      if (!_disposed && selection == _historySelection) {
        _viewingHistory = true;
        _record = null;
        _historyDetailsLoading = true;
        _historyError = null;
        _notify();
      }
      await closing;
    } catch (error) {
      if (!_disposed && selection == _historySelection) {
        _historyDetailsLoading = false;
        _historyError = '历史读取收尾失败：$error';
        _notify();
      }
      return;
    }
    if (_disposed || selection != _historySelection) {
      return;
    }
    final active = runner.current;
    if (active != null &&
        runner.running &&
        active.status == BenchmarkRunStatus.running &&
        active.id == selected.id) {
      _viewingHistory = false;
      _record = active;
      _historyDetailsLoading = false;
      _historyError = null;
      _detail = 0;
      _detailPage = 0;
      _evaluationIndex = 0;
      _notify();
      if (_activeFilesId != active.id || _activeFiles.isEmpty) {
        unawaited(_loadActiveFiles(active));
      }
      return;
    }
    final session = runner.store.openHistory(selected.id);
    _historySession = session;
    _historyOwnerId = selected.id;
    _viewingHistory = true;
    _record = null;
    _historyDetailsLoading = true;
    _historyError = null;
    _detail = 0;
    _detailPage = 0;
    _evaluationIndex = 0;
    _fileStatus = null;
    _notify();
    _historyProgressSubscription = session.changes.listen((_) {
      if (!_disposed && selection == _historySelection) _notify();
    });
    try {
      final record = await session.ready;
      if (!_disposed && selection == _historySelection) {
        _record = record;
        _historyDetailsLoading = false;
        _detail = 0;
        _evaluationIndex = 0;
        _fileStatus = null;
        _historyError = null;
        _notify();
      }
    } catch (error) {
      if (!_disposed && selection == _historySelection) {
        _historyDetailsLoading = false;
        _historyError = '记录读取失败：$error';
        _notify();
      }
    }
  }

  Future<void> closeHistory() async {
    final session = _historySession;
    final subscription = _historyProgressSubscription;
    _historySession = null;
    _historyProgressSubscription = null;
    _historyOwnerId = null;
    _historyDetailsLoading = false;
    _detailGeneration++;
    _filesGeneration++;
    _detailLoading = false;
    _detailRows = const [];
    await subscription?.cancel();
    await session?.close();
  }

  Future<void> _loadActiveFiles(BenchmarkRun record) async {
    final generation = ++_filesGeneration;
    final selection = _historySelection;
    _activeFilesId = record.id;
    _activeFiles = const [];
    try {
      final files = await runner.store.recordFilePaths(record.id);
      if (!_disposed &&
          generation == _filesGeneration &&
          selection == _historySelection &&
          !_viewingHistory &&
          _historySession == null &&
          _record?.id == record.id) {
        _activeFiles = files;
        _notify();
      }
    } catch (error) {
      if (!_disposed &&
          generation == _filesGeneration &&
          selection == _historySelection) {
        _fileStatus = '评测文件地址读取失败：$error';
        _notify();
      }
    }
  }

  BenchmarkRun? get _evaluation {
    final record = _record;
    if (record == null) return null;
    if (!record.isBatch) return record;
    return record.evaluations[_evaluationIndex.clamp(
      0,
      record.evaluations.length - 1,
    )];
  }

  Future<void> selectDetail(int value, {int page = 0}) async {
    final generation = ++_detailGeneration;
    final selection = _historySelection;
    _detail = value;
    _detailPage = page;
    _detailRows = const [];
    _detailLoading = value != 0 && _historySession != null;
    _notify();
    final record = _evaluation;
    final session = _historySession;
    if (record == null || session == null || value == 0) return;
    try {
      final rows = value == 1
          ? await session.items(
              evaluationId: record.id,
              offset: page * pageSize,
            )
          : record.isGameRun
          ? await session.warmupCalls(
              evaluationId: record.id,
              offset: page * pageSize,
            )
          : await session.groups(
              evaluationId: record.id,
              offset: page * pageSize,
            );
      if (!_disposed &&
          selection == _historySelection &&
          generation == _detailGeneration) {
        _detailRows = rows;
        _detailLoading = false;
        _notify();
      }
    } catch (error) {
      if (!_disposed &&
          selection == _historySelection &&
          generation == _detailGeneration) {
        _detailLoading = false;
        _historyError = '明细读取失败：$error';
        _notify();
      }
    }
  }

  bool beginFileAction() {
    final record = _record;
    if (_fileBusy ||
        record == null ||
        record.status == BenchmarkRunStatus.running) {
      return false;
    }
    _fileBusy = true;
    _fileStatus = null;
    _notify();
    return true;
  }

  void endFileAction() {
    if (_disposed) return;
    _fileBusy = false;
    _notify();
  }

  Future<void> exportRecord(String recordId, String destination) async {
    try {
      await runner.store.exportToPath(recordId, destination);
      if (!_disposed) {
        _fileStatus = '已导出：$destination';
        _exportedFile = destination;
        _notify();
      }
    } catch (error) {
      if (!_disposed) {
        _fileStatus = '导出失败：$error';
        _notify();
      }
    }
  }

  Future<void> deleteRecord(String recordId) async {
    try {
      await closeHistory();
      await runner.store.delete(recordId);
      if (!_disposed) {
        _record = null;
        _viewingHistory = false;
        _fileStatus = '已删除本批记录';
        _notify();
      }
      await loadHistory();
    } catch (error) {
      if (!_disposed) {
        _fileStatus = '删除失败：$error';
        _notify();
      }
    }
  }

  void setFileError(String message) {
    if (_disposed) return;
    _fileStatus = message;
    _notify();
  }

  String recordFilePathFor(BenchmarkRun owner) =>
      runner.store.recordFilePathFor(owner.id);

  Future<void> loadSourceFiles() async {
    final selection = ++_sourceSelection;
    final id = _suiteChoice;
    final metadata = _suiteMetadata;
    if (metadata == null) return;
    final files = [...await resources.sourceFilePaths(id, metadata)];
    if (id == 'jevman' && gameWork != null) {
      files.addAll(await gameWork!.sourceFilePaths());
    }
    if (!_disposed &&
        id == _suiteChoice &&
        selection == _sourceSelection &&
        identical(metadata, _suiteMetadata)) {
      _sourceFiles = files;
      _sourcePage = 0;
      _notify();
    }
  }

  Future<void> reveal(String path) async {
    try {
      await native.revealInFinder(path);
    } catch (error) {
      if (!_disposed) {
        _fileStatus = 'Finder 定位失败：$error';
        _notify();
      }
    }
  }

  Future<Map<String, Object?>?> loadGameForReplay(
    BenchmarkRun record,
    String id,
  ) async {
    final selection = _historySelection;
    try {
      final session = _historySession;
      final game = session == null
          ? record.items.singleWhere((row) => row['id'] == id)
          : await session.game(evaluationId: record.id, gameId: id);
      if (!_disposed && selection == _historySelection) {
        return game;
      }
    } catch (error) {
      if (!_disposed && selection == _historySelection) {
        _fileStatus = '回放读取失败：$error';
        _notify();
      }
    }
    return null;
  }

  void cancelRun() {
    runner.cancel();
    if (gameWork?.status == BenchmarkGamePreparationStatus.preparing) {
      gameWork!.cancelPreparation();
    } else if (preparing) {
      resources.cancelPreparation();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _discoveryToken?.cancel();
    unawaited(_subscription.cancel());
    unawaited(_resourceSubscription.cancel());
    unawaited(_gameSubscription?.cancel());
    unawaited(
      closeHistory().catchError((Object error, StackTrace stack) {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stack,
            context: ErrorDescription('关闭历史分页读取'),
          ),
        );
      }),
    );
    super.dispose();
  }
}
