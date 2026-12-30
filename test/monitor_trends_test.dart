import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/runtime_monitor.dart';
import 'package:ghost_model_deck/engines/runtime_monitor_controller.dart';
import 'package:ghost_model_deck/ui/monitor_trends.dart';

import 'runtime_monitor_test.dart' show target, TestMonitorSource;

void main() {
  test('监控只留最近 32 次指标变化，超时不补零，重启后隔离', () async {
    var generation = 1;
    final source = TestMonitorSource()
      ..response = RuntimeTelemetry(running: 0, queued: 0);
    final controller = RuntimeMonitorController(
      targets: () => [target('a', source, generation: generation)],
      interval: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);
    controller.setActive(true);
    await Future<void>.delayed(Duration.zero);
    for (var i = 1; i < 36; i++) {
      source.response = RuntimeTelemetry(running: i, queued: 1);
      await controller.refresh();
    }
    expect(controller.readings.single.history.length, 32);
    expect(controller.readings.single.history.first.running, 4);
    source.failure = TimeoutException('timeout');
    await controller.refresh();
    expect(controller.readings.single.history.last.running, 35);
    generation++;
    source.failure = null;
    await controller.refresh();
    expect(controller.readings.single.history.length, 1);
  });
  testWidgets('切换请求和生成趋势，选取历史值并返回槽位', (tester) async {
    final data = RuntimeTelemetry(
      running: 2,
      queued: 1,
      capacity: 4,
      generatedTokens: 99,
      promptTokens: 400,
    );
    final reading = MonitorReading(
      target('demo', TestMonitorSource()),
      telemetry: data,
      minuteDecodePerSecond: 14,
      history: [
        for (int i = 0; i < 3; i++)
          (
            time: DateTime(2026, 1, 1, 12, 0, i),
            running: i,
            queued: 1,
            prefill: 20.0,
            decode: 12.0 + i,
            memory: null,
          ),
      ],
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: MonitorTrends(reading: reading, slots: const Text('槽位图')),
          ),
        ),
      ),
    );
    expect(find.text('槽位图'), findsOneWidget);
    await tester.tap(find.text('请求趋势'));
    await tester.pumpAndSettle();
    expect(find.text('槽位图'), findsNothing);
    await tester.tap(find.text('速度趋势'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sample-0')));
    await tester.pump();
    expect(find.text('12:00:00'), findsOneWidget);
    expect(find.textContaining('12.0 tok/s'), findsOneWidget);
    expect(find.text('峰值 20.0 tok/s'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('focus-生成')));
    await tester.pump();
    expect(find.text('峰值 14.0 tok/s'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('focus-生成')));
    await tester.pump();
    expect(find.text('峰值 20.0 tok/s'), findsOneWidget);
    await tester.tap(find.text('实时进度'));
    await tester.pumpAndSettle();
    expect(find.text('槽位图'), findsOneWidget);
  });
}
