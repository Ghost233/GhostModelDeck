import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../storage/model_library.dart';
import 'engine_launch_configuration.dart';
import 'engine_parameter_recognition.dart';
import 'splash_preparation.dart';

int _ceil(int a, int b) => (a + b - 1) ~/ b;

/// A plan is computed from these files and the effective draft, never from a session.
class SplashPlanRequest {
  SplashPlanRequest(
    this.python,
    this.engine,
    this.library,
    this.asset,
    this.draft,
    this.rules,
  );
  final File python, library;
  final Directory engine;
  final LibraryArtifact asset;
  final EngineLaunchConfiguration draft;
  final EngineParameterRecognition rules;
  bool sameInput(SplashPlanRequest other) =>
      python.path == other.python.path &&
      library.path == other.library.path &&
      engine.path == other.engine.path &&
      asset.id == other.asset.id &&
      listEquals(asset.files, other.asset.files) &&
      draft.loadingIdentity == other.draft.loadingIdentity &&
      rules.contentFingerprint == other.rules.contentFingerprint &&
      rules.hasObservedHelp == other.rules.hasObservedHelp;

  List<String> arguments() {
    final all = draft
        .command(executable: '', modelPath: '', recognition: rules)
        .arguments;
    // Only the resource settings go to the isolated parser. No server options or credentials.
    return [
      for (final key in const [
        '--max-context',
        '--max-memory',
        '--max-concurrent-requests',
        '--max-cache-disk',
        '--kv-format',
        '--weights',
        '--state-format',
        '--cached-states',
        '--activations',
        '--verify-rows',
        '--ple-memory',
        '--expert-memory',
        '--sparse-kv-memory',
        '--loop-adapter',
      ])
        if (draft.argumentValue(key, recognition: rules) case final value?) ...[
          key,
          value,
        ],
      for (final flag in const ['--persistent-cache', '--disable-ane'])
        if (all.contains(flag)) flag,
    ];
  }

  Future<SplashMemoryEstimate> resolve({Directory? tools}) async {
    final location =
        tools ??
        Directory(
          '${File(Platform.resolvedExecutable).parent.parent.path}/Resources/SplashPlanner',
        );
    final draftDir = draft.drafter?.path;
    if (draft.drafter?.enabled != true ||
        draftDir == null ||
        draftDir.isEmpty) {
      throw const FormatException('请选择 DFlash2 草稿目录以计算权重和每路状态。');
    }
    final gguf = asset.format == 'GGUF';
    final files =
        asset.files
            .where(
              (f) => f.path.toLowerCase().endsWith(
                gguf ? '.gguf' : '.safetensors',
              ),
            )
            .map((f) => f.path)
            .toList()
          ..sort();
    if (files.isEmpty) throw const FormatException('未找到本地权重文件。');
    final projectors = gguf
        ? await splashProjectorCandidates(asset, draft.splashVision)
        : <String>[];
    if (gguf && draft.splashVision.enabled && projectors.length != 1) {
      throw const FormatException('请指定视觉投影文件。');
    }
    final request = jsonEncode({
      'files': files,
      'format': asset.format,
      'draft': draftDir,
      'projector': projectors.singleOrNull,
      'vision': draft.splashVision.enabled,
      'args': arguments(),
    });
    final process = await Process.start(python.path, [
      '-IB',
      '${location.path}/plan.py',
      engine.path,
      '${location.path}/gmd-plan',
      library.path,
    ]);
    final output = process.stdout.transform(utf8.decoder).join();
    final error = process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .join();
    try {
      process.stdin.add(utf8.encode(request));
      await process.stdin.close();
      final exit = await process.exitCode.timeout(const Duration(seconds: 18));
      final text = await output, detail = (await error).trim();
      if (exit != 0) {
        throw FormatException(
          detail.isEmpty ? '无法读取模型结构，请检查引擎及模型文件。' : detail.split('\n').last,
        );
      }
      return SplashMemoryEstimate.decode(jsonDecode(text));
    } on TimeoutException {
      process.kill();
      rethrow;
    }
  }
}

/// Independent full-length requests after spill, excluding allocator slack.
class SplashSpillEstimate {
  const SplashSpillEstimate._(this.plan);
  final SplashMemoryEstimate plan;
  Map<String, int> get _p => plan.profile;
  int get fullPages =>
      plan.lanes *
      math.min(
        plan.blocks,
        _p["dense_pages"]! + _p["window_pages"]! + 2 * _p["group_pages"]!,
      );
  int get full => fullPages * _p["kv_page_bytes"]!;
  int get indices =>
      (plan.lanes * plan.blocks - fullPages) * _p["kv_index_page_bytes"]!;
  int get lookup =>
      plan.lanes * (plan.context + _p["scratch"]!) * _p["lookup"]!;
  // hot_limit_bytes accounts for the floor of all decoding lanes,
  // including explicit hot cache targets. Staging shares the same memory.
  int get readers => math.max(_p["hot_limit_bytes"]!, _p["staging_bytes"]!);
  int get total =>
      plan.fixed +
      plan.states +
      _p["runway"]! +
      full +
      indices +
      lookup +
      readers;
  int get disk =>
      plan.lanes *
      (_ceil(plan.context, plan.pageTokens) * _p["slot_bytes"]! +
          _p["stateSlotBytes"]!);
  int get quota => _p["diskBytes"]!;
  bool get automatic => _p["autoDisk"] == 1;
}

class SplashMemoryEstimate {
  SplashMemoryEstimate._(this.profile, this.format);
  final Map<String, int> profile;
  final String format;
  static const fixedFields = [
    'target_weights_bytes',
    'draft_weights_bytes',
    'vision_weights_bytes',
    'shared_prefill_bytes',
    'shared_decode_bytes',
    'pipeline_reserve_bytes',
    'runtime_overhead_reserve_bytes',
    'streamed_table_bytes',
    'ane_ffn_bytes',
    'state_staging_bytes',
    'host_held_back_bytes',
  ];
  static SplashMemoryEstimate decode(Object? raw) {
    const bad = FormatException('静态规划器返回了不完整的布局。');
    if (raw is! Map || raw['plan'] is! Map) throw bad;
    final plan = raw['plan'] as Map;
    final b = plan['budget'], m = plan['model'];
    if (plan['valid'] != true ||
        b is! Map ||
        m is! Map ||
        m['kv_format'] is! String) {
      throw bad;
    }
    final spill = b['kv_spill'];
    if (spill != null && spill is! Map) throw bad;
    int number(Object? n) {
      if (n is! int || n < 0 || n > 1 << 52) throw bad;
      return n;
    }

    final requested = number(raw["requested"]);
    final maximum = number(plan["maximum_context_tokens"]);
    final context = requested == 0 ? maximum : requested;
    if (context > 1 << 32 || maximum == 0) throw bad;
    final values = <String, int>{
      for (final k in [
        ...fixedFields,
        'fixed_runtime_bytes',
        'maximum_batch_width',
        'lane_state_bytes',
        'kv_page_tokens',
        'kv_page_bytes',
        'kv_extent_pages',
        'hard_budget_bytes',
      ])
        k: number(b[k]),
      for (final k in [
        'tables',
        'scratch',
        'lookup',
        'windowFloor',
        'windowUnit',
      ])
        k: number(raw[k]),
      "context": context,
      "maximum": maximum,
      if (spill is Map) ...{
        for (final key in [
          "dense_pages",
          "window_pages",
          "group_pages",
          "slot_bytes",
          "hot_target_bytes",
          "hot_limit_bytes",
          "staging_bytes",
        ])
          key: number(spill[key]),
        "kv_index_page_bytes": number(b["kv_index_page_bytes"]),
        "diskBytes": number(raw["diskBytes"]),
        "stateSlotBytes": number(raw["stateSlotBytes"]),
        "autoDisk": switch (raw["automaticDisk"]) {
          true => 1,
          false => 0,
          _ => throw bad,
        },
      },
      'runway': spill is Map ? number(spill['index_runway_bytes']) : 0,
    };
    if ([
          'maximum_batch_width',
          'kv_page_tokens',
          'kv_page_bytes',
          'kv_extent_pages',
          'hard_budget_bytes',
          'context',
        ].any((k) => values[k] == 0) ||
        fixedFields.fold<int>(0, (s, k) => s + values[k]!) !=
            values['fixed_runtime_bytes']) {
      throw bad;
    }
    if (spill is Map &&
        (values["windowUnit"] != 0 ||
            [
              "slot_bytes",
              "kv_index_page_bytes",
              "diskBytes",
              "hot_limit_bytes",
            ].any((k) => values[k] == 0) ||
            values["kv_index_page_bytes"]! > values["kv_page_bytes"]! ||
            values["hot_target_bytes"]! > values["hot_limit_bytes"]!)) {
      throw bad;
    }
    return SplashMemoryEstimate._(
      Map.unmodifiable(values),
      m['kv_format'] as String,
    );
  }

  SplashSpillEstimate? get spill =>
      profile.containsKey("diskBytes") ? SplashSpillEstimate._(this) : null;
  int get lanes => profile['maximum_batch_width']!;
  int get limit => profile['hard_budget_bytes']!;
  int get context => profile['context']!;
  int get extent => profile['kv_extent_pages']!;
  int get pageTokens => profile['kv_page_tokens']!;
  int get blocks => _ceil(context + profile['scratch']!, pageTokens);
  int get windowPages =>
      lanes *
      profile['windowUnit']! *
      math.min(blocks, profile['windowFloor']!);
  int get pages => lanes * blocks + windowPages;
  int get groups => _ceil(pages, extent);
  int get allocatedPages => groups * extent;
  int get kv => allocatedPages * profile['kv_page_bytes']!;
  int get lookup =>
      (allocatedPages - windowPages) * pageTokens * profile['lookup']!;
  int get fixed => profile['fixed_runtime_bytes']! + profile['tables']!;
  int get states => lanes * profile['lane_state_bytes']!;
  int get planned => fixed + states + kv + lookup + profile['runway']!;
  int get remaining => limit - planned;
}
