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
    expect(
      tester.getRect(find.byKey(const Key('sample-0'))).left,
      greaterThan(700),
    );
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
  testWidgets('生成实例在速度缺失、恢复和空闲时保持四卡与速度视图', (tester) async {
    final instance = target('generation', TestMonitorSource());
    Future<void> show(double? input, double? output) async {
      final reading = MonitorReading(
        instance,
        telemetry: RuntimeTelemetry(
          running: 0,
          queued: 0,
          promptTokens: 48,
          generatedTokens: 9,
        ),
        minutePrefillPerSecond: input,
        minuteDecodePerSecond: output,
        history: [
          (
            time: DateTime(2026),
            running: 0,
            queued: 0,
            prefill: input,
            decode: output,
            memory: null,
          ),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MonitorTrends(reading: reading, slots: const Text('槽位图')),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await show(200, 25);
    final labels = ['处理中', '等待处理', '预填充 · tok/s', '生成 · tok/s', '速度趋势'];
    List<Offset> positions() => [
      for (final text in labels) tester.getTopLeft(find.text(text)),
    ];
    final original = positions();
    await tester.tap(find.text('速度趋势'));
    await tester.pumpAndSettle();
    for (final rates in <(double?, double?)>[
      (null, null),
      (200, null),
      (null, 25),
      (0, 0),
      (200, 25),
    ]) {
      await show(rates.$1, rates.$2);
      expect(positions(), original);
      expect(find.text('输入 48'), findsOneWidget);
      expect(find.text('输出 9'), findsOneWidget);
      expect(find.text('槽位图'), findsNothing);
      expect(find.byKey(const ValueKey('focus-生成')), findsOneWidget);
      if (rates.$1 == null && rates.$2 == null) {
        expect(find.text('0.0'), findsNWidgets(2));
      }
      if (rates.$1 == 0) expect(find.text('0.0'), findsNWidgets(2));
    }
  });
  test('实时速率独立归零，保留一分钟统计', () async {
    var time = DateTime(2026);
    RuntimeTelemetry tick(int input, int output, double tin, double tout) =>
        RuntimeTelemetry(
          promptTokens: input,
          generatedTokens: output,
          prefillSeconds: tin,
          decodeSeconds: tout,
        );
    final source = TestMonitorSource()..response = tick(0, 0, 0, 0);
    final monitor = RuntimeMonitorController(
      targets: () => [target('live', source)],
      now: () => time,
      interval: const Duration(hours: 1),
    );
    addTearDown(monitor.dispose);
    monitor.setActive(true);
    await Future<void>.delayed(Duration.zero);
    Future<void> check(
      RuntimeTelemetry data,
      double input,
      double output,
    ) async {
      time = time.add(const Duration(seconds: 1));
      source.response = data;
      await monitor.refresh();
      final sample = monitor.readings.single.history.last;
      expect(sample.prefill, input);
      expect(sample.decode, output);
    }

    await check(tick(100, 10, 0.5, 1), 200, 10);
    await check(tick(100, 30, 0.5, 2), 0, 20);
    expect(monitor.readings.single.minutePrefillPerSecond, 200);
    await check(tick(100, 30, 0.5, 2), 0, 0);
    await check(tick(130, 30, 1, 2), 60, 0);
    final last = monitor.readings.single;
    source.fail = true;
    await monitor.refresh();
    expect(monitor.readings.single.history, same(last.history));
    expect(monitor.readings.single.updatedAt, last.updatedAt);
    source.fail = false;
    await check(tick(150, 75, 1.5, 3), 40, 45);
  });
}
