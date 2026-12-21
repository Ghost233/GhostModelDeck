import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/runtime_monitor.dart';
import 'package:ghost_model_deck/ui/runtime_monitor_lane.dart';
import 'package:ghost_model_deck/engines/runtime_monitor_progress.dart';

import 'runtime_monitor_test.dart' show splashStatus;

void main() {
  testWidgets('Splash lane separates cached tokens from new prefill', (
    tester,
  ) async {
    Future<void> showLane(Map<String, Object> status) async {
      final telemetry = RuntimeTelemetry.splash({
        'scheduler': {'prefilling': 1},
        'active_requests': [
          {'id': 1, 'prompt_tokens': 20235, ...status},
        ],
      });
      await tester.pumpWidget(
        MaterialApp(
          home: LaneRow(
            request: telemetry.requests.single,
            progress: null,
            kvCapacityTokens: null,
            scale: 1,
          ),
        ),
      );
    }

    await showLane({
      'phase': 'prefill',
      'cached_prompt_tokens': 12345,
      'prompt_processed': 12545,
    });
    expect(find.text('cache 12345 token'), findsOneWidget);
    expect(find.text('200 / 7890 token'), findsOneWidget);
    expect(find.text('0'), findsOneWidget);

    await showLane({
      'phase': 'decode',
      'cached_prompt_tokens': 12345,
      'prompt_processed': 20235,
      'generated_tokens': 123,
    });
    expect(find.text('cache 12345 token'), findsOneWidget);
    expect(find.text('7890 / 7890 token'), findsOneWidget);
    expect(find.text('123'), findsOneWidget);

    await showLane({'phase': 'prefill', 'prompt_processed': 12545});
    expect(find.textContaining('cache'), findsNothing);
    expect(find.text('12545 / 20235 token'), findsOneWidget);

    await showLane({
      'phase': 'prefill',
      'cached_prompt_tokens': 0,
      'prompt_processed': 200,
    });
    expect(find.text('cache 0 token'), findsOneWidget);
    expect(find.text('200 / 20235 token'), findsOneWidget);
  });

  test('Splash reports fractional request age and allocated KV capacity', () {
    final telemetry = RuntimeTelemetry.splash({
      'scheduler': {'prefilling': 1},
      'maximum_context_tokens': 524288,
      'kv': {'pages_allocated': 10, 'block_tokens': 32},
      'active_requests': [
        {
          'id': 1,
          'phase': 'prefill',
          'prompt_tokens': 100,
          'prompt_processed': 32,
          'generated_tokens': 0,
          'age_ms': 1500.5,
        },
      ],
    });
    expect(telemetry.kvCapacityTokens, 524288);
    expect(
      RuntimeTelemetry.splash({
        'scheduler': {'prefilling': 1},
        'kv': {'pages_allocated': 10, 'block_tokens': 32},
      }).kvCapacityTokens,
      320,
    );
    expect(telemetry.requests.single.elapsedMs, 1500.5);
  });

  test('prefill KV estimate uses processed tokens, not the whole prompt', () {
    final sampler = LaneProgressSampler();
    final progress = sampler.sample([
      const RequestProgress(
        id: 'a',
        phase: RequestPhase.prefill,
        promptTokens: 100,
        processedTokens: 32,
        generatedTokens: 0,
      ),
    ])['a']!;
    expect(progress.kvTokens, 32);
  });

  test(
    'Splash parses system pressure, growth gate and memory wait deficit',
    () {
      final data = RuntimeTelemetry.splash({
        'scheduler': {'queued': 0, 'waiting_resources': 2},
        'memory_pressure': 'warning',
        'admission': {
          'waiting': 2,
          'waiting_memory': 2,
          'waiting_concurrency': 0,
          'stalled_wait_ms': 1200,
        },
        'memory_governor': {
          'system_pressure': 'warning',
          'growth_allowed': false,
          'claims': {'waiting': 2, 'bytes': 3400000000, 'oldest_ms': 4500},
        },
        'active_requests': <Object?>[],
      });
      expect(data.systemPressure, 'warning');
      expect(data.enginePressure, 'warning');
      expect(data.growthAllowed, isFalse);
      expect(data.waitingMemory, 2);
      expect(data.waitingConcurrency, 0);
      expect(data.memoryClaimBytes, 3400000000);
      expect(data.memoryClaimOldestMs, 4500);

      final normal = RuntimeTelemetry.splash(splashStatus());
      expect(normal.systemPressure, isNull);
      expect(normal.growthAllowed, isNull);
      expect(normal.waitingMemory, isNull);
    },
  );
  test('sampler derives own rate and drops vanished requests', () {
    final sampler = LaneProgressSampler();
    final start = DateTime.utc(2026, 12, 14);
    sampler.sample([
      const RequestProgress(
        id: 'a',
        phase: RequestPhase.prefill,
        promptTokens: 100,
        processedTokens: 20,
      ),
      const RequestProgress(
        id: 'b',
        phase: RequestPhase.decode,
        promptTokens: 40,
        generatedTokens: 5,
      ),
    ], at: start);
    final next = sampler.sample([
      const RequestProgress(
        id: 'b',
        phase: RequestPhase.decode,
        promptTokens: 40,
        generatedTokens: 9,
      ),
    ], at: start.add(const Duration(seconds: 2)));
    expect(next['a'], isNull);
    expect(next['b']!.tokensPerSecond, 2);
    expect(next['b']!.priorKvTokens, 45);
    expect(next['b']!.kvTokens, 49);
  });

  testWidgets(
    'lane row renders prefill ETA, elapsed time and segmented KV bar',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 400,
              child: LaneRow(
                request: const RequestProgress(
                  id: 'p',
                  phase: RequestPhase.prefill,
                  promptTokens: 100,
                  processedTokens: 40,
                  elapsedMs: 1500.5,
                ),
                progress: const LaneProgress(
                  tokensPerSecond: 6,
                  kvTokens: 40,
                  priorKvTokens: 10,
                ),
                kvCapacityTokens: 100,
                scale: 1,
              ),
            ),
          ),
        ),
      );
      expect(find.text('prefill'), findsOneWidget);
      expect(find.text('40 / 100 token'), findsOneWidget);
      expect(find.text('decode'), findsOneWidget);
      expect(find.text('0'), findsOneWidget);
      expect(find.text('预计 ~10s'), findsOneWidget);
      expect(find.text('已用 2s'), findsOneWidget);
      expect(
        find.bySemanticsLabel('KV 估算 40 / 100 token（上下文上限）；蓝色为上次采样，绿色或青色为新增'),
        findsOneWidget,
      );
      final busyHeight = tester.getSize(find.byType(LaneRow)).height;
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 400,
              child: LaneRow(
                idle: true,
                progress: null,
                kvCapacityTokens: 100,
                scale: 1,
              ),
            ),
          ),
        ),
      );
      expect(find.text('空闲'), findsOneWidget);
      expect(find.bySemanticsLabel('KV 空闲'), findsOneWidget);
      expect(tester.getSize(find.byType(LaneRow)).height, busyHeight);

      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 400,
              child: LaneRow(
                request: const RequestProgress(
                  id: 'd',
                  phase: RequestPhase.decode,
                  promptTokens: 567,
                  generatedTokens: 0,
                ),
                progress: null,
                kvCapacityTokens: 1000,
                scale: 1,
              ),
            ),
          ),
        ),
      );
      expect(find.text('decode'), findsOneWidget);
      expect(find.text('0'), findsOneWidget);
      expect(find.text('prefill'), findsOneWidget);
      expect(find.text('567 / 567 token'), findsOneWidget);
      final decodeLabel = tester.widget<Text>(find.text('decode'));
      expect(decodeLabel.style?.fontWeight, FontWeight.w600);
      final decodeAmount = tester.widget<Text>(find.text('0'));
      expect(decodeAmount.style?.fontWeight, isNot(FontWeight.w600));
      final decodePrefillAmount = tester.widget<Text>(
        find.text('567 / 567 token'),
      );
      expect(decodePrefillAmount.style?.fontWeight, FontWeight.w600);

      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: SizedBox(
              width: 400,
              child: LaneRow(
                request: const RequestProgress(
                  id: 'p2',
                  phase: RequestPhase.prefill,
                  promptTokens: 100,
                  processedTokens: 32,
                ),
                progress: null,
                kvCapacityTokens: 1000,
                scale: 1,
              ),
            ),
          ),
        ),
      );
      final prefillLabel = tester.widget<Text>(find.text('prefill'));
      expect(prefillLabel.style?.fontWeight, isNot(FontWeight.w600));
      final prefillAmount = tester.widget<Text>(find.text('32 / 100 token'));
      expect(prefillAmount.style?.fontWeight, FontWeight.w600);
    },
  );

  test('LaneProgressSampler prefers native tokensPerSecond and resets baseline on id_task switch', () {
    final sampler = LaneProgressSampler();
    final t0 = DateTime.utc(2026, 1, 1, 0, 0, 0);
    final first = sampler.sample([
      const RequestProgress(
        id: 'slot-0-task-1',
        phase: RequestPhase.decode,
        promptTokens: 20,
        generatedTokens: 10,
        tokensPerSecond: 42.5,
      ),
    ], at: t0);
    expect(first['slot-0-task-1']!.tokensPerSecond, 42.5);
    expect(first['slot-0-task-1']!.kvTokens, 30);

    final switched = sampler.sample([
      const RequestProgress(
        id: 'slot-0-task-2',
        phase: RequestPhase.decode,
        promptTokens: 10,
        generatedTokens: 2,
      ),
    ], at: t0.add(const Duration(seconds: 1)));
    expect(switched['slot-0-task-1'], isNull);
    expect(switched['slot-0-task-2']!.priorKvTokens, isNull);
    expect(switched['slot-0-task-2']!.tokensPerSecond, isNull);
  });
}
