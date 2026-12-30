import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/runtime_monitor.dart';
import 'package:ghost_model_deck/engines/runtime_monitor_controller.dart';
import 'package:ghost_model_deck/ui/runtime_monitor_lane.dart';
import 'package:ghost_model_deck/ui/runtime_monitor_page.dart';

import 'fixtures/council_runtime.dart';
import 'runtime_monitor_test.dart' show target, TestMonitorSource;

void main() {
  testWidgets(
    'RuntimeMonitorPage ignores instance changes when inactive, rebinds controller, and shows max(capacity, lanes.length) lanes',
    (tester) async {
      final runtime = (await tester.runAsync(
        () => CouncilRuntime.create(modelCount: 0),
      ))!;
      final instances = LaunchInstances(
        catalog: runtime.catalog,
        file: File('${runtime.root.path}/instances.json'),
      );
      addTearDown(() async {
        unawaited(instances.close());
        await runtime.close();
      });
      final source = TestMonitorSource()
        ..response = RuntimeTelemetry(
          capacity: 1,
          running: 2,
          requests: const [
            RequestProgress(
              id: 'r1',
              phase: RequestPhase.prefill,
              promptTokens: 10,
              processedTokens: 5,
            ),
            RequestProgress(
              id: 'r2',
              phase: RequestPhase.decode,
              promptTokens: 10,
              generatedTokens: 3,
            ),
          ],
        );
      final external = RuntimeMonitorController(
        targets: () => [target('overflow', source)],
        interval: const Duration(hours: 1),
      );
      addTearDown(external.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RuntimeMonitorPage(instances: instances, active: false),
          ),
        ),
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RuntimeMonitorPage(
              instances: instances,
              active: true,
              controller: external,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 30));
      expect(find.byType(LaneRow), findsNWidgets(2));
      final panel = find.byKey(const Key('monitor-instance:overflow'));
      final cards = find.byKey(const Key('monitor-summary:overflow'));
      final slots = find.byKey(const Key('monitor-slots:overflow'));
      List<Rect> geometry() => [
        for (final f in [
          panel,
          cards,
          slots,
          find.byType(LaneRow).first,
          for (final label in ['处理中', '等待处理', '预填充 · tok/s', '生成 · tok/s'])
            find.text(label),
        ])
          tester.getRect(f),
      ];
      final original = geometry();
      Future<void> refresh() async {
        await external.refresh();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      source.response = RuntimeTelemetry(
        capacity: 4,
        running: 1,
        queued: 0,
        systemPressure: 'warning',
        growthAllowed: false,
      );
      await refresh();
      expect(
        find.descendant(of: cards, matching: find.text('系统内存警告')),
        findsOneWidget,
      );
      expect(geometry(), original);
      source.response = RuntimeTelemetry(
        capacity: 4,
        running: 1,
        queued: 999999999,
        promptTokens: 999999999999999999,
        generatedTokens: 999999999999999999,
        systemPressure: 'critical',
        waitingMemory: 99999,
        growthAllowed: false,
        kvFormat: 'long format ' * 20,
        requests: const [
          RequestProgress(
            id: 'long',
            phase: RequestPhase.decode,
            promptTokens: 999999999999999,
            generatedTokens: 999999999999999,
            elapsedMs: 987654321,
          ),
        ],
      );
      await refresh();
      expect(geometry(), original);
      expect(
        find.descendant(of: cards, matching: find.text('系统内存压力严重')),
        findsOneWidget,
      );
      await tester.tap(find.text('速度趋势'));
      await tester.pumpAndSettle();
      final chart = find.byKey(const Key('sample-0'));
      final barRect = tester.getRect(chart);
      source.fail = true;
      await refresh();
      expect(find.text('引擎无响应'), findsOneWidget);
      expect(find.text('系统内存压力严重'), findsNothing);
      expect(tester.getRect(chart), barRect);
      expect(tester.getRect(panel), original.first);
      source.fail = false;
      source.response = RuntimeTelemetry(capacity: 4);
      await refresh();
      expect(find.text('引擎无响应'), findsOneWidget);
      expect(find.text('监控数据已过期'), findsNothing);
      expect(external.readings.single.displayTelemetry?.queued, 999999999);
      expect(tester.getRect(chart), barRect);
      source.response = RuntimeTelemetry(capacity: 4, running: 0, queued: 0);
      await refresh();
      expect(find.text('引擎无响应'), findsNothing);
      expect(tester.getRect(panel), original.first);
      final shifted = tester.getRect(chart);
      expect(shifted.top, barRect.top);
      expect(shifted.left, closeTo(barRect.left - barRect.width, 0.01));
      await tester.tap(find.text('实时进度'));
      await tester.pumpAndSettle();
      expect(geometry(), original);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'embedding monitor preserves its type and only animates live slots',
    (tester) async {
      final runtime = (await tester.runAsync(
        () => CouncilRuntime.create(modelCount: 0),
      ))!;
      final instances = LaunchInstances(
        catalog: runtime.catalog,
        file: File('${runtime.root.path}/instances.json'),
      );
      final gate = Completer<RuntimeTelemetry>();
      final source = TestMonitorSource()..gate = gate;
      final controller = RuntimeMonitorController(
        targets: () => [
          MonitorTarget(
            id: 'embedding',
            name: 'embedding',
            publicName: 'embedding',
            status: '运行中',
            source: source,
            run: RuntimeInstance(
              id: 'embedding-run',
              artifactId: 'embedding-model',
              status: RuntimeInstanceStatus.ready,
              generation: 1,
              activeRequests: 0,
              acceptingRequests: true,
              hasLiveProcess: true,
              capabilities: {RuntimeCapability.embeddings},
              inferenceConcurrency: 2,
            ),
          ),
        ],
        interval: const Duration(hours: 1),
      );
      addTearDown(() async {
        controller.dispose();
        unawaited(instances.close());
        await runtime.close();
      });

      Future<void> showMonitor({required bool active}) => tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RuntimeMonitorPage(
              instances: instances,
              active: active,
              controller: controller,
            ),
          ),
        ),
      );
      final busyBar = find.byType(LinearProgressIndicator);
      await showMonitor(active: true);
      expect(find.text('嵌入处理中 — · 排队 —'), findsOneWidget);
      expect(find.text('槽位 —'), findsOneWidget);
      expect(find.text('decode —'), findsNothing);

      final running = RuntimeTelemetry.ghostAneEmbed(
        'ghostane_request_queue_depth 1',
        slots: [
          {
            'id': 0,
            'is_processing': true,
            'phase': 'embedding',
            'elapsed_ms': 40,
          },
          {'id': 1, 'is_processing': false},
        ],
      );
      source
        ..gate = null
        ..response = running;
      gate.complete(running);
      await tester.pump();
      expect(busyBar, findsOneWidget);

      await showMonitor(active: false);
      expect(busyBar, findsNothing);
      expect(find.text('嵌入计算'), findsOneWidget);

      await showMonitor(active: true);
      await tester.pump();
      expect(busyBar, findsOneWidget);

      source.failure = TimeoutException('sample timed out');
      await controller.refresh();
      await tester.pump();
      expect(find.text('引擎无响应'), findsOneWidget);
      expect(find.text('嵌入计算'), findsOneWidget);
      expect(busyBar, findsNothing);

      source.failure = StateError('sample failed');
      await controller.refresh();
      await tester.pump();
      expect(find.text('引擎无响应'), findsOneWidget);
      expect(find.text('嵌入计算'), findsOneWidget);
      expect(busyBar, findsNothing);
      expect(find.text('decode —'), findsNothing);

      for (final active in [2, 3]) {
        source
          ..failure = null
          ..response = RuntimeTelemetry.ghostAneEmbed(
            'ghostane_requests_in_flight $active\nghostane_request_queue_depth 1',
            capacity: 2,
          );
        await controller.refresh();
        await tester.pump();
        expect(find.text('HTTP 处理中 $active · 排队 1'), findsOneWidget);
        expect(find.text('引擎未提供单请求进度'), findsOneWidget);
        expect(find.byType(LaneRow), findsNothing);
      }

      source.response = running;
      await controller.refresh();
      await tester.pump();
      expect(busyBar, findsOneWidget);
      expect(find.text('引擎无响应'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
