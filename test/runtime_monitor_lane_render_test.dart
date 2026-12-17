import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/ui/app_theme.dart';
import 'package:ghost_model_deck/engines/runtime_monitor.dart';
import 'package:ghost_model_deck/ui/runtime_monitor_lane.dart';
import 'package:ghost_model_deck/engines/runtime_monitor_progress.dart';

void main() {
  testWidgets('render lane rows without model runtime for visual inspection', (
    tester,
  ) async {
    final key = GlobalKey();
    final prefill = const RequestProgress(
      id: 'p1',
      phase: RequestPhase.prefill,
      promptTokens: 8192,
      processedTokens: 3072,
      elapsedMs: 4500,
    );
    final decode = const RequestProgress(
      id: 'd1',
      phase: RequestPhase.decode,
      promptTokens: 4096,
      processedTokens: 4096,
      generatedTokens: 640,
      elapsedMs: 18500,
    );
    for (final brightness in Brightness.values) {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJevTheme(brightness),
          home: Scaffold(
            body: Center(
              child: RepaintBoundary(
                key: key,
                child: Container(
                  width: 720,
                  color: buildJevTheme(brightness).colorScheme.surface,
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      LaneRow(
                        request: prefill,
                        progress: const LaneProgress(
                          tokensPerSecond: 1024,
                          kvTokens: 3072,
                          priorKvTokens: 2048,
                        ),
                        kvCapacityTokens: 8192,
                        scale: 1,
                      ),
                      LaneRow(
                        request: decode,
                        progress: const LaneProgress(
                          tokensPerSecond: 42,
                          kvTokens: 4736,
                          priorKvTokens: 4608,
                        ),
                        kvCapacityTokens: 8192,
                        scale: 1,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.runAsync(() async {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(key),
        );
        final image = await boundary.toImage(pixelRatio: 2);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        final name = brightness.name;
        await File('build/lane-acceptance-$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
      });
    }
  });
}
