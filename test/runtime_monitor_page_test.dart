import 'dart:io';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/engines/runtime_monitor_controller.dart';
import 'package:ghost_model_deck/ui/runtime_monitor_page.dart';
import 'package:ghost_model_deck/engines/runtime_monitor.dart';

import 'fixtures/test_environment.dart';
import 'runtime_monitor_test.dart'
    show target, TestMonitorSource, encoderStatus, splashStatus;

void main({File? testLayoutFont, File? testMaterialIcons}) {
  setUpAll(() async {
    final font = testLayoutFont ?? layoutFontFile;
    final icons = testMaterialIcons ?? materialIconsFontFile;
    expect(await font.exists(), isTrue);
    await (FontLoader('Layout Noto CJK')..addFont(
          Future.value(ByteData.sublistView(await font.readAsBytes())),
        ))
        .load();
    expect(await icons.exists(), isTrue);
    await (FontLoader('MaterialIcons')..addFont(
          Future.value(ByteData.sublistView(await icons.readAsBytes())),
        ))
        .load();
  });
  for (final brightness in Brightness.values) {
    for (final scale in [1.0, 1.5]) {
      testWidgets(
        'monitor is paged and scrollable at $brightness/$scale with real fonts',
        (tester) async {
          tester.view.physicalSize = const Size(900, 560);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          final resources = (await tester.runAsync(() async {
            final root = await Directory.systemTemp.createTemp('monitor-ui-');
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
            return (
              root: root,
              library: library,
              cpp: cpp,
              catalog: catalog,
              instances: instances,
            );
          }))!;
          final instances = resources.instances;
          resources.cpp.engineLogs.capture(
            Stream.value(utf8.encode('native engine ready\n')),
            engine: 'llama.cpp',
            instance: 'embedding',
            channel: 'stderr',
          );
          final source = TestMonitorSource();
          var now = DateTime.utc(2026, 10, 17);
          String? preparation = '准备模型 1/3 · 512 tokens';
          final controller = RuntimeMonitorController(
            targets: () => preparation == null
                ? [for (var i = 0; i < 25; i++) target('$i', source)]
                : [
                    MonitorTarget(
                      id: '0',
                      name: '嵌入模型',
                      publicName: 'embedding-model-with-a-long-public-name',
                      status: '初始化中',
                      engineName: 'GhostAneEmbed',
                      source: source,
                      run: RuntimeInstance(
                        id: 'run-0',
                        artifactId: 'asset-0',
                        status: RuntimeInstanceStatus.initializing,
                        generation: 1,
                        activeRequests: 0,
                        acceptingRequests: false,
                        hasLiveProcess: true,
                        capabilities: const {},
                        startupProgress: preparation,
                        preparationStartedAt: DateTime.now().subtract(
                          const Duration(minutes: 12),
                        ),
                      ),
                    ),
                  ],
            interval: const Duration(hours: 1),
            now: () => now,
          );
          addTearDown(() async {
            await tester.pumpWidget(const SizedBox.shrink());
            controller.dispose();
            await tester.runAsync(() async {
              await instances.close();
              resources.catalog.close();
              resources.cpp.close();
              resources.library.close();
              await resources.root.delete(recursive: true);
            });
          });
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeData(
                brightness: brightness,
                fontFamily: 'Layout Noto CJK',
              ),
              home: MediaQuery(
                data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                child: Scaffold(
                  body: Padding(
                    padding: const EdgeInsets.all(24),
                    child: RuntimeMonitorPage(
                      instances: instances,
                      active: true,
                      controller: controller,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 30));
          expect(find.text('初始化中'), findsOneWidget);
          expect(find.textContaining('已等待 12 分'), findsOneWidget);
          expect(find.byType(LinearProgressIndicator), findsOneWidget);
          expect(find.text('准备模型 1/3 · 512 tokens'), findsOneWidget);
          expect(find.byKey(const Key('monitor-slots:0')), findsNothing);
          expect(source.calls, 0);
          preparation = '准备模型 2/3 · 768 tokens';
          await controller.refresh();
          await tester.pump();
          expect(find.text('准备模型 2/3 · 768 tokens'), findsOneWidget);
          preparation = null;
          await controller.refresh();
          await tester.pump();
          expect(find.text('初始化中'), findsNothing);
          expect(find.text('运行监控'), findsOneWidget);
          expect(find.text('引擎日志'), findsOneWidget);
          expect(find.textContaining('native engine ready'), findsOneWidget);
          expect(
            find.textContaining('[llama.cpp] [embedding] stderr'),
            findsOneWidget,
          );
          resources.cpp.engineLogs.capture(
            Stream.value(utf8.encode('live log update\n')),
            engine: 'llama.cpp',
            instance: 'embedding',
            channel: 'stdout',
          );
          await tester.pump();
          // EngineLogFeed coalesces live output over a 50 ms window.
          await tester.pump(const Duration(milliseconds: 50));
          expect(find.textContaining('live log update'), findsOneWidget);
          final logs = find.byKey(const Key('engine-log-list'));
          final before = tester.getTopLeft(find.text('引擎日志')).dy;
          await tester.tap(find.text('引擎日志'));
          await tester.pump();
          expect(logs, findsNothing);
          expect(tester.getTopLeft(find.text('引擎日志')).dy, greaterThan(before));
          resources.cpp.engineLogs.capture(
            Stream.value(utf8.encode('hidden update\n')),
            engine: 'llama.cpp',
            instance: 'embedding',
            channel: 'stdout',
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));
          final messenger = tester.binding.defaultBinaryMessenger;
          String? copied;
          messenger.setMockMethodCallHandler(SystemChannels.platform, (
            call,
          ) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            return null;
          });
          addTearDown(
            () => messenger.setMockMethodCallHandler(
              SystemChannels.platform,
              null,
            ),
          );
          await tester.tap(find.text('复制全部日志'));
          await tester.pump();
          expect(
            copied,
            contains('[llama.cpp] [embedding] stderr\nnative engine ready'),
          );
          expect(
            copied,
            endsWith('[llama.cpp] [embedding] stdout\nhidden update'),
          );
          expect(copied, isNot(contains('redacted update')));
          expect(find.text('已复制 3 条引擎日志'), findsOneWidget);
          expect(
            find.text(
              '3 / 50000 行   ·   ${utf8.encode(copied!).length} B / 50.0 MiB',
            ),
            findsOneWidget,
          );
          await tester.tap(find.text('引擎日志'));
          await tester.pump();
          expect(logs, findsOneWidget);
          expect(find.textContaining('hidden update'), findsOneWidget);
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();
          expect(find.text('运行实例 25'), findsOneWidget);
          expect(find.text('instance-24'), findsNothing);
          expect(find.byType(ExpansionTile), findsNothing);
          expect(find.textContaining('平均速度变化'), findsNothing);
          final slots = find.byKey(const Key('monitor-slots:0'));
          // One row per request: the engine reports two active requests.
          expect(slots, findsOneWidget);
          expect(
            find.byKey(const ValueKey('monitor-lane:0:1')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('monitor-lane:0:2')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: slots, matching: find.text('prefill')),
            findsNWidgets(2),
          );
          expect(
            find.descendant(of: slots, matching: find.text('32 / 100 token')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: slots, matching: find.text('decode')),
            findsNWidgets(2),
          );
          expect(
            find.descendant(of: slots, matching: find.text('6')),
            findsOneWidget,
          );
          expect(find.byKey(const Key('monitor-summary:0')), findsOneWidget);
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-summary:0')),
              matching: find.text('生成 · tok/s'),
            ),
            findsOneWidget,
          );
          now = now.add(const Duration(seconds: 1));
          source.response = RuntimeTelemetry(
            capacity: 4,
            running: 0,
            queued: 0,
            promptTokens: 1400,
            generatedTokens: 650,
            prefillSeconds: 7,
            decodeSeconds: 13,
            prefillPerSecond: 9999,
            decodePerSecond: 8888,
          );
          await controller.refresh();
          await tester.pump();
          final summary = find.byKey(const Key('monitor-summary:0'));
          expect(
            find.descendant(of: summary, matching: find.text('200.0')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: summary, matching: find.text('50.0')),
            findsOneWidget,
          );
          source.response = RuntimeTelemetry(
            capacity: 4,
            running: 4,
            queued: 3,
            requests: [
              const RequestProgress(
                id: 'a',
                phase: RequestPhase.prefill,
                promptTokens: 100,
                processedTokens: 32,
                slotIndex: 0,
              ),
              const RequestProgress(
                id: 'b',
                phase: RequestPhase.decode,
                generatedTokens: 6,
                slotIndex: 1,
              ),
              const RequestProgress(
                id: 'c',
                phase: RequestPhase.prefill,
                processedTokens: 2,
                slotIndex: 2,
              ),
              const RequestProgress(
                id: 'd',
                phase: RequestPhase.decode,
                generatedTokens: 7,
                slotIndex: 3,
              ),
              const RequestProgress(id: 'q1', phase: RequestPhase.queued),
              const RequestProgress(id: 'q2', phase: RequestPhase.queued),
              const RequestProgress(id: 'q3', phase: RequestPhase.queued),
            ],
          );
          await controller.refresh();
          await tester.pump();
          expect(
            find.descendant(of: slots, matching: find.text('排队 3')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: slots, matching: find.text('prefill')),
            findsNWidgets(4),
          );
          expect(
            find.descendant(of: slots, matching: find.text('decode')),
            findsNWidgets(4),
          );
          source.response = RuntimeTelemetry(
            capacity: 4,
            requests: [
              const RequestProgress(id: 'unknown', phase: RequestPhase.running),
            ],
          );
          await controller.refresh();
          await tester.pump();
          expect(
            find.descendant(of: slots, matching: find.text('排队 —')),
            findsOneWidget,
          );
          // Without an activity count the remaining lane states are unknown.
          expect(
            find.descendant(of: slots, matching: find.text('运行')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: slots, matching: find.text('状态 —')),
            findsNWidgets(3),
          );
          source.response = RuntimeTelemetry(
            capacity: 4,
            running: 0,
            queued: 0,
            promptTokens: 0,
            generatedTokens: 0,
          );
          await controller.refresh();
          await tester.pump();
          expect(
            find.descendant(of: slots, matching: find.text('空闲')),
            findsNWidgets(4),
          );
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-summary:0')),
              matching: find.text('输入 0'),
            ),
            findsOneWidget,
          );
          source.response = RuntimeTelemetry(
            capacity: 4,
            running: 1,
            queued: 0,
            requests: [
              const RequestProgress(
                id: 'reused',
                phase: RequestPhase.decode,
                generatedTokens: 9,
                slotIndex: 0,
              ),
            ],
          );
          await controller.refresh();
          await tester.pump();
          expect(
            find.descendant(of: slots, matching: find.text('9')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: slots, matching: find.text('prefill')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: slots, matching: find.text('空闲')),
            findsNWidgets(3),
          );
          final firstLane = find.byKey(const ValueKey('monitor-lane:0:0'));
          Finder track(String tooltip) =>
              find.descendant(of: firstLane, matching: find.byTooltip(tooltip));
          final generationTrackSize = tester.getSize(track('KV 占用或上下文上限未提供'));
          for (final (engine, observation, progress, trackTooltip) in [
            (
              'llama.cpp',
              RuntimeTelemetry.llama(
                slots: [
                  {
                    'id': 0,
                    'is_processing': true,
                    'id_task': 1,
                    'n_prompt_tokens': 1505,
                    'n_prompt_tokens_processed': 512,
                  },
                  for (var id = 1; id < 4; id++)
                    {'id': id, 'is_processing': false},
                ],
                metrics:
                    'llamacpp:requests_processing 2\n'
                    'llamacpp:requests_deferred 2',
                isEmbedding: true,
              ),
              '512 / 1505 token',
              '输入处理 512 / 1505 token',
            ),
            (
              'GhostAneEmbed',
              RuntimeTelemetry.ghostAneEmbed(
                'ghostane_request_queue_depth 2',
                slots: [
                  {
                    'id': 0,
                    'is_processing': true,
                    'id_task': 2,
                    'phase': 'embedding',
                    'elapsed_ms': 120,
                  },
                  for (var id = 1; id < 4; id++)
                    {'id': id, 'is_processing': false},
                ],
              ),
              '已用 120 ms',
              '处理中，输入进度未提供',
            ),
          ]) {
            source.response = observation;
            await controller.refresh();
            await tester.pump();
            expect(
              find.descendant(of: slots, matching: find.text('并发 4')),
              findsOneWidget,
              reason: engine,
            );
            expect(
              find.descendant(of: slots, matching: find.text('嵌入处理中 1 · 排队 2')),
              findsOneWidget,
            );
            expect(
              find.descendant(of: slots, matching: find.text('嵌入计算')),
              findsOneWidget,
            );
            expect(
              find.descendant(of: slots, matching: find.text(progress)),
              findsOneWidget,
            );
            expect(
              find.descendant(of: slots, matching: find.text('空闲')),
              findsNWidgets(3),
            );
            expect(
              find.descendant(of: slots, matching: find.text('decode')),
              findsNothing,
            );
            expect(
              find.descendant(
                of: find.byKey(const Key('monitor-instance:0')),
                matching: find.text('instance-0'),
              ),
              findsOneWidget,
            );
            expect(tester.getSize(track(trackTooltip)), generationTrackSize);
            expect(
              find.descendant(of: slots, matching: find.byTooltip('槽位空闲')),
              findsNWidgets(3),
            );
            final busyTrack = find.descendant(
              of: firstLane,
              matching: find.byType(LinearProgressIndicator),
            );
            if (engine == 'GhostAneEmbed') {
              expect(
                tester.widget<LinearProgressIndicator>(busyTrack).value,
                isNull,
              );
            } else {
              expect(busyTrack, findsNothing);
            }
          }
          source.response = RuntimeTelemetry.splash({
            ...splashStatus(),
            'memory_actual': {'current_bytes': 8 << 30, 'peak_bytes': 9 << 30},
            'memory_plan': {
              'budget': {
                'hard_budget_bytes': 12 << 30,
                'maximum_batch_width': 2,
                'target_weights_bytes': 6 << 30,
              },
            },
            'kv': {'allocated_bytes': 512 << 20, 'active_bytes': 0},
            'disk': {
              'written_last_hour_bytes': 1024,
              'written_last_day_bytes': 1048576,
            },
            'state': {'idle_cached_cells': 2},
            'reasoning_effort': 'low',
            'http': {
              'requests': {'capacity': 2},
            },
            'active_requests': [
              {'id': 1, 'phase': 'prefill'},
              {'id': 2, 'phase': 'waiting_resources'},
            ],
            'scheduler': {
              'prefilling': 1,
              'waiting_resources': 1,
              'queued': 0,
              'waiting_prefix': 0,
              'waiting_mask': 0,
            },
          });
          await controller.refresh();
          await tester.pump();
          // The waiting request is queued and does not occupy a slot.
          for (final label in ['并发 2', 'prefill', '空闲', '排队 1']) {
            expect(
              find.descendant(of: slots, matching: find.text(label)),
              findsOneWidget,
            );
          }
          final instance = find.byKey(const Key('monitor-instance:0'));
          Finder reading(String label) =>
              find.descendant(of: instance, matching: find.text(label));
          expect(reading('Metal 当前 8.0 GiB / 12.0 GiB'), findsOneWidget);
          expect(reading('KV 已分配'), findsNothing);
          await tester.ensureVisible(reading('内存明细'));
          await tester.pump();
          await tester.tap(reading('内存明细'));
          await tester.pumpAndSettle();
          for (final label in ['运行分项', '内存预算', '512.0 MiB', '0 B', '主模型权重']) {
            expect(reading(label), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
          for (final label in [
            '磁盘缓存写入 1 小时 1.0 KiB',
            '磁盘缓存写入 24 小时 1.0 MiB',
            '空闲状态缓存单元 2',
            '强制思考强度 low',
          ]) {
            expect(
              find.descendant(
                of: find.byKey(const Key('monitor-instance:0')),
                matching: find.text(label),
              ),
              findsOneWidget,
            );
          }
          // Collapsing the expanded memory details shrinks the first item;
          // return to the top so subsequent assertions target that item.
          await tester.tap(reading('内存明细'));
          await tester.pumpAndSettle();
          tester
              .state<ScrollableState>(find.byType(Scrollable).first)
              .position
              .jumpTo(0);
          await tester.pump();
          source.response = RuntimeTelemetry.splash(
            encoderStatus(
              inputTokens: 285,
              wallSeconds: 0.6,
              gpuSeconds: 0.579168,
              completed: 7,
            ),
          );
          await controller.refresh();
          await tester.pump();
          await tester.pump();
          // An encoder with no batch limit labels its activity count; the row
          // list stays empty because no scoring task is reported yet.
          expect(reading('活动任务 0'), findsOneWidget);
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-slots:0')),
              matching: find.text('排队 — · 评分任务 7'),
            ),
            findsOneWidget,
          );
          expect(reading('评分进度未提供'), findsOneWidget);
          // The legacy slot-grid key is gone; the encoder row list is empty.
          expect(find.byKey(const ValueKey('monitor-lane:0:0')), findsNothing);
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-summary:0')),
              matching: find.text('输入 285'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-summary:0')),
              matching: find.text('已完成评分'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-summary:0')),
              matching: find.text('生成 · tok/s'),
            ),
            findsNothing,
          );
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-summary:0')),
              matching: find.text('GPU 前向 0.579 s'),
            ),
            findsOneWidget,
          );
          now = now.add(const Duration(seconds: 1));
          source.response = RuntimeTelemetry.splash(
            encoderStatus(
              inputTokens: 570,
              wallSeconds: 1.2,
              gpuSeconds: 0.6,
              completed: 10,
            ),
          );
          await controller.refresh();
          await tester.pump();
          await tester.pump();
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-summary:0')),
              matching: find.text('475.0'),
            ),
            findsOneWidget,
          );
          source.response = RuntimeTelemetry.splash({
            ...encoderStatus(completed: 10),
            'features': {'encoder_submit_batch_limit': 4},
            'active_requests': 2,
            'encoder_requests': [
              {'id': 41, 'phase': 'prefill', 'prompt_tokens': 8192},
              {'id': 42, 'phase': 'queued', 'prompt_tokens': 10},
            ],
          });
          await controller.refresh();
          await tester.pump();
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-slots:0')),
              matching: find.text('排队 1 · 评分任务 10'),
            ),
            findsOneWidget,
          );
          final task = find.byKey(const ValueKey('monitor-lane:0:0'));
          expect(
            find.descendant(of: task, matching: find.text('评分中')),
            findsOneWidget,
          );
          expect(
            find.descendant(of: task, matching: find.text('输入 8192 token')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('monitor-lane:0:1')),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-slots:0')),
              matching: find.text('评分批量 4'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-slots:0')),
              matching: find.text('排队'),
            ),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-slots:0')),
              matching: find.text('空闲'),
            ),
            findsAtLeastNWidgets(1),
          );
          final taskRows = find.descendant(
            of: find.byKey(const Key('monitor-slots:0')),
            matching: find.byKey(const ValueKey('monitor-lane:0:0')),
          );
          expect(taskRows, findsOneWidget);
          source.response = RuntimeTelemetry.splash({
            ...encoderStatus(completed: 10),
            'features': {'encoder_submit_batch_limit': 1},
            'active_requests': 2,
            'encoder_requests': [
              {'id': 41, 'phase': 'prefill', 'prompt_tokens': 8192},
              {'id': 42, 'phase': 'queued', 'prompt_tokens': 10},
            ],
          });
          await controller.refresh();
          await tester.pump();
          expect(taskRows, findsOneWidget);
          expect(
            find.byKey(const ValueKey('monitor-lane:0:1')),
            findsOneWidget,
          );
          source.response = RuntimeTelemetry.splash({
            ...encoderStatus(completed: 12),
            'features': {'encoder_submit_batch_limit': 4},
            'encoder_requests': <Object?>[],
          });
          await controller.refresh();
          await tester.pump();
          expect(
            find.byKey(const ValueKey('monitor-lane:0:0')),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: find.byKey(const Key('monitor-slots:0')),
              matching: find.text('空闲'),
            ),
            findsAtLeastNWidgets(1),
          );
          expect(taskRows, findsOneWidget);
          source.response = RuntimeTelemetry(
            capacity: 10000,
            running: 0,
            queued: 0,
          );
          await controller.refresh();
          await tester.pump();
          tester
              .state<ScrollableState>(find.byType(Scrollable).first)
              .position
              .jumpTo(0);
          await tester.pump();
          expect(
            find.descendant(of: slots, matching: find.text('并发 10000')),
            findsOneWidget,
          );
          final visibleLanes = find.descendant(
            of: find.byKey(const Key('monitor-slots:0')),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget.key is ValueKey<String> &&
                  (widget.key! as ValueKey<String>).value.startsWith(
                    'monitor-lane:0:',
                  ),
            ),
          );
          expect(visibleLanes.evaluate().length, lessThanOrEqualTo(10));
          expect(
            find.byKey(const ValueKey('monitor-lane:0:0')),
            findsOneWidget,
          );
          expect(
            find.byKey(const ValueKey('monitor-lane:0:9999')),
            findsNothing,
          );
          source.fail = true;
          await controller.refresh();
          await tester.pump();
          expect(controller.readings.first.telemetry, isNull);
          expect(reading('引擎无响应'), findsOneWidget);
          expect(
            find.descendant(of: slots, matching: find.text('空闲')),
            findsWidgets,
          );
          expect(
            controller.readings.first.target.run!.status,
            RuntimeInstanceStatus.ready,
          );
          source.fail = false;
          await tester.tap(find.byTooltip('下一页'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 30));
          // Start outside the nested lane list, so the outer list receives the drag.
          final outer = find.byType(ListView).first;
          for (
            var attempt = 0;
            attempt < 16 && find.text('instance-24').evaluate().isEmpty;
            attempt++
          ) {
            final start = tester.getTopLeft(outer) + const Offset(4, 40);
            await tester.dragFrom(start, const Offset(0, -250));
            await tester.pumpAndSettle();
          }
          expect(find.text('instance-24'), findsOneWidget);
          expect(find.text('instance-0'), findsNothing);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          final calls = source.calls;
          await controller.refresh();
          expect(source.calls, calls);
        },
      );
    }
  }
}
