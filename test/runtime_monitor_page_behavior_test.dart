import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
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
      expect(tester.takeException(), isNull);
    },
  );
}
