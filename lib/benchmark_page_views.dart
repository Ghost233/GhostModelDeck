part of 'benchmark_page.dart';

extension _BenchmarkPageViews on _BenchmarkPageState {
  String _status(BenchmarkRunStatus status) => switch (status) {
    BenchmarkRunStatus.running => '运行中',
    BenchmarkRunStatus.completed => '完整执行',
    BenchmarkRunStatus.failed => '失败',
    BenchmarkRunStatus.cancelled => '已取消 · 未完成',
    BenchmarkRunStatus.interrupted => '已中断 · 未完成',
    BenchmarkRunStatus.targetUnavailable => '对象不可用 · 未完成',
  };

  String _percent(Object? value) =>
      value is num ? '${(value * 100).toStringAsFixed(2)}%' : '未完成，不发布完整分数';

  String _summaryText(String value) => value.length <= 512
      ? value
      : '${String.fromCharCodes(value.runes.take(512))}…（完整内容见文件）';

  Widget _facts(Map<String, Object?> values) {
    final scalars = values.entries
        .where(
          (entry) =>
              entry.value is String ||
              entry.value is num ||
              entry.value is bool,
        )
        .toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final entry in scalars.take(BenchmarkController.pageSize))
          Text(
            '${entry.key}：${_summaryText(entry.value.toString())}',
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
        if (scalars.length > BenchmarkController.pageSize)
          const Text('完整字段保留在记录文件中。'),
      ],
    );
  }

  Map<String, Object?> _rowSummary(
    BenchmarkRun record,
    Map<String, Object?> row,
  ) => {
    for (final key in const [
      'id',
      'index',
      'status',
      'category',
      'difficulty',
      'gold',
      'prediction',
      'elapsed_us',
      'error',
      'complete',
      'costKnown',
      'pair_id',
      'dimension',
      'group',
      'relation',
      'kind',
      'attempted',
      'total',
      'expected',
      'planned',
      'n',
      'correct',
      'accuracy',
      'scoreMae',
      'brier',
      'ece',
      'http_status',
      'phase',
    ])
      if (row.containsKey(key)) key: row[key],
    if (row['metadata'] is Map)
      'metadata': {
        for (final key in const [
          'source',
          'category',
          'case',
          'question_type',
          'primitive',
        ])
          if ((row['metadata'] as Map).containsKey(key))
            key: (row['metadata'] as Map)[key],
      },
    if (record.isGameRun && row['result'] is Map)
      'result': {
        for (final entry in (row['result'] as Map).entries)
          if (entry.value is num || entry.value is bool)
            entry.key as String: entry.value,
      },
  };

  Widget _path(String label, String path, String key) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(label),
          TextButton.icon(
            key: Key(key),
            onPressed: () => _controller.reveal(path),
            icon: const Icon(Icons.folder_open, size: 18),
            label: const Text('在 Finder 中显示'),
          ),
        ],
      ),
      SelectableText(path),
    ],
  );

  Widget _recordFiles(BenchmarkRun owner) {
    final session = _controller.historySession;
    final active = _controller.activeFilesId == owner.id
        ? _controller.activeFiles
        : const <String>[];
    final journals = session?.journalFilePaths ?? active.skip(1).toList();
    final path =
        session?.recordFilePath ??
        active.firstOrNull ??
        _controller.recordFilePathFor(owner);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text('完整输入、响应、分组、运行身份和原始录像保留在文件中；页面只显示摘要。'),
        _path('评测记录', path, 'benchmark-record-reveal'),
        for (final entry in journals.indexed)
          _path(
            '逐项日志 ${entry.$1 + 1}',
            entry.$2,
            'benchmark-journal-reveal-${entry.$1}',
          ),
        if (_controller.exportedFile != null)
          _path('完整导出', _controller.exportedFile!, 'benchmark-export-reveal'),
      ],
    );
  }

  int _rowCount(BenchmarkRun record) {
    final session = _controller.historySession;
    if (session != null) {
      return _controller.detail == 1
          ? session.itemCount(record.id)
          : record.isGameRun
          ? session.warmupCount(record.id)
          : session.groupCount(record.id);
    }
    if (_controller.detail == 1) return record.items.length;
    if (record.isGameRun) {
      return (record.toJson()['warmup_calls'] as List).length;
    }
    return record.groups.length;
  }

  List<Map<String, Object?>> _visibleRows(BenchmarkRun record) {
    if (_controller.historySession != null) return _controller.detailRows;
    final rows = _controller.detail == 1
        ? record.items
        : record.isGameRun
        ? (record.toJson()['warmup_calls'] as List).cast<Map<String, Object?>>()
        : record.groups;
    return rows
        .skip(_controller.detailPage * BenchmarkController.pageSize)
        .take(BenchmarkController.pageSize)
        .map((row) => _rowSummary(record, row))
        .toList();
  }

  Widget _pagination(int count) => Wrap(
    spacing: 12,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text(
        '第 ${_controller.detailPage + 1} / ${count == 0 ? 1 : (count + BenchmarkController.pageSize - 1) ~/ BenchmarkController.pageSize} 页 · 共 $count 条 · 每页 ${BenchmarkController.pageSize} 条',
        key: const Key('benchmark-detail-pagination'),
      ),
      TextButton(
        key: const Key('benchmark-detail-previous'),
        onPressed: _controller.detailLoading || _controller.detailPage == 0
            ? null
            : () => _controller.selectDetail(
                _controller.detail,
                page: _controller.detailPage - 1,
              ),
        child: const Text('上一页'),
      ),
      TextButton(
        key: const Key('benchmark-detail-next'),
        onPressed:
            _controller.detailLoading ||
                (_controller.detailPage + 1) * BenchmarkController.pageSize >=
                    count
            ? null
            : () => _controller.selectDetail(
                _controller.detail,
                page: _controller.detailPage + 1,
              ),
        child: const Text('下一页'),
      ),
    ],
  );

  String _sourceItemDescription(Map<String, Object?> item) {
    final metadata = item['metadata'] is Map
        ? item['metadata'] as Map
        : const {};
    return _summaryText(
      '${metadata['source'] ?? metadata['category'] ?? metadata['case'] ?? '原任务'} · ${metadata['question_type'] ?? metadata['primitive'] ?? '原请求组'}',
    );
  }

  String _sourceGroupId(Map<String, Object?> group, int index) {
    if (group['dimension'] is String && group['group'] is String) {
      return '${group['dimension']}/${group['group']}';
    }
    if (group['relation'] is String) return group['relation'] as String;
    return 'original-$index';
  }

  Widget _detailList(BenchmarkRun record) {
    final rows = _visibleRows(record);
    final question = record.isQuestionRun;
    final items = _controller.detail == 1;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _pagination(_rowCount(record)),
        if (_controller.detailLoading) const LinearProgressIndicator(),
        if (_controller.detailLoading) const Text('后台读取并核对当前页摘要…'),
        SizedBox(
          height: 430,
          child: ListView.builder(
            key: ValueKey(
              '${items ? 'benchmark-items' : 'benchmark-groups'}-${record.id}',
            ),
            itemCount: rows.length,
            itemBuilder: (context, index) {
              final row = rows[index];
              final id = items
                  ? row['id'] as String
                  : record.isGameRun
                  ? '${row['id'] ?? index}'
                  : question
                  ? _sourceGroupId(
                      row,
                      _controller.detailPage * BenchmarkController.pageSize +
                          index,
                    )
                  : row['pair_id'] as String;
              return ExpansionTile(
                key: Key('benchmark-${items ? 'item' : 'group'}-$id'),
                title: Text(
                  items
                      ? record.isGameRun
                            ? '第 ${row['index']} 局 · ${row['complete'] == true ? '完整' : '部分录像'}'
                            : '$id · ${row['status']}'
                      : record.isGameRun
                      ? '预热调用 $id · ${row['http_status'] ?? row['error'] ?? '已记录'}'
                      : question
                      ? '${row['dimension'] ?? row['kind'] ?? row['relation'] ?? '原分组'} · ${row['group'] ?? row['category'] ?? id}'
                      : '$id · ${row['attempted']} / 2',
                ),
                subtitle: items && !record.isGameRun
                    ? Text(
                        question
                            ? '${_sourceItemDescription(row)} · ${row['elapsed_us']} μs'
                            : '${row['category']} · ${row['difficulty']} · 原标签 ${row['gold']} · 预测 ${row['prediction'] ?? '无有效预测'} · ${row['elapsed_us']} μs',
                      )
                    : null,
                children: [
                  _facts(row),
                  if (row['result'] is Map)
                    _facts(Map<String, Object?>.from(row['result'] as Map)),
                  if (items && record.isGameRun && widget.gameWork != null)
                    TextButton.icon(
                      key: Key('benchmark-game-replay-$id'),
                      onPressed: () => _replay(record, id),
                      icon: const Icon(Icons.replay),
                      label: const Text('回放本局 / 独立核对'),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _report(BenchmarkRun record) {
    if (!record.isBatch) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _evaluationReport(record, owner: record),
          _recordFiles(record),
        ],
      );
    }
    final evaluations = record.evaluations;
    final comparisons = record.comparisons;
    final resultPage = _controller.resultPage.clamp(
      0,
      (evaluations.length - 1) ~/ BenchmarkController.pageSize,
    );
    final comparisonPage = _controller.comparisonPage.clamp(
      0,
      comparisons.isEmpty
          ? 0
          : (comparisons.length - 1) ~/ BenchmarkController.pageSize,
    );
    final selected =
        evaluations[_controller.evaluationIndex.clamp(
          0,
          evaluations.length - 1,
        )];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '对照批次 · ${_status(record.status)}',
          key: const Key('benchmark-batch-status'),
        ),
        Text(
          '${record.model} · 已执行 ${record.summary['attempted']} / ${record.summary['expected']} · 按对象、基准和通道顺序',
        ),
        if (record.status == BenchmarkRunStatus.running)
          LinearProgressIndicator(
            value:
                (record.summary['attempted'] as int) /
                (record.summary['expected'] as int),
          ),
        _summaryPages(
          'benchmark-results',
          evaluations.length,
          resultPage,
          _controller.setResultPage,
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (
              var index = resultPage * BenchmarkController.pageSize;
              index < evaluations.length &&
                  index < (resultPage + 1) * BenchmarkController.pageSize;
              index++
            )
              ChoiceChip(
                key: Key('benchmark-result-$index'),
                label: Text(
                  '${evaluations[index].model} · ${_controller.suiteNames[evaluations[index].suite['id']] ?? evaluations[index].suite['id']} · ${evaluations[index].channel.toUpperCase()} · ${_status(evaluations[index].status)}',
                ),
                selected: index == _controller.evaluationIndex,
                onSelected: (_) => _controller.selectEvaluationIndex(index),
              ),
          ],
        ),
        const Text('委员会收益与代价：仅比较同批完整结果及同一通道；名称不代表速度、难度或质量。'),
        if (comparisons.isEmpty) const Text('选择同批原生模型及委员会后可显示对照。'),
        _summaryPages(
          'benchmark-comparisons',
          comparisons.length,
          comparisonPage,
          _controller.setComparisonPage,
        ),
        for (final comparison
            in comparisons
                .skip(comparisonPage * BenchmarkController.pageSize)
                .take(BenchmarkController.pageSize))
          Text(
            '${comparison['suite']} · ${comparison['council']} 对 ${comparison['native']} · ${(comparison['channel'] as String).toUpperCase()} · '
            '${comparison['comparable'] == true ? "accuracy Δ ${comparison['accuracy_delta']} / pair accuracy Δ ${comparison['pair_accuracy_delta']} · P50 Δ ${comparison['latency_success_p50_ms_delta']} ms / P95 Δ ${comparison['latency_success_p95_ms_delta']} ms · 失败 Δ ${comparison['failures_delta']}" : "未完成，不能计算完整成绩差值"}',
          ),
        const Text('成功席位覆盖：未在性能请求中取得公开席位证据，未知；配置成员数不表示成功席位数。'),
        const SizedBox(height: 12),
        _evaluationReport(selected, owner: record),
        _recordFiles(record),
      ],
    );
  }

  Widget _summaryPages(
    String key,
    int total,
    int page,
    void Function(int) select,
  ) => total <= BenchmarkController.pageSize
      ? const SizedBox.shrink()
      : Wrap(
          spacing: 12,
          children: [
            Text('第 ${page + 1} 页 · 共 $total 项'),
            TextButton(
              key: Key('$key-previous'),
              onPressed: page == 0 ? null : () => select(page - 1),
              child: const Text('上一页'),
            ),
            TextButton(
              key: Key('$key-next'),
              onPressed: (page + 1) * BenchmarkController.pageSize >= total
                  ? null
                  : () => select(page + 1),
              child: const Text('下一页'),
            ),
          ],
        );

  List<Widget> _sourceMetrics(
    String id,
    Map<String, Object?> score,
  ) => switch (id) {
    'jeval' => [
      Text(
        '原 accuracy：${_percent(score['accuracy'])}',
        key: const Key('benchmark-accuracy'),
      ),
      Text('原 score MAE：${score['scoreMae'] ?? '未完成或无有效 score 判断'}'),
      Text(
        '分类概率覆盖 ${score['probabilityCount'] ?? '未封存'} / ${score['classificationTotal'] ?? '原分类分母'} · Brier ${score['brier'] ?? '未完成或无适用分布'} · ECE ${score['ece'] ?? '未完成或无适用分布'}',
      ),
      const Text('返回 score、众数、概率期望与四舍五入分别保留；MAE使用原返回值。'),
    ],
    'coherence' => [
      Text('原一致性（binary）：${_percent(score['overall'])}'),
      Text(
        '原一致性（graded）：${_percent(score['graded'] is Map ? (score['graded'] as Map)['overall'] : null)}',
      ),
      Text(
        '关系已评分 ${score['judged_tests'] ?? '未封存'} / 12000 · 未评分 ${score['unscored_tests'] ?? '未封存'}；完整容差、适用覆盖及各维度原分数见身份与摘要。',
      ),
      const Text('一致性分与准确率、校准、实时性能分别表达。'),
    ],
    'adversarial' => [
      const Text('原扰动指标：干净 / 已发布攻击 / 独立重复控制；翻转、偏移、噪声及注入槽分别保留。'),
      const Text('人工复核标签与模型共识标签分开；共识不是独立正确率真值，协议拒绝不计抗扰动成功。'),
    ],
    _ => const [],
  };

  Widget _evaluationReport(BenchmarkRun record, {required BenchmarkRun owner}) {
    if (record.isGameRun) return _gameReport(record, owner: owner);
    final summary = record.summary;
    final completed = summary['complete'] == true;
    final question = record.isQuestionRun;
    final expected = summary['expected'] ?? 400;
    final sourceSummary = question
        ? record.toJson()['source_summary'] as Map<String, Object?>
        : const <String, Object?>{};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('批次报告', style: Theme.of(context).textTheme.titleLarge),
        Text(
          '${record.model} · ${record.channel.toUpperCase()} · ${_status(record.status)}',
          key: const Key('benchmark-current-status'),
        ),
        Text(
          '批次：${record.id} · ${record.createdAt.toLocal()} · 客户端期限 ${record.timeout.inMilliseconds} ms',
        ),
        Text(
          '${completed ? '完整执行' : '未完成'} · 已执行 ${summary['attempted']} / $expected · 有效 ${summary['valid']} · 失败 ${summary['failures']} · 缺失 ${summary['missing']}',
          key: const Key('benchmark-coverage'),
        ),
        if (record.status == BenchmarkRunStatus.running)
          LinearProgressIndicator(
            value: (summary['attempted'] as int) / (expected as int),
          ),
        if (!question) ...[
          Text(
            '原 accuracy：${_percent(summary['accuracy'])}',
            key: const Key('benchmark-accuracy'),
          ),
          Text(
            '原 pair accuracy：${_percent(summary['pair_accuracy'])}',
            key: const Key('benchmark-pair-accuracy'),
          ),
          const Text('完整成绩使用全部 400 题及 200 对作为分母；失败回答仍计入覆盖，两个题都正确才计成对正确。'),
          Text(
            '超时 ${summary['timeouts']}（客户端 ${summary['client_timeouts'] ?? '未记录'} / 服务端 ${summary['server_timeouts'] ?? '未记录'}） · 不可用回答 ${summary['unusable']} · 正确 ${summary['correct']} / 400 · 成对正确 ${summary['pairs_correct']} / 200',
          ),
          Text(
            '辅助指标：成功返回端到端 P50 ${summary['latency_success_p50_ms'] ?? '不可用'} ms · P95 ${summary['latency_success_p95_ms'] ?? '不可用'} ms',
          ),
          Text(
            '概率覆盖 ${summary['probability_coverage']} / 400 · 标签来源：${summary['label_source']}',
          ),
          if (completed && summary['brier'] != null)
            Text('辅助概率指标 Brier：${summary['brier']} · ECE：${summary['ece']}'),
        ] else ...[
          ..._sourceMetrics(record.suite['id'] as String, sourceSummary),
          Text(
            '客户端超时 ${summary['timeouts']}（客户端 ${summary['client_timeouts']} / 服务端 ${summary['server_timeouts']}）；原评分适用失败与协议失败在原分组中分别保留。',
          ),
          Text(
            '成功返回端到端 P50 ${summary['latency_success_p50_ms'] ?? "不可用"} ms · P95 ${summary['latency_success_p95_ms'] ?? "不可用"} ms',
          ),
          const Text('完整成绩使用固定原题分母；未完成不发布完整分数，原字段、失败与来源分组均保留。'),
        ],
        if (summary['error'] != null) Text('批次错误：${summary['error']}'),
        const SizedBox(height: 12),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            for (final entry in [
              (0, 'benchmark-detail-summary', '身份与摘要'),
              (1, 'benchmark-detail-items', '逐题记录'),
              (2, 'benchmark-detail-groups', question ? '原分组' : '成对记录'),
            ])
              ChoiceChip(
                key: Key(entry.$2),
                label: Text(entry.$3),
                selected: _controller.detail == entry.$1,
                onSelected: (_) => _controller.selectDetail(entry.$1),
              ),
            TextButton.icon(
              key: const Key('benchmark-export'),
              onPressed:
                  _controller.fileBusy ||
                      owner.status == BenchmarkRunStatus.running
                  ? null
                  : _export,
              icon: const Icon(Icons.save_alt),
              label: const Text('导出 JSON'),
            ),
            TextButton.icon(
              key: const Key('benchmark-delete'),
              onPressed:
                  _controller.fileBusy ||
                      owner.status == BenchmarkRunStatus.running
                  ? null
                  : _delete,
              icon: const Icon(Icons.delete_outline),
              label: const Text('删除历史'),
            ),
          ],
        ),
        if (_controller.detail == 0)
          ExpansionTile(
            title: const Text('固定来源 / 原评分 / 运行身份摘要'),
            children: [
              _facts(record.suite),
              _facts(record.identity),
              _facts(summary),
              if (question) _facts(sourceSummary),
            ],
          ),
        if (_controller.detail != 0) _detailList(record),
        if (_controller.fileStatus != null)
          Text(
            _controller.fileStatus!,
            key: const Key('benchmark-file-status'),
          ),
      ],
    );
  }

  Widget _gameReport(BenchmarkRun record, {required BenchmarkRun owner}) {
    final summary = record.summary;
    final source = record.toJson()['source_summary'];
    final client = record.toJson()['client_summary'] as Map;
    final activeTarget = widget.gameWork?.activeTarget;
    final live =
        owner.id == widget.runner.current?.id &&
        widget.runner.running &&
        record.status == BenchmarkRunStatus.running &&
        activeTarget?['model'] == record.model &&
        activeTarget?['channel'] == record.channel;
    final frame = live ? widget.gameWork?.latestFrame : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Jevman 原100局报告', style: Theme.of(context).textTheme.titleLarge),
        Text(
          '${record.model} · ${record.channel.toUpperCase()} · ${_status(record.status)}',
          key: const Key('benchmark-current-status'),
        ),
        Text(
          '批次：${record.id} · ${record.createdAt.toLocal()} · 决策固定2秒 / warmup30秒',
        ),
        Text(
          '${summary['complete'] == true ? '完整执行' : '未完成'} · 已执行 ${summary['attempted']} / 100 · 完整局 ${summary['valid']} · 部分录像 ${summary['failures']} · 缺失 ${summary['missing']}',
          key: const Key('benchmark-coverage'),
        ),
        if (record.status == BenchmarkRunStatus.running)
          LinearProgressIndicator(value: (summary['attempted'] as int) / 100),
        if (frame != null)
          Text(
            '当前第 ${frame['game']} 局 · 帧 ${frame['frame']} · 原playingSeconds ${frame['playingSeconds']} · ${frame['status']}',
            key: const Key('benchmark-game-live-progress'),
          ),
        if (live && widget.gameWork != null)
          TextButton.icon(
            key: const Key('benchmark-game-watch'),
            onPressed: () => _watchGame(),
            icon: const Icon(Icons.visibility),
            label: const Text('观看当前实际游戏'),
          ),
        const Text('模型决策与greedy fallback分别统计；未完成不发布完整100局成绩。时间、用量、费用未知项保持未知。'),
        Text(
          '辅助指标：正式局成功公开调用端到端 P50 ${summary['latency_success_p50_ms'] ?? '不可用'} ms · P95 ${summary['latency_success_p95_ms'] ?? '不可用'} ms · 耗时样本 ${client['latency_success_samples'] ?? '未知'} / ${client['game_successes'] ?? '未知'} 次成功调用 · 覆盖率 ${client['latency_success_coverage'] ?? '未知'}（包含发现与请求；排除预热、失败和超时）',
          key: const Key('benchmark-game-latency-distribution'),
        ),
        if (summary['error'] != null) Text('批次错误：${summary['error']}'),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            for (final entry in const [
              (0, 'benchmark-detail-summary', '身份与原成绩'),
              (1, 'benchmark-detail-items', '逐局记录'),
              (2, 'benchmark-detail-groups', '预热与公开调用'),
            ])
              ChoiceChip(
                key: Key(entry.$2),
                label: Text(entry.$3),
                selected: _controller.detail == entry.$1,
                onSelected: (_) => _controller.selectDetail(entry.$1),
              ),
            TextButton.icon(
              key: const Key('benchmark-export'),
              onPressed:
                  _controller.fileBusy ||
                      owner.status == BenchmarkRunStatus.running
                  ? null
                  : _export,
              icon: const Icon(Icons.save_alt),
              label: const Text('导出 JSON'),
            ),
            TextButton.icon(
              key: const Key('benchmark-delete'),
              onPressed:
                  _controller.fileBusy ||
                      owner.status == BenchmarkRunStatus.running
                  ? null
                  : _delete,
              icon: const Icon(Icons.delete_outline),
              label: const Text('删除历史'),
            ),
          ],
        ),
        if (_controller.detail == 0)
          ExpansionTile(
            title: const Text('固定游戏 / 原独立成绩 / 运行身份摘要'),
            children: [
              _facts(record.suite),
              _facts(record.identity),
              _facts(summary),
              if (source is Map) _facts(Map<String, Object?>.from(source)),
              _facts(Map<String, Object?>.from(client)),
            ],
          ),
        if (_controller.detail != 0) _detailList(record),
        if (_controller.fileStatus != null)
          Text(
            _controller.fileStatus!,
            key: const Key('benchmark-file-status'),
          ),
      ],
    );
  }
}
