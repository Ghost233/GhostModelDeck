import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'benchmark_game_record.dart';
import '../gateway/decision_protocol.dart';
import '../gateway/jev_debug.dart';
import '../gateway/jev_models.dart';
import '../gateway/jev_playground.dart';

part 'benchmark_history_reader.dart';

enum BenchmarkRunStatus {
  running,
  completed,
  failed,
  cancelled,
  interrupted,
  targetUnavailable,
}

/// One immutable session or historical snapshot. It never starts inference.
class BenchmarkRun {
  factory BenchmarkRun.fromJson(Map<String, Object?> value) {
    if (value['schema_version'] == 2 ||
        value['schema_version'] == 4 ||
        value['schema_version'] == 6 ||
        value['schema_version'] == 7) {
      return _batchFromJson(value);
    }
    if (value['schema_version'] == 3) return _questionFromJson(value);
    if (value['schema_version'] == 5) return _gameFromJson(value);
    if (value['schema_version'] != 1 ||
        !_validId(value['id']) ||
        value['model'] is! String ||
        (value['model'] as String).isEmpty ||
        !const {'native', 'council'}.contains(value['source']) ||
        !const {'http', 'mcp'}.contains(value['channel']) ||
        !BenchmarkRunStatus.values.any((s) => s.name == value['status']) ||
        value['timeout_us'] is! int ||
        (value['timeout_us'] as int) <= 0 ||
        !_validDate(value['created_at']) ||
        value['finished_at'] != null && !_validDate(value['finished_at']) ||
        value['suite'] is! Map ||
        value['identity'] is! Map ||
        value['summary'] is! Map ||
        value['items'] is! List ||
        value['groups'] is! List) {
      throw const FormatException('评测记录身份、状态或期限无效');
    }
    final summary = value['summary'] as Map;
    final attempted = summary['attempted'];
    if (attempted is! int ||
        attempted < 0 ||
        attempted > 400 ||
        summary['complete'] is! bool ||
        summary['error'] != null && summary['error'] is! String) {
      throw const FormatException('评测摘要进度、完成状态或错误说明无效');
    }
    for (final key in const [
      'expected',
      'expected_pairs',
      'missing',
      'valid',
      'failures',
      'timeouts',
      'client_timeouts',
      'server_timeouts',
      'probability_coverage',
      'unusable',
      'correct',
      'pairs_correct',
    ]) {
      if (summary.containsKey(key) &&
          (summary[key] is! int || (summary[key] as int) < 0)) {
        throw FormatException('评测摘要计数无效：$key');
      }
    }
    for (final key in const [
      'accuracy',
      'pair_accuracy',
      'brier',
      'ece',
      'latency_success_p50_ms',
      'latency_success_p95_ms',
    ]) {
      final metric = summary[key];
      if (metric != null &&
          (metric is! num || !metric.isFinite || metric < 0)) {
        throw FormatException('评测摘要数字无效：$key');
      }
    }
    final ids = <String>{};
    for (final item in value['items'] as List) {
      if (item is! Map ||
          item['id'] is! String ||
          !ids.add(item['id'] as String) ||
          item['pair_id'] is! String ||
          item['gold'] is! String ||
          item['category'] is! String ||
          item['difficulty'] is! String ||
          item['status'] is! String ||
          item['prediction'] != null && item['prediction'] is! String ||
          item['elapsed_us'] is! int ||
          (item['elapsed_us'] as int) < 0 ||
          item['error'] != null && item['error'] is! String) {
        throw const FormatException('评测逐题记录无效');
      }
      final request = item['request'];
      _validateRequest(request, item['request_json'], value['model'] as String);
      final result = item['result'];
      if (result != null) {
        _validateResult(
          result,
          model: value['model'] as String,
          expectedRequest: request,
          channel: value['channel'] as String,
        );
      }
    }
    for (final group in value['groups'] as List) {
      if (group is! Map ||
          group['pair_id'] is! String ||
          group['members'] is! List ||
          (group['members'] as List).any((id) => id is! String) ||
          group['attempted'] is! int ||
          group['complete'] is! bool ||
          group['correct'] is! bool) {
        throw const FormatException('评测成对记录无效');
      }
    }
    // External records establish known task roles only after schema checks.
    return BenchmarkRun._(
      sealDebugJson(value, projection: JevDebugProjection.benchmarkRun),
    );
  }
  factory BenchmarkRun.batch({
    required String id,
    required DateTime createdAt,
    required BenchmarkRunStatus status,
    required List<BenchmarkRun> evaluations,
  }) {
    if (evaluations.isEmpty || evaluations.any((run) => run.isBatch)) {
      throw const FormatException('对照批次需要独立对象/通道结果');
    }
    final journalSchema = evaluations.first.toJson()['schema_version'];
    final mixed = evaluations.any(
      (run) =>
          run.toJson()['schema_version'] != journalSchema ||
          !_sameJson(run.suite, evaluations.first.suite),
    );
    final questionBatch = journalSchema == 3 || journalSchema == 5;
    if (mixed || questionBatch) {
      for (var index = 0; index < evaluations.length; index++) {
        if (evaluations[index].id != '$id-$index') {
          throw const FormatException('独立日志只能属于当前批次对象/基准/通道');
        }
      }
    }
    final expected = evaluations.fold<int>(
      0,
      (sum, run) => sum + (run.summary['expected'] as int? ?? 400),
    );
    final suites = <Map<String, Object?>>[];
    for (final run in evaluations) {
      if (!suites.any((suite) => _sameJson(suite, run.suite))) {
        suites.add(run.suite);
      }
    }
    final names = evaluations.map((run) => run.model).toSet();
    final attempted = evaluations.fold<int>(
      0,
      (sum, run) => sum + (run.summary['attempted'] as int),
    );
    final document = {
      'schema_version': mixed
          ? 7
          : questionBatch
          ? (journalSchema as int) + 1
          : 2,
      'id': id,
      'created_at': createdAt.toIso8601String(),
      'finished_at': status == BenchmarkRunStatus.running
          ? null
          : DateTime.now().toUtc().toIso8601String(),
      'status': status.name,
      'model': names.join(', '),
      'source': 'comparison',
      'channel': 'separate',
      'timeout_us': evaluations.first.timeout.inMicroseconds,
      'suite': mixed
          ? {'id': 'multi', 'suites': suites}
          : evaluations.first.suite,
      'identity': {},
      'items': [],
      'groups': [],
      'summary': {
        'expected': expected,
        'attempted': attempted,
        'missing': expected - attempted,
        'complete':
            status == BenchmarkRunStatus.completed &&
            evaluations.every((run) => run.summary['complete'] == true),
        'evaluations': evaluations.length,
      },
      'evaluations': List<Map<String, Object?>>.unmodifiable([
        for (final run in evaluations) run.toJson(),
      ]),
    };
    final header = freezeDebugJson({
      ...document,
      'evaluations': <Object?>[],
    }) as Map<String, Object?>;
    return BenchmarkRun._(
      Map<String, Object?>.unmodifiable({
        ...header,
        'evaluations': document['evaluations'],
      }),
    );
  }

  static BenchmarkRun _batchFromJson(Map<String, Object?> value) {
    final entries = value['evaluations'];
    if (!_validId(value['id']) ||
        !_validDate(value['created_at']) ||
        value['finished_at'] != null && !_validDate(value['finished_at']) ||
        !BenchmarkRunStatus.values.any(
          (status) => status.name == value['status'],
        ) ||
        entries is! List ||
        entries.isEmpty ||
        entries.any(
          (entry) =>
              entry is! Map ||
              (value['schema_version'] == 7
                  ? !const {1, 3, 5}.contains(entry['schema_version'])
                  : entry['schema_version'] !=
                        (value['schema_version'] == 2
                            ? 1
                            : (value['schema_version'] as int) - 1)),
        )) {
      throw const FormatException('对照批次身份、状态或独立结果无效');
    }
    final evaluations = [
      for (final entry in entries)
        BenchmarkRun.fromJson(Map<String, Object?>.from(entry as Map)),
    ];
    _validateBatchEvaluations(evaluations, mixed: value['schema_version'] == 7);
    final rebuilt = BenchmarkRun.batch(
      id: value['id'] as String,
      createdAt: DateTime.parse(value['created_at'] as String),
      status: BenchmarkRunStatus.values.byName(value['status'] as String),
      evaluations: evaluations,
    );
    if (!_sameJson(value['summary'], rebuilt.summary) ||
        value['model'] != rebuilt.model ||
        value['timeout_us'] != rebuilt.timeout.inMicroseconds ||
        !_sameJson(value['suite'], rebuilt.suite)) {
      throw const FormatException('对照批次摘要与独立结果不一致');
    }
    return BenchmarkRun._(
      freezeDebugJson({
        ...rebuilt.toJson(),
        'finished_at': value['finished_at'],
      }) as Map<String, Object?>,
    );
  }

  static void _validateBatchEvaluations(
    List<BenchmarkRun> evaluations, {
    required bool mixed,
  }) {
    final pairs = <String>{};
    final identities = <String, Map<String, Object?>>{};
    final timeouts = <String, Duration>{};
    for (final run in evaluations) {
      final suite = jsonEncode(run.suite);
      final identity = identities.putIfAbsent(run.model, () => run.identity);
      final timeout = timeouts.putIfAbsent(suite, () => run.timeout);
      if (!_sameJson(identity, run.identity) ||
          !pairs.add(jsonEncode([run.model, suite, run.channel])) ||
          run.timeout != timeout ||
          (!mixed &&
              (!_sameJson(run.suite, evaluations.first.suite) ||
                  run.timeout != evaluations.first.timeout))) {
        throw const FormatException('对照批次对象/基准/通道重复或运行身份/期限不一致');
      }
    }
  }

  /// Trusted application snapshots reuse already sealed rows. Their immutable
  /// prefix length prevents later replies from changing earlier notifications.
  factory BenchmarkRun.questionSnapshot({
    required Map<String, Object?> header,
    required List<Map<String, Object?>> items,
  }) {
    _validateQuestionHeader(header);
    final sealed = sealDebugJson({
      ...header,
      'items': <Object?>[],
    }, projection: JevDebugProjection.benchmarkQuestionRun);
    return BenchmarkRun._(
      Map<String, Object?>.unmodifiable({
        ...sealed,
        'items': _RowPrefix(items, items.length),
      }),
    );
  }

  static Map<String, Object?> questionItem(
    Map<String, Object?> row, {
    required String model,
    required String channel,
    required Map<String, Object?> identity,
  }) {
    _validateQuestionItem(row, model: model, channel: channel);
    final sealed = sealDebugJson({
      'items': [row],
      'identity': identity,
    }, projection: JevDebugProjection.benchmarkQuestionRun);
    return (sealed['items'] as List).single as Map<String, Object?>;
  }

  factory BenchmarkRun.gameSnapshot({
    required Map<String, Object?> header,
    required List<Map<String, Object?>> items,
  }) {
    _validateGameHeader(header);
    final sealed = sealDebugJson({
      ...header,
      'items': <Object?>[],
    }, projection: JevDebugProjection.benchmarkGameRun);
    return BenchmarkRun._(
      Map<String, Object?>.unmodifiable({
        ...sealed,
        'items': _RowPrefix(items, items.length),
      }),
    );
  }

  static Map<String, Object?> gameItem(
    Map<String, Object?> row, {
    required String model,
    required String channel,
    required Map<String, Object?> identity,
  }) {
    _validateGameItem(row, model: model, channel: channel);
    final sealed = sealDebugJson({
      'items': [row],
      'identity': identity,
    }, projection: JevDebugProjection.benchmarkGameRun);
    return (sealed['items'] as List).single as Map<String, Object?>;
  }

  static void _validateGameItem(
    Map<String, Object?> row, {
    required String model,
    required String channel,
  }) {
    BenchmarkGameRecord.parse(
      row,
      model: model,
      channel: JevPlaygroundMode.values.byName(channel),
    );
    if (row['id'] != 'game-${row['index']}') {
      throw const FormatException('游戏日志局号与记录ID不一致');
    }
    for (final value in row['calls'] as List) {
      final call = value as Map;
      _validateRequest(call['request'], null, model, allowUnsupported: true);
      if (call['result'] != null) {
        _validateResult(
          call['result'],
          model: model,
          channel: channel,
          expectedRequest: call['request'],
          allowUnsupported: true,
        );
      }
    }
  }

  static BenchmarkRun _gameFromJson(Map<String, Object?> value) {
    _validateGameHeader(value);
    final items = value['items'];
    if (items is! List ||
        items.length != (value['summary'] as Map)['attempted']) {
      throw const FormatException('游戏历史局数与进度不一致');
    }
    var completed = 0;
    for (var index = 0; index < items.length; index++) {
      final row = items[index];
      if (row is! Map<String, Object?> || row['index'] != index + 1) {
        throw const FormatException('游戏原局号必须唯一连续');
      }
      _validateGameItem(
        row,
        model: value['model'] as String,
        channel: value['channel'] as String,
      );
      if (row['complete'] == true) completed++;
    }
    final summary = value['summary'] as Map;
    final source = value['source_summary'] as Map;
    if (summary['valid'] != completed ||
        summary['failures'] != items.length - completed ||
        summary['complete'] == true &&
            (items.length != 100 ||
                completed != 100 ||
                source['complete'] != true) ||
        summary['complete'] != true &&
            (source['summary'] != null || source['originalSummary'] != null)) {
      throw const FormatException('游戏覆盖或完整100局原成绩不一致');
    }
    return BenchmarkRun._(
      sealDebugJson(value, projection: JevDebugProjection.benchmarkGameRun),
    );
  }

  static void _validateQuestionHeader(Map<String, Object?> value) =>
      _validateJournalHeader(value, game: false);
  static void _validateGameHeader(Map<String, Object?> value) {
    _validateJournalHeader(value, game: true);
    final warmup = value['warmup_calls'];
    if (warmup is! List ||
        value['client_summary'] is! Map ||
        !_finiteJson(value['client_summary'])) {
      throw const FormatException('游戏预热或客户端证据无效');
    }
    final ids = <int>{};
    for (final call in warmup) {
      if (call is! Map ||
          call['phase'] != 'warmup' ||
          call['channel'] != value['channel'] ||
          call['id'] is! int ||
          !ids.add(call['id'] as int)) {
        throw const FormatException('原预热调用身份或通道无效');
      }
      _validateRequest(
        call['request'],
        null,
        value['model'] as String,
        allowUnsupported: true,
      );
      if (call['result'] != null) {
        _validateResult(
          call['result'],
          model: value['model'] as String,
          channel: value['channel'] as String,
          expectedRequest: call['request'],
          allowUnsupported: true,
        );
      }
    }
  }

  static void _validateJournalHeader(
    Map<String, Object?> value, {
    required bool game,
  }) {
    final summary = value['summary'];
    final suite = value['suite'];
    if (value['schema_version'] != (game ? 5 : 3) ||
        !_validId(value['id']) ||
        value['model'] is! String ||
        (value['model'] as String).isEmpty ||
        !const {'native', 'council'}.contains(value['source']) ||
        !const {'http', 'mcp'}.contains(value['channel']) ||
        !BenchmarkRunStatus.values.any(
          (status) => status.name == value['status'],
        ) ||
        value['timeout_us'] is! int ||
        (value['timeout_us'] as int) <= 0 ||
        !_validDate(value['created_at']) ||
        value['finished_at'] != null && !_validDate(value['finished_at']) ||
        suite is! Map ||
        !(game
            ? suite['id'] == 'jevman'
            : const {
                'jeval',
                'coherence',
                'adversarial',
              }.contains(suite['id'])) ||
        suite['pin'] is! String ||
        !RegExp(r'^[a-f0-9]{40}$').hasMatch(suite['pin'] as String) ||
        value['identity'] is! Map ||
        value['source_summary'] is! Map ||
        value['groups'] is! List ||
        summary is! Map ||
        summary['expected'] is! int ||
        (summary['expected'] as int) <= 0 ||
        summary['attempted'] is! int ||
        (summary['attempted'] as int) < 0 ||
        (summary['attempted'] as int) > (summary['expected'] as int) ||
        summary['missing'] !=
            (summary['expected'] as int) - (summary['attempted'] as int) ||
        summary['complete'] is! bool ||
        summary['error'] != null && summary['error'] is! String) {
      throw const FormatException('原题评测身份、原版本或进度无效');
    }
    // Historical versions retain their own published full denominator; current
    // runtime task counts must not rewrite or shrink that fixed suite identity.
    final publishedCount = switch (suite['id']) {
      'jeval' => suite['questionCount'],
      'coherence' => suite['requests'],
      'adversarial' => suite['requestCount'],
      'jevman' => suite['games'],
      _ => null,
    };
    if (game &&
        (suite['games'] != 100 ||
            suite['pin'] != '1c8b77ac61bafa10956c601b1c9b339dcd277836' ||
            value['timeout_us'] != 2000000)) {
      throw const FormatException('游戏必须使用原100局及固定2秒决策期限');
    }
    if (publishedCount is! int ||
        publishedCount <= 0 ||
        summary['expected'] != publishedCount) {
      throw const FormatException('原题完整分母与固定来源声明不一致');
    }
    for (final key in const [
      'valid',
      'failures',
      'client_timeouts',
      'server_timeouts',
      'timeouts',
    ]) {
      if (summary[key] is! int || (summary[key] as int) < 0) {
        throw FormatException('原题客户端计数无效：$key');
      }
    }
    if ((summary['valid'] as int) + (summary['failures'] as int) !=
            summary['attempted'] ||
        summary['timeouts'] !=
            (summary['client_timeouts'] as int) +
                (summary['server_timeouts'] as int) ||
        summary['complete'] == true &&
            (value['status'] != 'completed' || summary['missing'] != 0) ||
        !_finiteJson(value['source_summary']) ||
        !_finiteJson(value['groups']) ||
        !_finiteJson(value['suite']) ||
        !_finiteJson(value['identity'])) {
      throw const FormatException('原题客户端覆盖与原评分不一致或包含非法数值');
    }
    for (final key in const [
      'latency_success_p50_ms',
      'latency_success_p95_ms',
    ]) {
      final metric = summary[key];
      if (metric != null &&
          (metric is! num || !metric.isFinite || metric < 0)) {
        throw FormatException('原题延迟指标无效：$key');
      }
    }
    if ((value['groups'] as List).any((group) => group is! Map)) {
      throw const FormatException('原题分组记录无效');
    }
  }

  static bool _finiteJson(Object? value) => switch (value) {
    null || String() || bool() => true,
    num() => value.isFinite,
    List() => value.every(_finiteJson),
    Map() =>
      value.keys.every((key) => key is String) &&
          value.values.every(_finiteJson),
    _ => false,
  };

  static void _validateQuestionItem(
    Map row, {
    required String model,
    required String channel,
  }) {
    if (row['id'] is! String ||
        (row['id'] as String).isEmpty ||
        row['metadata'] is! Map ||
        row['source_result'] is! Map ||
        !JevPlaygroundStatus.values.any(
          (status) => status.name == row['status'],
        ) ||
        row['elapsed_us'] is! int ||
        (row['elapsed_us'] as int) < 0 ||
        row['error'] != null && row['error'] is! String ||
        row['dispatched'] != null && row['dispatched'] is! bool ||
        row['request'] is! Map ||
        row['request_json'] is! String ||
        row['original_request_json'] is! String ||
        row['request_representation'] !=
            (channel == 'http' ? 'original-json' : 'mcp-object') ||
        row['result'] is! Map ||
        !_finiteJson(row['metadata']) ||
        !_finiteJson(row['source_result'])) {
      throw const FormatException('原题逐请求证据无效');
    }
    _validateRequest(
      row['request'],
      row['request_json'],
      model,
      allowUnsupported: true,
    );
    _validateRequest(
      row['request'],
      row['original_request_json'],
      model,
      allowUnsupported: true,
    );
    _validateResult(
      row['result'],
      model: model,
      channel: channel,
      expectedRequest: row['request'],
      allowUnsupported: true,
    );
    final result = row['result'] as Map;
    if (row['status'] != result['status'] ||
        row['elapsed_us'] != result['elapsed_us']) {
      throw const FormatException('原题客户端状态或耗时不一致');
    }
  }

  static BenchmarkRun _questionFromJson(Map<String, Object?> value) {
    _validateQuestionHeader(value);
    final items = value['items'];
    if (items is! List ||
        items.length != (value['summary'] as Map)['attempted']) {
      throw const FormatException('原题历史逐请求数量不一致');
    }
    final ids = <String>{};
    var valid = 0, clientTimeouts = 0, serverTimeouts = 0;
    for (final row in items) {
      if (row is! Map ||
          row['id'] is! String ||
          !ids.add(row['id'] as String)) {
        throw const FormatException('原题请求 ID 无效或重复');
      }
      _validateQuestionItem(
        row,
        model: value['model'] as String,
        channel: value['channel'] as String,
      );
      if (row['status'] == JevPlaygroundStatus.success.name) valid++;
      if (row['status'] == JevPlaygroundStatus.timedOut.name) clientTimeouts++;
      final output = (row['result'] as Map)['output'];
      if (row['status'] == JevPlaygroundStatus.businessError.name &&
          output is Map &&
          output['error'] is Map &&
          (output['error'] as Map)['code'] == 'timed_out') {
        serverTimeouts++;
      }
    }
    final summary = value['summary'] as Map;
    if (summary['valid'] != valid ||
        summary['failures'] != items.length - valid ||
        summary['client_timeouts'] != clientTimeouts ||
        summary['server_timeouts'] != serverTimeouts ||
        summary['timeouts'] != clientTimeouts + serverTimeouts) {
      throw const FormatException('原题客户端覆盖与逐请求实际结果不一致');
    }
    return BenchmarkRun._(
      sealDebugJson(value, projection: JevDebugProjection.benchmarkQuestionRun),
    );
  }

  const BenchmarkRun._(this._json);

  factory BenchmarkRun.corrupt({
    required String id,
    required DateTime modifiedAt,
    required String message,
  }) => BenchmarkRun._(
    Map<String, Object?>.unmodifiable({
      'schema_version': 0,
      'id': id,
      'created_at': modifiedAt.toUtc().toIso8601String(),
      'status': BenchmarkRunStatus.failed.name,
      'model': '已损坏记录',
      'source': 'native',
      'channel': 'http',
      'timeout_us': 1000000,
      'suite': const <String, Object?>{'id': 'corrupt'},
      'identity': const <String, Object?>{},
      'items': const <Object?>[],
      'groups': const <Object?>[],
      'summary': <String, Object?>{
        'attempted': 0,
        'expected': 0,
        'complete': false,
        'error': message,
      },
      '_corrupt': true,
      '_corruption_message': message,
    }),
  );

  final Map<String, Object?> _json;
  bool get isCorrupt => _json['_corrupt'] == true;
  String? get corruptionMessage => _json['_corruption_message'] as String?;
  bool get isBatch =>
      _json['schema_version'] == 2 ||
      _json['schema_version'] == 4 ||
      _json['schema_version'] == 6 ||
      _json['schema_version'] == 7;
  bool get isQuestionRun =>
      _json['schema_version'] == 3 || _json['schema_version'] == 4;
  bool get isGameRun =>
      _json['schema_version'] == 5 || _json['schema_version'] == 6;
  bool get usesJournal =>
      isQuestionRun ||
      isGameRun ||
      (_json['schema_version'] == 7 &&
          evaluations.any((run) => run.usesJournal));
  bool get hasItemDetails => isBatch
      ? evaluations.every((run) => run.hasItemDetails)
      : items.length == summary['attempted'];
  String get channel => _json['channel'] as String;
  List<BenchmarkRun> get evaluations => isBatch
      ? List.unmodifiable(
          (_json['evaluations'] as List).map(
            (entry) => BenchmarkRun._(entry as Map<String, Object?>),
          ),
        )
      : [this];

  /// Gains and costs compare only same-batch complete results in one channel.
  /// Seat-level success is unknown without public debug from that exact call.
  List<Map<String, Object?>> get comparisons {
    if (!isBatch) return const [];
    final rows = <Map<String, Object?>>[];
    for (final council in evaluations.where((run) => run.source == 'council')) {
      for (final native in evaluations.where(
        (run) =>
            run.source == 'native' &&
            run.channel == council.channel &&
            _sameJson(run.suite, council.suite),
      )) {
        double? difference(String key) {
          final left = council.summary[key], right = native.summary[key];
          return council.summary['complete'] == true &&
                  native.summary['complete'] == true &&
                  left is num &&
                  right is num
              ? (left - right).toDouble()
              : null;
        }

        rows.add({
          'suite': council.suite['id'],
          'council': council.model,
          'native': native.model,
          'channel': council.channel,
          'comparable':
              council.summary['complete'] == true &&
              native.summary['complete'] == true,
          'accuracy_delta': difference('accuracy'),
          'pair_accuracy_delta': difference('pair_accuracy'),
          'latency_success_p50_ms_delta': difference('latency_success_p50_ms'),
          'latency_success_p95_ms_delta': difference('latency_success_p95_ms'),
          'failures_delta': difference('failures'),
          'probability_coverage_delta': difference('probability_coverage'),
          'successful_seat_coverage': null,
        });
      }
    }
    return List.unmodifiable(rows);
  }

  String get id => _json['id'] as String;
  String get model => _json['model'] as String;
  String get source => _json['source'] as String;
  BenchmarkRunStatus get status =>
      BenchmarkRunStatus.values.byName(_json['status'] as String);
  Duration get timeout => Duration(microseconds: _json['timeout_us'] as int);
  DateTime get createdAt => DateTime.parse(_json['created_at'] as String);
  Map<String, Object?> get suite => _json['suite'] as Map<String, Object?>;
  Map<String, Object?> get identity =>
      _json['identity'] as Map<String, Object?>;
  Map<String, Object?> get summary => _json['summary'] as Map<String, Object?>;
  List<Map<String, Object?>> get items =>
      (_json['items'] as List).cast<Map<String, Object?>>();
  List<Map<String, Object?>> get groups =>
      (_json['groups'] as List).cast<Map<String, Object?>>();
  Map<String, Object?> toJson() => _json;

  static bool _validDate(Object? value) =>
      value is String && DateTime.tryParse(value) != null;
  static bool _validId(Object? value) =>
      value is String &&
      RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$').hasMatch(value);

  static void _validateRequest(
    Object? request,
    Object? raw,
    String model, {
    bool allowUnsupported = false,
  }) {
    if (request != null &&
        (allowUnsupported
            ? request is! Map || request['model'] != model
            : JevModelRequest.parse(request).model != model)) {
      throw const FormatException('请求模型与本批身份不一致');
    }
    if (raw != null) {
      if (raw is! String) throw const FormatException('请求快照需要是字符串');
      final decoded = jsonDecode(raw);
      if ((allowUnsupported
              ? decoded is! Map || decoded['model'] != model
              : JevModelRequest.parse(decoded).model != model) ||
          request != null && !_sameJson(request, decoded)) {
        throw const FormatException('实际请求快照与本批身份或请求内容不一致');
      }
    }
  }

  static bool _sameJson(Object? left, Object? right) {
    if (left is Map && right is Map) {
      return left.length == right.length &&
          left.keys.every(
            (key) => right.containsKey(key) && _sameJson(left[key], right[key]),
          );
    }
    if (left is List && right is List) {
      return left.length == right.length &&
          List.generate(
            left.length,
            (index) => index,
          ).every((index) => _sameJson(left[index], right[index]));
    }
    return left == right;
  }

  static void _validateResult(
    Object value, {
    required String model,
    required String channel,
    Object? expectedRequest,
    bool allowUnsupported = false,
  }) {
    if (value is! Map ||
        !JevPlaygroundStatus.values.any((s) => s.name == value['status']) ||
        value['channel'] != channel ||
        value['message'] is! String ||
        value['timeout_us'] is! int ||
        value['elapsed_us'] is! int ||
        value['request'] != null && value['request'] is! Map ||
        value['request_json'] != null && value['request_json'] is! String ||
        value['output'] != null && value['output'] is! Map ||
        value['debug'] != null && value['debug'] is! Map ||
        value['raw_response'] != null && value['raw_response'] is! String ||
        value['http_status'] != null && value['http_status'] is! int) {
      throw const FormatException('评测公开客户端结果无效');
    }
    _validateRequest(
      value['request'],
      value['request_json'],
      model,
      allowUnsupported: allowUnsupported,
    );
    if (expectedRequest != null &&
        value['request'] != null &&
        !_sameJson(expectedRequest, value['request'])) {
      throw const FormatException('逐题请求与公开客户端请求不一致');
    }
    if (value['status'] == JevPlaygroundStatus.success.name) {
      final request = value['request'];
      final output = value['output'];
      final raw = value['raw_response'];
      if (request == null || output is! Map || raw is! String) {
        throw const FormatException('成功记录缺少实际请求或公开响应');
      }
      final parsed = JevModelRequest.parse(request);
      try {
        final displayed = DecisionBatchResult.parse(
          jsonEncode(output),
          parsed.request,
          expectedModel: parsed.model,
        );
        final received = DecisionBatchResult.parse(
          raw,
          parsed.request,
          expectedModel: parsed.model,
        );
        if (!_sameJson(displayed.toJson(), received.toJson())) {
          throw const FormatException('返回原文与解析 typed 判断不一致');
        }
      } on DecisionProtocolException catch (error) {
        throw FormatException('成功记录不是合法的公开 typed 判断：${error.message}');
      }
    }
  }
}

/// Owns only the directory of evaluation records, never models or datasets.
class BenchmarkRunStore {
  BenchmarkRunStore({required this.directory});
  final Directory directory;
  Map<Map<String, Object?>, String> _encodedEvaluations = HashMap.identity();

  /// Encoding is transient; records and full read validation stay independent.
  void releaseEncodedSnapshots() => _encodedEvaluations.clear();

  String _encodeDocument(Map<String, Object?> document) {
    if (!const {2, 7}.contains(document['schema_version'])) {
      releaseEncodedSnapshots();
      return jsonEncode(document);
    }
    // Only sealed immutable evaluation maps from BenchmarkRun reach this path.
    // A new privacy projection is a new map, even for the same object/channel.
    final next = HashMap<Map<String, Object?>, String>.identity();
    final leaves = [
      for (final evaluation
          in (document['evaluations'] as List).cast<Map<String, Object?>>())
        next[evaluation] =
            _encodedEvaluations[evaluation] ?? jsonEncode(evaluation),
    ];
    _encodedEvaluations = next;
    return '{${[for (final entry in document.entries) '${jsonEncode(entry.key)}:${entry.key == 'evaluations' ? '[${leaves.join(',')}]' : jsonEncode(entry.value)}'].join(',')}}';
  }

  final _journals = <String, _QuestionJournal>{};
  final _historyReaders = <BenchmarkHistorySession>{};
  final _historyOperations = <Future<void>>{};
  Future<void>? _historyClosing;

  BenchmarkHistorySession openHistory(String id) {
    _file(id);
    if (_historyClosing != null) {
      throw StateError('历史读取已关闭');
    }
    final reader = BenchmarkHistorySession._(directory.absolute.path, id);
    _historyReaders.add(reader);
    reader._onClosed = () => _historyReaders.remove(reader);
    return reader;
  }

  void releaseJournal(String id) =>
      _journals.removeWhere((key, _) => key.startsWith('$id/'));

  Future<void> close() => _historyClosing ??=
      Future.wait([
        for (final reader in _historyReaders.toList()) reader.close(),
        ..._historyOperations,
      ]).then((_) {}).whenComplete(() {
        _journals.clear();
        releaseEncodedSnapshots();
      });

  Future<T> _ownHistoryOperation<T>(Future<T> operation) {
    final settled = operation.then<void>((_) {}, onError: (Object _) {});
    _historyOperations.add(settled);
    unawaited(
      settled.then<void>((_) {
        _historyOperations.remove(settled);
      }),
    );
    return operation;
  }

  void _requireHistoryOpen() {
    if (_historyClosing != null) {
      throw StateError('历史读取已关闭');
    }
  }

  File _file(String id) {
    if (!BenchmarkRun._validId(id)) throw const FormatException('评测记录 ID 无效');
    return File('${directory.path}/$id.json');
  }

  Future<void> save(BenchmarkRun run) async {
    if (run.usesJournal) {
      await _saveQuestions(run);
      return;
    }
    await _saveDocument(run.id, run.toJson());
  }

  Future<void> _saveDocument(String id, Map<String, Object?> document) async {
    await directory.create(recursive: true);
    final target = _file(id);
    if (await FileSystemEntity.type(target.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw FileSystemException('评测记录不能是符号链接', target.path);
    }
    final nonce =
        '${DateTime.now().microsecondsSinceEpoch}.${Random.secure().nextInt(1 << 20)}';
    final temporary = await File('${target.path}.$nonce.part')
        .create(exclusive: true);
    try {
      await temporary.writeAsString(_encodeDocument(document), flush: true);
      await temporary.rename(target.path);
    } catch (error) {
      try {
        await temporary.delete();
      } catch (cleanupError) {
        throw FileSystemException(
          '保存失败：$error；清理失败：$cleanupError',
          temporary.path,
        );
      }
      rethrow;
    }
  }

  Future<List<BenchmarkRun>> list() {
    _requireHistoryOpen();
    return _ownHistoryOperation(_historySummaryList(directory.absolute.path));
  }

  /// File locations only. An active journal may be between append and header
  /// publication, so this does not hydrate or verify its unfinished body.
  Future<List<String>> recordFilePaths(String id) {
    _requireHistoryOpen();
    return _ownHistoryOperation(
      _historyRecordFilePaths((directory.absolute.path, id)),
    );
  }

  Future<List<String>> _recordFilePaths(String id) async {
    final document = await _readDocument(id);
    final paths = <String>[_file(id).absolute.path];
    if (const {3, 4, 5, 6, 7}.contains(document['schema_version'])) {
      final entries = _questionEntries(document);
      for (var index = 0; index < entries.length; index++) {
        if (entries[index]['schema_version'] == 1) continue;
        final descriptor = entries[index]['journal'];
        final file = _journalFile(id, index);
        if (descriptor is! Map ||
            descriptor['format'] != 'gmd-frozen-request-journal-v1' ||
            descriptor['file'] != file.uri.pathSegments.last ||
            entries[index]['id'] !=
                (const {3, 5}.contains(document['schema_version'])
                    ? id
                    : '$id-$index') ||
            await FileSystemEntity.type(file.path, followLinks: false) !=
                FileSystemEntityType.file) {
          throw FileSystemException('历史文件描述符不属于该对象或不是普通文件', file.path);
        }
        paths.add(file.absolute.path);
      }
    }
    return List<String>.unmodifiable(paths);
  }

  Future<int> cleanOrphanPartFiles({
    Duration minAge = const Duration(minutes: 1),
  }) async {
    if (!await directory.exists()) return 0;
    var removed = 0;
    final now = DateTime.now();
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is! File) continue;
      final name = entry.uri.pathSegments.last;
      if (!name.endsWith('.part') || !name.contains('.json.')) continue;
      try {
        if (await FileSystemEntity.type(entry.path, followLinks: false) !=
            FileSystemEntityType.file) {
          continue;
        }
        final stat = await entry.stat();
        if (now.difference(stat.modified) >= minAge) {
          await entry.delete();
          removed++;
        }
      } on FileSystemException {
        // Ignore racing or locked files during orphan cleanup.
      }
    }
    return removed;
  }

  Future<List<BenchmarkRun>> _listSummaries() async {
    if (!await directory.exists()) return const [];
    await cleanOrphanPartFiles();
    final records = <BenchmarkRun>[];
    await for (final entry in directory.list(followLinks: false)) {
      if (entry is File && entry.path.endsWith('.json')) {
        final filename = entry.uri.pathSegments.last;
        final id = filename.substring(0, filename.length - 5);
        if (!BenchmarkRun._validId(id)) continue;
        try {
          records.add(_historyLightRecord(await _load(id, details: false)));
        } catch (error) {
          DateTime modified;
          try {
            modified = (await entry.stat()).modified.toUtc();
          } on FileSystemException {
            modified = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
          }
          final safe = _historySafeFailure(error, {'file': entry.path});
          records.add(
            BenchmarkRun.corrupt(
              id: id,
              modifiedAt: modified,
              message: safe.toString(),
            ),
          );
        }
      }
    }
    records.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return List.unmodifiable(records);
  }

  String recordFilePathFor(String id) => _file(id).absolute.path;

  Future<void> exportToPath(String id, String path) => exportTo(id, File(path));

  Future<void> exportTo(String id, File destination) async {
    if (!destination.isAbsolute) throw ArgumentError('导出需要完整绝对路径');
    _requireHistoryOpen();
    await _ownHistoryOperation(_exportVerifiedHistory(id, destination));
  }

  Future<void> _exportVerifiedHistory(String id, File destination) async {
    await _historyExportToFile((directory.absolute.path, id, destination.path));
  }

  Future<void> deleteCorrupt(String id) async {
    _requireHistoryOpen();
    _file(id);
    await _ownHistoryOperation(_deleteCorruptFiles(id));
  }

  Future<void> _deleteCorruptFiles(String id) async {
    final target = _file(id);
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('只能删除本批普通记录文件', target.path);
    }
    await target.delete();
    final journalPattern = RegExp(
      '^${RegExp.escape(id)}-\\d+\\.items\\.jsonl\$',
    );
    if (await directory.exists()) {
      await for (final entry in directory.list(followLinks: false)) {
        if (entry is! File) continue;
        final name = entry.uri.pathSegments.last;
        if (!journalPattern.hasMatch(name)) continue;
        if (await FileSystemEntity.type(entry.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await entry.delete();
        }
      }
    }
    releaseJournal(id);
  }

  Future<bool> recoverLeadingJournal(String id) async {
    _requireHistoryOpen();
    final document = await _readDocument(id);
    if (!const {3, 4, 5, 6, 7}.contains(document['schema_version'])) {
      return false;
    }
    final entries = _questionEntries(document);
    var recovered = false;
    for (var index = 0; index < entries.length; index++) {
      final entry = entries[index];
      if (entry['schema_version'] == 1) continue;
      final descriptor = entry['journal'];
      final file = _journalFile(id, index);
      if (descriptor is! Map ||
          descriptor['file'] != file.uri.pathSegments.last ||
          descriptor['bytes'] is! int ||
          descriptor['count'] is! int ||
          descriptor['sha256'] is! String) {
        continue;
      }
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      final declaredBytes = descriptor['bytes'] as int;
      final declaredCount = descriptor['count'] as int;
      final declaredSha = descriptor['sha256'] as String;
      final actualBytes = await file.length();
      if (declaredBytes < 0 || actualBytes <= declaredBytes) continue;

      final raf = await file.open(mode: FileMode.read);
      var count = 0;
      var head = _QuestionJournal.emptyHead;
      try {
        final prefix = await raf.read(declaredBytes);
        if (prefix.length != declaredBytes) {
          throw const FormatException('原题日志前缀读取不完整');
        }
        for (final line in const LineSplitter().convert(utf8.decode(prefix))) {
          if (line.isEmpty) continue;
          final envelope = jsonDecode(line);
          if (envelope is! Map ||
              envelope['previous'] != head ||
              envelope['item'] is! Map) {
            throw const FormatException('原题日志已提交前缀损坏');
          }
          final row = Map<String, Object?>.from(envelope['item'] as Map);
          final digest = sha256.convert([
            ...utf8.encode(head),
            ...utf8.encode(jsonEncode(row)),
          ]).toString();
          if (envelope['sha256'] != digest) {
            throw const FormatException('原题日志已提交前缀摘要不符');
          }
          head = digest;
          count++;
        }
      } finally {
        await raf.close();
      }
      if (count != declaredCount || head != declaredSha) {
        throw const FormatException('原题日志已提交前缀与头文档不一致');
      }
      final writeHandle = await file.open(mode: FileMode.append);
      try {
        await writeHandle.truncate(declaredBytes);
      } finally {
        await writeHandle.close();
      }
      recovered = true;
    }
    return recovered;
  }

  Future<void> delete(String id) async {
    _requireHistoryOpen();
    await _ownHistoryOperation(_deleteVerifiedHistory(id));
  }

  Future<void> _deleteVerifiedHistory(String id) async {
    final paths = await _historyDeletionFiles((directory.absolute.path, id));
    for (var index = 0; index < paths.length; index++) {
      await File(paths[index]).delete();
    }
    _journals.removeWhere((key, _) => key.startsWith('$id/'));
    await _file(id).delete();
  }

  Future<List<String>> _validatedDeletionFiles(String id) async {
    final target = _file(id);
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('只能删除本批普通记录文件', target.path);
    }
    final document = await _readDocument(id);
    if (const {3, 4, 5, 6, 7}.contains(document['schema_version'])) {
      // Validate every owner-bound journal before any deletion starts.
      await _load(id, details: true);
      final entries = _questionEntries(document);
      return [
        for (var index = 0; index < entries.length; index++)
          if (entries[index]['schema_version'] != 1)
            _journalFile(id, index).absolute.path,
      ];
    }
    return const [];
  }

  Future<BenchmarkRun> load(String id) {
    _requireHistoryOpen();
    return _ownHistoryOperation(
      _historyCompleteLoad((directory.absolute.path, id)),
    );
  }

  Future<Map<String, Object?>> _readDocument(String id) async {
    final file = _file(id);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw FileSystemException('评测记录不存在或不是普通文件', file.path);
    }
    final value = jsonDecode(await file.readAsString());
    if (value is! Map<String, dynamic>) {
      throw const FormatException('评测记录需要是对象');
    }
    if (value['id'] != id) throw const FormatException('评测记录身份与文件不符');
    return value.cast<String, Object?>();
  }

  File _journalFile(String owner, int index) =>
      File('${directory.path}/$owner-$index.items.jsonl');

  List<Map<String, Object?>> _questionEntries(Map<String, Object?> document) {
    if (document['schema_version'] == 3 || document['schema_version'] == 5) {
      return [document];
    }
    final entries = document['evaluations'];
    if (!const {4, 6, 7}.contains(document['schema_version']) ||
        entries is! List ||
        entries.isEmpty ||
        entries.any(
          (entry) =>
              entry is! Map ||
              (document['schema_version'] == 7
                  ? !const {1, 3, 5}.contains(entry['schema_version'])
                  : entry['schema_version'] !=
                        (document['schema_version'] as int) - 1),
        )) {
      throw const FormatException('原题批次独立记录无效');
    }
    return [
      for (final entry in entries) Map<String, Object?>.from(entry as Map),
    ];
  }

  Future<void> _saveQuestions(BenchmarkRun run) async {
    if (!run.hasItemDetails) throw StateError('元数据历史不能作为新推理结果保存');
    await directory.create(recursive: true);
    final stored = <Map<String, Object?>>[];
    final evaluations = run.evaluations;
    for (var index = 0; index < evaluations.length; index++) {
      final evaluation = evaluations[index];
      if (!evaluation.usesJournal) {
        stored.add(evaluation.toJson());
        continue;
      }
      final key = '${run.id}/$index';
      final file = _journalFile(run.id, index);
      var journal = _journals[key];
      if (journal == null) {
        if (await FileSystemEntity.type(file.path, followLinks: false) !=
                FileSystemEntityType.notFound ||
            await FileSystemEntity.type(
                  _file(run.id).path,
                  followLinks: false,
                ) !=
                FileSystemEntityType.notFound) {
          throw FileSystemException('既有原题历史不能覆盖或续跑', file.path);
        }
        await file.create(exclusive: true);
        journal = _QuestionJournal(evaluation);
        _journals[key] = journal;
      }
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() != journal.bytes ||
          !journal.matches(evaluation) ||
          evaluation.items.length < journal.count) {
        throw FileSystemException('原题日志或评测身份已变化', file.path);
      }
      if (evaluation.items.length > journal.count) {
        final output = await file.open(mode: FileMode.append);
        try {
          while (journal.count < evaluation.items.length) {
            final row = evaluation.items[journal.count];
            if (evaluation.isGameRun) {
              BenchmarkRun._validateGameItem(
                row,
                model: evaluation.model,
                channel: evaluation.channel,
              );
            } else {
              BenchmarkRun._validateQuestionItem(
                row,
                model: evaluation.model,
                channel: evaluation.channel,
              );
            }
            if (!journal.ids.add(row['id'] as String)) {
              throw const FormatException('原题追加请求 ID 重复');
            }
            final payload = utf8.encode(jsonEncode(row));
            final digest = sha256.convert([
              ...utf8.encode(journal.head),
              ...payload,
            ]).toString();
            final line = utf8.encode(
              '${jsonEncode({'previous': journal.head, 'sha256': digest, 'item': row})}\n',
            );
            await output.writeFrom(line);
            await output.flush();
            journal.bytes += line.length;
            journal.count++;
            journal.head = digest;
          }
        } finally {
          await output.close();
        }
      }
      stored.add({
        ...evaluation.toJson(),
        'items': <Object?>[],
        'journal': {
          'format': 'gmd-frozen-request-journal-v1',
          'file': file.uri.pathSegments.last,
          'count': journal.count,
          'bytes': journal.bytes,
          'sha256': journal.head,
        },
      });
    }
    final document = run.isBatch
        ? {...run.toJson(), 'evaluations': stored}
        : stored.single;
    await _saveDocument(run.id, document);
  }

  Future<BenchmarkRun> _load(
    String id, {
    required bool details,
    void Function(Map<String, Object?>)? onProgress,
    Map<String, _JournalLineIndex>? lineIndexes,
  }) async {
    final document = await _readDocument(id);
    if (!const {3, 4, 5, 6, 7}.contains(document['schema_version'])) {
      return BenchmarkRun.fromJson(document);
    }
    final entries = _questionEntries(document);
    var validated = 0;
    final total = entries.fold<int>(0, (sum, entry) {
      final summary = entry['summary'];
      final attempted = summary is Map ? summary['attempted'] : null;
      return sum + (attempted is int && attempted >= 0 ? attempted : 0);
    });
    final evaluations = <BenchmarkRun>[];
    for (var index = 0; index < entries.length; index++) {
      final entry = entries[index];
      if (entry['schema_version'] == 1) {
        if (entry['id'] != '$id-$index') {
          throw const FormatException('混合批次记录归属无效');
        }
        evaluations.add(BenchmarkRun.fromJson(entry));
        if (details) {
          validated += (entry['summary'] as Map)['attempted'] as int;
          onProgress?.call({
            'phase': 'validating',
            'validated_items': validated,
            'total_items': total,
            'file': _file(id).absolute.path,
          });
        }
        continue;
      }
      if (entry['schema_version'] == 5) {
        BenchmarkRun._validateGameHeader(entry);
      } else {
        BenchmarkRun._validateQuestionHeader(entry);
      }
      if (entry['id'] !=
              (const {3, 5}.contains(document['schema_version'])
                  ? id
                  : '$id-$index') ||
          entry['items'] is! List ||
          (entry['items'] as List).isNotEmpty) {
        throw const FormatException('原题日志所属批次或文件结构不一致');
      }
      final file = _journalFile(id, index);
      final descriptor = entry['journal'];
      if (descriptor is! Map ||
          descriptor['format'] != 'gmd-frozen-request-journal-v1' ||
          descriptor['file'] != file.uri.pathSegments.last ||
          descriptor['count'] != (entry['summary'] as Map)['attempted'] ||
          descriptor['bytes'] is! int ||
          (descriptor['bytes'] as int) < 0 ||
          descriptor['sha256'] is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(descriptor['sha256'] as String) ||
          await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() != descriptor['bytes']) {
        throw FileSystemException('原题日志摘要、数量或普通文件身份无效', file.path);
      }
      final header = {...entry}..remove('journal');
      if (!details) {
        evaluations.add(
          entry['schema_version'] == 5
              ? BenchmarkRun.gameSnapshot(header: header, items: [])
              : BenchmarkRun.questionSnapshot(header: header, items: []),
        );
        continue;
      }
      final rows = lineIndexes == null ? <Map<String, Object?>>[] : null;
      final indexedLines = lineIndexes == null
          ? null
          : <({int offset, int length})>[];
      final gameIds = lineIndexes == null ? null : <String, int>{};
      var head = _QuestionJournal.emptyHead;
      final ids = <String>{};
      var lineCount = 0;
      var validCount = 0;
      var clientTimeouts = 0;
      var serverTimeouts = 0;
      onProgress?.call({
        'phase': 'validating',
        'validated_items': validated,
        'total_items': total,
        'file': file.absolute.path,
        'line': 1,
      });

      void processLine(List<int> lineBytes, int offset, int length) {
        final line = utf8.decode(lineBytes);
        final envelope = jsonDecode(line);
        if (envelope is! Map ||
            envelope['previous'] != head ||
            envelope['item'] is! Map) {
          throw const FormatException('原题逐行日志损坏或顺序不一致');
        }
        final row = Map<String, Object?>.from(envelope['item'] as Map);
        final digest = sha256.convert([
          ...utf8.encode(head),
          ...utf8.encode(jsonEncode(row)),
        ]).toString();
        if (envelope['sha256'] != digest ||
            row['id'] is! String ||
            !ids.add(row['id'] as String)) {
          throw const FormatException('原题逐行内容摘要或请求 ID 无效');
        }
        if (entry['schema_version'] == 5) {
          BenchmarkRun._validateGameItem(
            row,
            model: entry['model'] as String,
            channel: entry['channel'] as String,
          );
        } else {
          BenchmarkRun._validateQuestionItem(
            row,
            model: entry['model'] as String,
            channel: entry['channel'] as String,
          );
          if (row['status'] == JevPlaygroundStatus.success.name) {
            validCount++;
          } else if (row['status'] == JevPlaygroundStatus.timedOut.name) {
            clientTimeouts++;
          } else if (row['status'] == JevPlaygroundStatus.businessError.name) {
            final output = (row['result'] as Map)['output'];
            if (output is Map &&
                output['error'] is Map &&
                (output['error'] as Map)['code'] == 'timed_out') {
              serverTimeouts++;
            }
          }
        }
        if (rows != null) {
          rows.add(row);
        } else {
          if (entry['schema_version'] == 5) {
            gameIds![row['id'] as String] = indexedLines!.length;
          }
          indexedLines!.add((offset: offset, length: length));
        }
        lineCount++;
        validated++;
        onProgress?.call({
          'phase': 'validating',
          'validated_items': validated,
          'total_items': total,
          'file': file.absolute.path,
          'line': lineCount + 1,
        });
        head = digest;
      }

      var lineOffset = 0;
      var cursor = 0;
      final lineBuffer = BytesBuilder(copy: false);
      await for (final chunk in file.openRead()) {
        for (final byte in chunk) {
          if (byte == 0x0a) {
            var bytes = lineBuffer.takeBytes();
            var length = bytes.length;
            if (length > 0 && bytes[length - 1] == 0x0d) {
              length--;
              bytes = Uint8List.sublistView(bytes, 0, length);
            }
            if (length > 0) {
              processLine(bytes, lineOffset, length);
            }
            cursor++;
            lineOffset = cursor;
          } else {
            lineBuffer.addByte(byte);
            cursor++;
          }
        }
      }
      if (lineBuffer.isNotEmpty) {
        var bytes = lineBuffer.takeBytes();
        var length = bytes.length;
        if (length > 0 && bytes[length - 1] == 0x0d) {
          length--;
          bytes = Uint8List.sublistView(bytes, 0, length);
        }
        if (length > 0) {
          processLine(bytes, lineOffset, length);
        }
      }
      if (lineCount != descriptor['count'] || head != descriptor['sha256']) {
        throw const FormatException('原题日志未完整封存或含额外请求');
      }
      if (entry['schema_version'] != 5) {
        final entrySummary = entry['summary'] as Map;
        if (entrySummary['valid'] != validCount ||
            entrySummary['failures'] != lineCount - validCount ||
            entrySummary['client_timeouts'] != clientTimeouts ||
            entrySummary['server_timeouts'] != serverTimeouts ||
            entrySummary['timeouts'] != clientTimeouts + serverTimeouts) {
          throw const FormatException('原题客户端覆盖与逐请求实际结果不一致');
        }
      }
      onProgress?.call({
        'phase': 'final_validation',
        'validated_items': validated,
        'total_items': total,
        'file': file.absolute.path,
      });
      if (lineIndexes != null) {
        lineIndexes[entry['id'] as String] = _JournalLineIndex(
          file.path,
          indexedLines!,
          gameIds!,
        );
        evaluations.add(
          entry['schema_version'] == 5
              ? BenchmarkRun.gameSnapshot(header: header, items: const [])
              : BenchmarkRun.questionSnapshot(header: header, items: const []),
        );
      } else {
        evaluations.add(BenchmarkRun.fromJson({...header, 'items': rows!}));
      }
    }
    if (document['schema_version'] == 3 || document['schema_version'] == 5) {
      return evaluations.single;
    }
    if (!BenchmarkRun._validDate(document['created_at']) ||
        !BenchmarkRunStatus.values.any(
          (status) => status.name == document['status'],
        )) {
      throw const FormatException('原题对照批次状态无效');
    }
    BenchmarkRun._validateBatchEvaluations(
      evaluations,
      mixed: document['schema_version'] == 7,
    );
    final rebuilt = BenchmarkRun.batch(
      id: id,
      createdAt: DateTime.parse(document['created_at'] as String),
      status: BenchmarkRunStatus.values.byName(document['status'] as String),
      evaluations: evaluations,
    );
    if (!BenchmarkRun._sameJson(document['summary'], rebuilt.summary) ||
        document['model'] != rebuilt.model ||
        document['source'] != 'comparison' ||
        document['channel'] != 'separate' ||
        document['timeout_us'] != rebuilt.timeout.inMicroseconds ||
        !BenchmarkRun._sameJson(document['suite'], rebuilt.suite) ||
        document['finished_at'] != null &&
            !BenchmarkRun._validDate(document['finished_at'])) {
      throw const FormatException('原题对照总记录与各独立结果不一致');
    }
    return BenchmarkRun._(
      Map<String, Object?>.unmodifiable({
        ...rebuilt.toJson(),
        'finished_at': document['finished_at'],
      }),
    );
  }
}

class _QuestionJournal {
  _QuestionJournal(BenchmarkRun evaluation)
    : model = evaluation.model,
      channel = evaluation.channel,
      source = evaluation.source,
      timeout = evaluation.timeout,
      suite = evaluation.suite,
      createdAt = evaluation.createdAt,
      id = evaluation.id;
  static const emptyHead =
      '0000000000000000000000000000000000000000000000000000000000000000';
  final String model, channel, source, id;
  final Duration timeout;
  final Map<String, Object?> suite;
  final DateTime createdAt;
  final ids = <String>{};
  int count = 0, bytes = 0;
  String head = emptyHead;
  bool matches(BenchmarkRun evaluation) =>
      evaluation.id == id &&
      evaluation.model == model &&
      evaluation.channel == channel &&
      evaluation.source == source &&
      evaluation.timeout == timeout &&
      evaluation.createdAt == createdAt &&
      BenchmarkRun._sameJson(evaluation.suite, suite);
}

class _RowPrefix extends ListBase<Map<String, Object?>> {
  _RowPrefix(this._rows, this._length);
  final List<Map<String, Object?>> _rows;
  final int _length;
  @override
  int get length => _length;
  @override
  set length(int value) => throw UnsupportedError('immutable benchmark rows');
  @override
  Map<String, Object?> operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return _rows[index];
  }

  @override
  void operator []=(int index, Map<String, Object?> value) =>
      throw UnsupportedError('immutable benchmark rows');
}

class _JournalLineIndex {
  _JournalLineIndex(this.path, this.lines, this.gameIds);
  final String path;
  final List<({int offset, int length})> lines;
  final Map<String, int> gameIds;
}
