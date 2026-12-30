import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/ui/app_theme.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/engines/runtime_monitor.dart';
import 'package:ghost_model_deck/engines/runtime_monitor_controller.dart';
import 'package:ghost_model_deck/ui/runtime_monitor_page.dart';

import 'fixtures/test_environment.dart';
import 'runtime_monitor_test.dart'
    show target, TestMonitorSource, encoderStatus, splashStatus;

const _captureDir = String.fromEnvironment('JEV_LAYOUT_SCREENSHOTS');

void main() {
  final captureKey = GlobalKey();
  setUpAll(() async {
    await (FontLoader('Layout Noto CJK')..addFont(
          Future.value(
            ByteData.sublistView(await layoutFontFile.readAsBytes()),
          ),
        ))
        .load();
    await (FontLoader('MaterialIcons')..addFont(
          Future.value(
            ByteData.sublistView(await materialIconsFontFile.readAsBytes()),
          ),
        ))
        .load();
  });

  for (final brightness in Brightness.values) {
    for (final scale in [1.0, 1.5]) {
      testWidgets(
        'mock monitor page drives lanes, KV bar and failure states (${brightness.name}-$scale)',
        (tester) async {
          tester.view.physicalSize = const Size(1000, 1400);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          final root = Directory.systemTemp.createTempSync('gmd-mock-ui-');
          final library = ModelLibrary();
          final cpp = LlamaEngine(
            library: library,
            installationDirectory: root,
          );
          final catalog = EngineCatalog(
            library: library,
            officialEngine: cpp,
            useRegistry: ModelUseRegistry(library),
            registryFile: File('${root.path}/engines.json'),
          );
          final instances = LaunchInstances(
            catalog: catalog,
            file: File('${root.path}/instances.json'),
          );
          var now = DateTime.utc(2026, 12, 14, 12);
          final sources = <String, TestMonitorSource>{
            for (final id in ['gen', 'pressure', 'failed', 'encoder', 'large'])
              id: TestMonitorSource(),
          };
          final controller = RuntimeMonitorController(
            targets: () => [
              for (final entry in sources.entries)
                target(entry.key, entry.value),
            ],
            interval: const Duration(hours: 1),
            now: () => now,
          );
          addTearDown(() async {
            await tester.runAsync(() async {
              await instances.close().timeout(
                const Duration(seconds: 1),
                onTimeout: () {},
              );
              catalog.close();
              cpp.close();
              library.close();
              await root.delete(recursive: true);
            });
          });

          final gen = sources['gen']!;
          final encoder = sources['encoder']!;
          final large = sources['large']!;
          final failed = sources['failed']!;

          gen.response = RuntimeTelemetry.splash({
            ...splashStatus(),
            'kv': {'pages_allocated': 64, 'block_tokens': 32}, // 2048 KV tokens
            'active_requests': [
              {
                'id': 1,
                'phase': 'prefill',
                'prompt_tokens': 1024,
                'prompt_processed': 512,
                'generated_tokens': 0,
                'max_new_tokens': 128,
                'age_ms': 1500.5,
              },
              {
                'id': 2,
                'phase': 'decode',
                'prompt_tokens': 512,
                'prompt_processed': 512,
                'generated_tokens': 64,
                'max_new_tokens': 128,
                'age_ms': 12500.0,
              },
              {
                'id': 3,
                'phase': 'queued',
                'prompt_tokens': 64,
                'age_ms': 200.0,
              },
            ],
          });
          encoder.response = RuntimeTelemetry.splash({
            ...encoderStatus(
              inputTokens: 285,
              wallSeconds: 0.6,
              gpuSeconds: 0.579,
              completed: 7,
            ),
            'features': {'encoder_submit_batch_limit': 2},
            'active_requests': 1,
            'encoder_requests': [
              {
                'id': 41,
                'phase': 'prefill',
                'prompt_tokens': 8192,
                'age_ms': 3200.0,
              },
            ],
          });
          large.response = RuntimeTelemetry(
            capacity: 10000,
            running: 0,
            queued: 0,
          );
          failed.fail = true;
          sources['pressure']!.response = RuntimeTelemetry.splash({
            ...splashStatus(),
            'scheduler': {
              'queued': 0,
              'waiting_resources': 2,
              'waiting_prefix': 0,
              'waiting_mask': 0,
              'prefilling': 1,
              'decoding': 1,
            },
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
          });

          await tester.runAsync(() async {
            await tester.pumpWidget(
              RepaintBoundary(
                key: captureKey,
                child: MaterialApp(
                  debugShowCheckedModeBanner: false,
                  theme: buildJevTheme(brightness).copyWith(
                    textTheme: buildJevTheme(brightness).textTheme
                        .apply(fontFamily: 'Layout Noto CJK'),
                  ),
                  home: MediaQuery(
                    data: const MediaQueryData(
                      textScaler: TextScaler.linear(1.0),
                    ),
                    child: Scaffold(
                      body: Padding(
                        padding: const EdgeInsets.all(16),
                        child: RuntimeMonitorPage(
                          instances: instances,
                          active: true,
                          controller: controller,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await controller.refresh();
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 30));
          });
          await tester.pump();

          expect(find.text('prefill'), findsWidgets);
          expect(find.text('512 / 1024 token'), findsOneWidget);
          expect(find.text('64'), findsOneWidget);
          expect(find.text('512 / 512 token'), findsOneWidget);
          expect(find.text('排队 1'), findsOneWidget);
          expect(find.text('排队 2'), findsOneWidget);

          expect(find.text('系统内存警告'), findsOneWidget);
          expect(
            find.byTooltip(
              RegExp('系统内存压力 warning · 内存池暂停扩张.*2 个请求等内存（尚缺 3.2 GiB）.*先释放内存'),
            ),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
          await _capture(
            tester,
            'mock-monitor-initial-${brightness.name}-$scale',
            captureKey,
          );

          // Advance one sampling tick: prefill +256 tokens in 0.5s => 512 tok/s,
          // remaining 256 => 预计 ~0s (round(0.5)=1s), prior 512 blue -> 768 green.
          gen.response = RuntimeTelemetry.splash({
            ...splashStatus(),
            'kv': {'pages_allocated': 64, 'block_tokens': 32},
            'active_requests': [
              {
                'id': 1,
                'phase': 'prefill',
                'prompt_tokens': 1024,
                'prompt_processed': 768,
                'generated_tokens': 0,
                'max_new_tokens': 128,
                'age_ms': 2000.0,
              },
              {
                'id': 2,
                'phase': 'decode',
                'prompt_tokens': 512,
                'prompt_processed': 512,
                'generated_tokens': 96,
                'max_new_tokens': 128,
                'age_ms': 13000.0,
              },
            ],
          });
          now = now.add(const Duration(seconds: 1));
          await controller.refresh().timeout(const Duration(seconds: 2));
          await tester.pump();
          expect(find.text('预计 ~1s'), findsOneWidget);
          expect(find.text('768 / 1024 token'), findsOneWidget);
          expect(find.text('已用 2s'), findsOneWidget);
          expect(find.text('已用 13s'), findsOneWidget);

          expect(tester.takeException(), isNull);
          await _capture(
            tester,
            'mock-monitor-tick2-${brightness.name}-$scale',
            captureKey,
          );
          // Later cards are built lazily. Scroll after checking both ticks so
          // the first card retains the same live progress sampler.
          final list = find.byType(Scrollable).first;
          for (final label in [
            '引擎无响应',
            '评分批量 2',
            '输入 8192 token',
            '并发 10000',
          ]) {
            await tester.scrollUntilVisible(
              find.text(label),
              220,
              scrollable: list,
              maxScrolls: 20,
            );
            expect(find.text(label), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
          controller.setActive(false);
          await tester.pumpWidget(const SizedBox.shrink());
          controller.dispose();
        },
      );
    }
  }
}

Future<void> _capture(WidgetTester tester, String name, GlobalKey key) async {
  if (_captureDir.isEmpty) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1.5);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File('$_captureDir/$name.png');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}
