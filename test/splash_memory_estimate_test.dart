import 'dart:io';

import 'package:flutter/material.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/splash_memory_estimate.dart';
import 'package:ghost_model_deck/ui/parameter_editor.dart';
import 'package:ghost_model_deck/ui/splash_memory_panel.dart';
import 'package:flutter_test/flutter_test.dart';

// GhostSplash 10.0.3 /status, numeric planning fields only.
final status = <String, dynamic>{
  "schema_version": 9,
  "memory_plan": {
    "valid": true,
    "model": {
      "memory": {"window_table_bytes": 0},
      "maximum_context_tokens": 1048576,
      "kv_format": "nvfp4",
      "kv_heads": 2,
      "attention_layers": 10,
      "head_dimension": 256,
    },
    "budget": {
      "hard_budget_bytes": 23622320128,
      "physical_memory_bytes": 68719476736,
      "recommended_working_set_bytes": 55662788608,
      "working_set_margin_bytes": 1113255772,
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
      "kv_spill": {"index_runway_bytes": 19660800},
    },
  },
  "maximum_context_tokens": 262144,
  "memory_governor": {
    "accounts": [
      {"name": "fixed", "current_bytes": 19658837320},
      {"name": "state_staging", "current_bytes": 20709376},
    ],
  },
};
final rules = EngineParameterRecognition.builtIn(family: EngineFamily.splash);
EngineLaunchConfiguration draft({String text = '', String format = 'nvfp4'}) =>
    EngineLaunchConfiguration(
      family: EngineFamily.splash,
      formValues: {
        '--max-context': '262144',
        '--max-concurrent-requests': '2',
        '--max-memory': '22G',
        '--kv-format': format,
      },
      argumentText: text,
    );
final profile = SplashMemoryProfile.capture(status)!;
SplashMemoryEstimate estimate([String text = ""]) =>
    SplashMemoryEstimate.fromDraft(profile, draft(text: text), rules)!;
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
void main() {
  test('10.0.3 real plan, scratch, shared rounding and budget', () {
    final e = estimate();
    expect(e.pages, 16386);
    expect(e.groups, 43);
    expect(e.fixed, 19679546696);
    expect(e.states, 339345408);
    expect(e.kv, 3381657600);
    expect(e.lookup, 47026176);
    expect(e.planned, 23467236680);
    expect(e.remaining, 155083448);
    expect(e.projection, isFalse);
    expect(estimate('--max-context 258033').groups, 42);
    expect(estimate('--max-context=258034').groups, 43);
    expect(estimate('--max-context 128K').groups, 22);
    expect(estimate('--max-concurrent-requests 1').lanes, 1);
    expect(estimate('--max-memory 21.5G').remaining, isNegative);
    expect(estimate('--max-memory 21G').extent, 640);
    expect(estimate('--max-memory 23G').extent, 704);
    expect(estimate('--max-memory 25G').planned, 23507105096);
    expect(estimate('--max-memory 64G').limit, 54549532836);
    expect(SplashMemoryEstimate.parseLimit('2.1G'), 2254857830);
    expect(SplashMemoryEstimate.parseLimit('1.2'), isNull);
  });
  test('missing fields and unknown layouts fail closed', () {
    expect(
      SplashMemoryProfile.capture({
        ...status,
        'memory_governor': {'accounts': []},
      }),
      isNull,
    );
    expect(
      SplashMemoryProfile.capture({...status, 'schema_version': 10}),
      isNull,
    );
    expect(
      SplashMemoryProfile.decode({
        ...profile.values,
        'fixed_runtime_bytes': 1,
        'format': 'nvfp4',
      }),
      isNull,
    );
    expect(
      SplashMemoryEstimate.fromDraft(
        profile,
        draft(text: '--max-context 0'),
        rules,
      ),
      isNull,
    );
  });
  test('cache survives restart and isolates asset, engine and KV', () async {
    String key(
      EngineLaunchConfiguration d, {
      String id = 'x',
      String version = 'a',
    }) => SplashMemoryProfiles.key(id, {'binary': version}, d, rules);
    final k = key(draft());
    expect(key(draft(text: '--max-context 128K --max-memory=23G')), k);
    expect(key(draft(format: 'int8')), isNot(k));
    expect(key(draft(), id: 'y'), isNot(k));
    expect(key(draft(), version: 'b'), isNot(k));
    final dir = await Directory.systemTemp.createTemp('splash-memory-');
    addTearDown(() => dir.delete(recursive: true));
    final binary = await File('${dir.path}/engine').writeAsString('original');
    final profiles = SplashMemoryProfiles(dir, binary: binary);
    expect(await profiles.load(k), isNull);
    await profiles.save(k, profile);
    expect(
      (await SplashMemoryProfiles(dir, binary: binary).load(k))?.values,
      profile.values,
    );
    await binary.writeAsString('replacement engine');
    expect(await SplashMemoryProfiles(dir, binary: binary).load(k), isNull);
  });
  testWidgets('right column follows edits, narrow window keeps details', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1220, 750);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(editor(estimate()));
    await tester.pumpAndSettle();
    expect(find.text('21.855567 GiB'), findsOneWidget);
    expect(tester.getTopLeft(find.text('满载内存估算')).dx, greaterThan(800));
    await tester.pumpWidget(editor(estimate('--max-memory 21G')));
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
    expect(find.textContaining('23493815624 B'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
