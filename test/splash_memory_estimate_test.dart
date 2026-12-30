import 'dart:io';

import 'package:flutter/material.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/splash_memory_estimate.dart';
import 'package:ghost_model_deck/ui/parameter_editor.dart';
import 'package:ghost_model_deck/ui/splash_memory_panel.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:flutter_test/flutter_test.dart';

// Expected static costs from 10.0.3, no server response or persisted state.
final sample = <String, dynamic>{
  "tables": 589824,
  "scratch": 15,
  "lookup": 89,
  "windowFloor": 0,
  "windowUnit": 0,
  "requested": 262144,
  "plan": {
    "valid": true,
    "model": {"kv_format": "nvfp4"},
    "budget": {
      "hard_budget_bytes": 23622320128,
      "target_weights_bytes": 16481190912,
      "draft_weights_bytes": 406208512,
      "vision_weights_bytes": 901939200,
      "maximum_batch_width": 2,
      "lane_state_bytes": 169672704,
      "shared_prefill_bytes": 775438336,
      "shared_decode_bytes": 88260608,
      "pipeline_reserve_bytes": 268435456,
      "runtime_overhead_reserve_bytes": 536870912,
      "streamed_table_bytes": 199903560,
      "ane_ffn_bytes": 0,
      "state_staging_bytes": 20709376,
      "host_held_back_bytes": 0,
      "fixed_runtime_bytes": 19678956872,
      "cached_states_bytes": 0,
      "kv_page_tokens": 32,
      "kv_page_bytes": 204800,
      "kv_extent_pages": 384,
      "kv_smallest_extent_pages": 384,
      "kv_extent_bytes": 78643200,
      "kv_index_page_bytes": 20480,
      "concurrent_requests": 2,
      "kv_spill": null,
    },
    "maximum_context_tokens": 262144,
  },
};
final rules = EngineParameterRecognition.builtIn(family: EngineFamily.splash);
EngineLaunchConfiguration draft({String text = ''}) =>
    EngineLaunchConfiguration(
      family: EngineFamily.splash,
      formValues: {'--max-context': '262144', '--max-memory': '22G'},
      argumentText: text,
    );
SplashMemoryEstimate estimate({
  int tokens = 262144,
  int extent = 384,
  int budget = 22,
}) => SplashMemoryEstimate.decode({
  ...sample,
  'requested': tokens,
  'plan': {
    ...sample['plan'] as Map,
    'budget': {
      ...sample['plan']['budget'] as Map,
      'hard_budget_bytes': budget << 30,
      'kv_extent_pages': extent,
    },
  },
});
Widget editor(SplashMemoryEstimate e) => MaterialApp(
  home: Scaffold(
    body: Padding(
      padding: const EdgeInsets.all(20),
      child: ParameterEditor(
        family: EngineFamily.splash,
        formValues: draft().formValues,
        generationValues: const {},
        onFormChanged: (_) {},
        onGenerationChanged: (_) {},
        onDrafterChanged: (_) {},
        showDrafter: false,
        showGeneration: false,
        memoryPreview: SplashMemoryPanel(e),
      ),
    ),
  ),
);
Map<String, dynamic> spillSample({int lanes = 4, int disk = 32}) => {
  ...sample,
  "requested": 524288,
  "diskBytes": disk << 30,
  "stateSlotBytes": 20709376,
  "automaticDisk": false,
  "plan": {
    ...sample["plan"] as Map,
    "maximum_context_tokens": 524288,
    "budget": {
      ...sample["plan"]["budget"] as Map,
      "maximum_batch_width": lanes,
      "kv_spill": {
        "index_runway_bytes": 19660800,
        "dense_pages": 64,
        "window_pages": 64,
        "group_pages": 256,
        "slot_bytes": 360448,
        "hot_target_bytes": 637009920,
        "hot_limit_bytes": lanes == 4 ? 943718400 : 3220439040,
        "staging_bytes": 637009920,
      },
    },
  },
};
void main() {
  test(
    "SSD shares readers and counts complete pages, index and state slots",
    () {
      final e = SplashMemoryEstimate.decode(spillSample());
      final s = e.spill!;
      expect(s.fullPages, 2560);
      expect(s.indices, 4 * (16385 - 640) * 20480);
      expect(s.full, 2560 * 204800);
      expect(s.readers, 900 << 20);
      expect(s.disk, 4 * (16384 * 360448 + 20709376));
      expect(
        s.total,
        e.fixed +
            e.states +
            19660800 +
            s.indices +
            s.full +
            4 * 524303 * 89 +
            (900 << 20),
      );
      expect(s.total, lessThan(e.planned));
      expect(estimate().spill, isNull);
      expect(
        () => SplashMemoryEstimate.decode(spillSample()..remove("diskBytes")),
        throwsFormatException,
      );
    },
  );
  testWidgets("SSD scenario distinguishes limited disk from resident memory", (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1220, 750);
    addTearDown(tester.view.reset);
    final sixteen = SplashMemoryEstimate.decode(spillSample(lanes: 16));
    await tester.pumpWidget(editor(sixteen));
    await tester.pumpAndSettle();
    expect(find.textContaining("SSD 卸载 · 满载受限"), findsOneWidget);
    expect(find.textContaining("磁盘配额不足"), findsOneWidget);
    expect(find.textContaining("全驻留需"), findsOneWidget);
    final data = spillSample();
    data["plan"]["budget"]["hard_budget_bytes"] = 25 << 30;
    await tester.pumpWidget(editor(SplashMemoryEstimate.decode(data)));
    await tester.pumpAndSettle();
    expect(find.textContaining("预计需卸载"), findsOneWidget);
    expect(find.textContaining("磁盘配额不足"), findsNothing);
    expect(tester.takeException(), isNull);
  });
  test('static full-context bytes and shared extent boundary', () {
    final e = estimate();
    expect(e.pages, 16386);
    expect(e.groups, 43);
    expect(e.fixed, 19679546696);
    expect(e.states, 339345408);
    expect(e.kv, 3381657600);
    expect(e.lookup, 47026176);
    expect(e.planned, 23447575880);
    expect(e.remaining, 174744248);
    expect(estimate(tokens: 258033).groups, 42);
    expect(estimate(tokens: 258034).groups, 43);
    expect(estimate(tokens: 0).context, 262144);
  });
  test('invalid plan never displays a prior number', () {
    expect(
      () => SplashMemoryEstimate.decode({'plan': {}}),
      throwsFormatException,
    );
    expect(
      () => SplashMemoryEstimate.decode({...sample, 'scratch': -1}),
      throwsFormatException,
    );
  });
  test('use effective memory options only, including text overrides', () {
    final a = LibraryArtifact(
      id: 'fresh',
      files: [],
      format: 'GGUF',
      kind: AssetKind.chat,
      integrity: AssetIntegrity.complete,
      engineCapability: EngineCapability.awaitingVerification,
    );
    final r = SplashPlanRequest(
      File('python'),
      Directory('.'),
      File('lib'),
      a,
      draft(text: '--max-context=128K --max-memory 21G --api-key private'),
      rules,
    );
    expect(r.arguments(), ['--max-context', '128K', '--max-memory', '21G']);
  });
  testWidgets('right column follows edits, narrow window keeps details', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1220, 750);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(editor(estimate()));
    await tester.pumpAndSettle();
    expect(find.text('21.837257 GiB'), findsOneWidget);
    expect(tester.getTopLeft(find.text('满载内存估算')).dx, greaterThan(800));
    await tester.pumpWidget(editor(estimate(extent: 640, budget: 21)));
    await tester.pumpAndSettle();
    expect(find.textContaining('超出 '), findsOneWidget);
    tester.view.physicalSize = const Size(850, 650);
    await tester.pumpAndSettle();
    await tester.tap(find.text('内存估算与状态'));
    await tester.pumpAndSettle();
    expect(find.text('满载内存估算'), findsOneWidget);
    await tester.ensureVisible(find.text('精确字节与公式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('精确字节与公式'));
    await tester.pumpAndSettle();
    expect(find.textContaining('23474154824 B'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
