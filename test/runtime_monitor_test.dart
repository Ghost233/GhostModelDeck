import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/runtime_memory.dart';
import 'package:ghost_model_deck/engines/runtime_monitor.dart';
import 'package:ghost_model_deck/engines/runtime_monitor_controller.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/gateway/council.dart';
import 'package:ghost_model_deck/gateway/jev_models.dart';
import 'package:ghost_model_deck/gateway/model_scenarios.dart';

import 'fixtures/council_runtime.dart';

void main() {
  test('embedding telemetry reports real llama.cpp and ANE worker state', () {
    final llama = RuntimeTelemetry.llama(
      isEmbedding: true,
      slots: [
        {'id': 0, 'is_processing': false},
        {
          'id': 1,
          'id_task': 3,
          'is_processing': true,
          'n_prompt_tokens': 1505,
          'n_prompt_tokens_processed': 512,
          'next_token': [
            {'n_decoded': 0},
          ],
        },
      ],
      metrics: 'llamacpp:requests_processing 0\nllamacpp:requests_deferred 2\n',
    );
    expect(llama.isEmbedding, isTrue);
    expect(llama.hasSlotSnapshot, isTrue);
    expect((llama.capacity, llama.running, llama.queued), (2, 1, 2));
    expect(llama.requests.single.processedTokens, 512);
    expect(llama.requests.single.generatedTokens, isNull);
    final idle = RuntimeTelemetry.llama(
      isEmbedding: true,
      slots: [
        {'id': 0, 'is_processing': false},
      ],
      metrics: 'llamacpp:requests_processing 1',
    );
    expect(idle.running, 0);
    expect(idle.requests, isEmpty);

    final ane = RuntimeTelemetry.ghostAneEmbed(
      'ghostane_requests_in_flight 2\nghostane_request_queue_depth 1\n',
      slots: [
        {'id': 0, 'is_processing': false},
        {
          'id': 1,
          'is_processing': true,
          'id_task': 5,
          'phase': 'embedding',
          'elapsed_ms': 40,
        },
      ],
    );
    expect((ane.capacity, ane.running, ane.queued), (2, 1, 1));
    expect(ane.hasSlotSnapshot, isTrue);
    expect(ane.applicationRequestsInFlight, isNull);
    final slot = ane.requests.single;
    expect(slot.id, 'slot-1-task-5');
    expect(slot.embeddingStage, EmbeddingStage.embedding);
    expect(slot.elapsedMs, 40);
    expect(slot.processedTokens, isNull);
    expect(RuntimeTelemetry.ghostAneEmbed(null).hasSlotSnapshot, isFalse);
  });

  test(
    'GhostAneEmbed exposes aggregate counters and live memory without slots',
    () {
      final data = RuntimeTelemetry.ghostAneEmbed('''
ghostane_http_requests_total{endpoint="/health",method="GET",status="200"} 99
ghostane_http_requests_total{endpoint="/v1/embeddings",method="POST",status="400"} 2
ghostane_http_requests_total{endpoint="/v1/embeddings",method="POST",status="200"} 3
ghostane_embedding_prompt_tokens_total 25
ghostane_requests_in_flight 4
ghostane_request_queue_depth 2
ghostane_process_physical_footprint_bytes 1024
''', capacity: 4);
      expect(data.isEmbedding, isTrue);
      expect(data.capacity, 4);
      expect(data.running, isNull);
      expect(data.applicationRequestsInFlight, 4);
      expect(data.queued, 2);
      expect(data.totalRequests, 3);
      expect(data.promptTokens, 25);
      expect(data.memory?.summary?.bytes, 1024);
      expect(data.requests, isEmpty);
      expect(data.generatedTokens, isNull);
      expect(data.notice, isNull);
      expect(
        RuntimeTelemetry.ghostAneEmbed(null).notice,
        contains('--metrics'),
      );
    },
  );

  test(
    'memory separates live measured, startup, budget and estimated values',
    () {
      final splash = RuntimeTelemetry.splash({
        ...splashStatus(),
        'memory_actual': {'current_bytes': 8 << 30, 'peak_bytes': 9 << 30},
        'memory_plan': {
          'model': {
            'memory': {'page_table_bytes': 64, 'window_table_bytes': 32},
          },
          'budget': {
            'hard_budget_bytes': 12 << 30,
            'draft_weights_bytes': 1 << 30,
          },
        },
        'memory_governor': {'host_reserve_bytes': 1 << 30},
        'streamed_experts': {
          'arena_bytes': 2 << 30,
          'staging_bytes': -1,
          'cap_bytes': 3 << 30,
        },
        'kv': {'active_bytes': 0, 'allocated_bytes': 512 << 20},
        'streamed_table': {'cache_bytes': 64 << 20, 'table_bytes': 12 << 30},
        'disk': {'used_bytes': 24 << 30},
      }).memory!;
      expect(splash.summary!.bytes, 8 << 30);
      expect(splash.summary!.limitBytes, 12 << 30);
      Map<String, int> bytes(
        RuntimeMemory memory,
        RuntimeMemorySource source,
      ) => {
        for (final item
            in memory.groups
                .where((g) => g.source == source)
                .expand((g) => g.items))
          item.label: item.bytes,
      };
      expect(bytes(splash, RuntimeMemorySource.current), {
        'Metal 峰值': 9 << 30,
        'KV 活跃': 0,
        'KV 已分配': 512 << 20,
        '专家缓存': 2 << 30,
        'PLE 缓存': 64 << 20,
      });
      expect(bytes(splash, RuntimeMemorySource.budget), {
        '专家存储上限': 3 << 30,
        '草稿权重': 1 << 30,
        '主机空闲预留目标': 1 << 30,
        '页表': 64,
        '窗口表': 32,
      });
      expect(RuntimeTelemetry.splash(splashStatus()).memory!.isEmpty, isTrue);
      final encoder = RuntimeTelemetry.splash({
        ...encoderStatus(),
        'memory': {
          'allocated_bytes': 2048,
          'loaded_weight_bytes': 1024,
          'workspace_bytes': 512,
        },
      }).memory!;
      expect(encoder.summary!.bytes, 2048);
      expect(bytes(encoder, RuntimeMemorySource.current), {
        '已加载权重': 1024,
        '工作缓冲': 512,
      });

      final omlx = RuntimeTelemetry.omlx(
        {
          'active_models': {
            'model_memory_used': 4096,
            'models': [
              {'id': 'selected', 'estimated_size': 1024, 'actual_size': 2048},
            ],
          },
          'runtime_cache': {
            'models': [
              {'id': 'other', 'hot_cache_size_bytes': 8192},
              {
                'id': 'selected',
                'hot_cache_size_bytes': 0,
                'hot_cache_max_bytes': 4096,
              },
            ],
          },
        },
        'selected',
        modelScoped: true,
      ).memory!;
      expect(omlx.summary, isNull);
      expect(bytes(omlx, RuntimeMemorySource.current), {'内存热缓存': 0});
      expect(bytes(omlx, RuntimeMemorySource.estimate), {
        '模型池驻留估算': 4096,
        '所选模型大小估算': 1024,
        '模型加载后增量（可能回退估算）': 2048,
      });

      final llama = LlamaStartupMemory()
        ..add('load_tensors:       Metal model buffer size = 512.00 MiB')
        ..add('load_tensors:     CPU_Mapped model buffer size = 8.50 MiB')
        ..add('llama_kv_cache:      Metal KV buffer size = 128.00 MiB')
        ..add('llama_context:      Metal compute buffer size = 32.00 MiB')
        ..add('unrelated: Metal KV buffer size = 1024.00 MiB');
      expect(bytes(llama.snapshot(), RuntimeMemorySource.startup), {
        '模型权重缓冲': (520 << 20) + (1 << 19),
        'KV 缓冲': 128 << 20,
        '计算缓冲': 32 << 20,
      });
    },
  );

  test('Splash 1.7 reports disk writes, idle states and sampled TTFT wait', () {
    final status = splashStatus();
    final old = RuntimeTelemetry.splash(status);
    expect(old.kvFormat, isNull);
    expect(old.diskWrittenHourBytes, isNull);
    expect(old.idleCachedCells, isNull);
    expect(old.ttftUnitWaitP50Ms, isNull);
    final data = RuntimeTelemetry.splash({
      ...status,
      'disk': {'written_last_hour_bytes': 0, 'written_last_day_bytes': 4096},
      'state': {'idle_cached_cells': 3},
      'metrics': {
        'ttft_parts_ms': {
          'unit_wait': {'p50': 2.5, 'samples': 7},
        },
      },
      'reasoning_effort': 'none',
      'identity': {
        'kv': {'format': 'nvfp4'},
      },
    });
    expect(data.diskWrittenHourBytes, 0);
    expect(data.diskWrittenDayBytes, 4096);
    expect(data.idleCachedCells, 3);
    expect(data.ttftUnitWaitP50Ms, 2.5);
    expect(data.reasoningEffort, 'none');
    expect(data.kvFormat, 'nvfp4');
  });

  test('encoder scoring batch width is separate from inference slots and HTTP admission', () {
    for (final width in [1, 2, 4]) {
      final data = RuntimeTelemetry.splash({
        ...encoderStatus(),
        'encoder_requests': <Object?>[],
        'features': {'encoder_submit_batch_limit': width},
        'http': {
          'requests': {'capacity': 256},
        },
      });
      expect(data.scoringBatchCapacity, width);
      expect(data.capacity, isNull);
    }
    for (final width in [null, 0, -1, 1.5, '4']) {
      final data = RuntimeTelemetry.splash({
        ...encoderStatus(),
        'features': {'encoder_submit_batch_limit': width},
      });
      expect(data.scoringBatchCapacity, isNull);
    }
  });
  test(
    'Splash encoder tasks expose native queue and scoring phases without slots',
    () {
      final data = RuntimeTelemetry.splash({
        ...encoderStatus(),
        'active_requests': 3,
        'encoder_requests': [
          {
            'id': 41,
            'phase': 'prefill',
            'prompt_tokens': 8192,
            'prompt_processed': null,
            'generated_tokens': 0,
          },
          {
            'id': 42,
            'phase': 'queued',
            'prompt_tokens': 10,
            'prompt_processed': null,
            'generated_tokens': 0,
          },
          {
            'id': 43,
            'phase': 'running',
            'prompt_tokens': 20,
            'prompt_processed': null,
            'generated_tokens': 0,
          },
        ],
        'frontend': {'waiting': 2},
      });
      expect(data.capacity, isNull);
      expect(data.running, 2);
      expect(data.queued, 3);
      expect(data.prefilling, 1);
      expect(data.requests.map((request) => request.phase), [
        RequestPhase.prefill,
        RequestPhase.queued,
        RequestPhase.running,
      ]);
      expect(data.requests.first.promptTokens, 8192);
      expect(data.requests.first.processedTokens, isNull);
      final idle = RuntimeTelemetry.splash({
        ...encoderStatus(),
        'encoder_requests': <Object?>[],
      });
      expect(idle.running, 0);
      expect(idle.queued, 0);
      expect(idle.requests, isEmpty);
    },
  );
  test('Splash encoder input tokens and wall time reach the monitor without inventing inference slots', () {
    final data = RuntimeTelemetry.splash({
      'ready': true,
      'generation': false,
      'model_kind': 'h2o-lightning',
      'active_requests': 0,
      'telemetry': {
        'completed_requests': 7,
        'total_input_tokens': 285,
        'total_prefill_gpu_seconds': 0.579168,
        'total_prefill_wall_seconds': 0.6,
      },
      'features': {'encoder_submit_batch_limit': 4},
      'http': {
        'requests': {'capacity': 1},
      },
      'frontend': {'waiting': 0},
    });
    expect(data.promptTokens, 285);
    expect(data.prefillSeconds, 0.6);
    expect(data.capacity, isNull);
    expect(data.generatedTokens, 0);
    expect(data.decodeSeconds, isNull);
    expect(data.totalRequests, isNull);
    expect(data.isEncoder, isTrue);
    expect(data.completedScoringTasks, 7);
    expect(data.prefillGpuSeconds, 0.579168);
  });
  test('older Splash encoder counters remain readable while unreported token and wall totals stay unknown', () {
    final data = RuntimeTelemetry.splash({
      'active_requests': 0,
      'model_kind': 'h2o-lightning',
      'telemetry': {
        'completed_requests': 7,
        'total_prefill_gpu_seconds': 0.579168,
      },
    });
    expect(data.isEncoder, isTrue);
    expect(data.running, 0);
    expect(data.completedScoringTasks, 7);
    expect(data.prefillGpuSeconds, 0.579168);
    expect(data.promptTokens, isNull);
    expect(data.prefillSeconds, isNull);
    expect(data.generatedTokens, 0);
    expect(data.decodeSeconds, isNull);
    expect(data.capacity, isNull);
    expect(data.totalRequests, isNull);
  });
  test('invalid encoder statistics are unknown rather than zero or a fabricated rate', () {
    final data = RuntimeTelemetry.splash({
      'generation': false,
      'active_requests': 0,
      'telemetry': {
        'completed_requests': -1,
        'total_input_tokens': 1.5,
        'total_prefill_gpu_seconds': double.nan,
        'total_prefill_wall_seconds': '0.6',
      },
    });
    expect(data.completedScoringTasks, isNull);
    expect(data.promptTokens, isNull);
    expect(data.prefillSeconds, isNull);
    expect(data.prefillGpuSeconds, isNull);
  });
  test('encoder minute speed uses cumulative input tokens and wall seconds rather than GPU time', () async {
    var now = DateTime.utc(2026, 11, 7);
    final source = TestMonitorSource()
      ..response = RuntimeTelemetry.splash(encoderStatus());
    final controller = RuntimeMonitorController(
      targets: () => [target('encoder', source)],
      interval: const Duration(hours: 1),
      now: () => now,
    );
    addTearDown(controller.dispose);
    controller.setActive(true);
    await Future<void>.delayed(Duration.zero);
    expect(controller.readings.single.minutePrefillPerSecond, isNull);
    now = now.add(const Duration(seconds: 1));
    source.response = RuntimeTelemetry.splash(
      encoderStatus(
        inputTokens: 285,
        wallSeconds: 0.6,
        gpuSeconds: 0.1,
        completed: 3,
      ),
    );
    await controller.refresh();
    expect(controller.readings.single.minutePrefillPerSecond, 475);
    expect(controller.readings.single.minuteDecodePerSecond, isNull);
  });
  test('a model-scoped oMLX response restores its own totals without using session speed as a minute rate', () {
    final data = RuntimeTelemetry.omlx(
      {
        'total_requests': 3,
        'total_prompt_tokens': 1200,
        'total_completion_tokens': 600,
        'avg_prefill_tps': 200,
        'avg_generation_tps': 50,
        'active_models': {
          'models': [
            {'id': 'selected', 'active_requests': 0},
            {'id': 'other', 'active_requests': 7},
          ],
        },
      },
      'selected',
      modelScoped: true,
    );
    expect(data.totalRequests, 3);
    expect(data.promptTokens, 1200);
    expect(data.generatedTokens, 600);
    expect(data.prefillSeconds, isNull);
    expect(data.decodeSeconds, isNull);
  });
  test('finished Splash requests awaiting finalization do not occupy inference slots', () {
    final status = splashStatus();
    status['active_requests'] = [
      ...status['active_requests'] as List,
      {'id': 4, 'phase': 'completed'},
      {'id': 5, 'phase': 'cancelled'},
      {'id': 6, 'phase': 'failed'},
    ];
    final data = RuntimeTelemetry.splash(status);
    expect(data.running, 2);
    expect(data.requests.map((request) => request.id), ['1', '2', '3']);
  });
  test('only owned live instances become monitor targets while aliases and pending edits preserve their run identity', () async {
    final runtime = await CouncilRuntime.create(
      modelCount: 1,
      sourceSystemone: true,
    );
    addTearDown(runtime.close);
    runtime.io.capacityProperties = {
      'default_generation_settings': {'n_ctx': 4096},
      'total_slots': 2,
    };
    final instances = LaunchInstances(
      catalog: runtime.catalog,
      file: File('${runtime.root.path}/instances.json'),
    );
    addTearDown(instances.close);
    final first = await instances.save(
      name: 'First',
      artifactId: runtime.library.state.artifacts.single.id,
      engineId: EngineCatalog.officialId,
      configuration: EngineLaunchConfiguration(
        formValues: {
          ...EngineLaunchConfiguration.initialValues,
          '--parallel': '2',
        },
      ),
    );
    final second = await instances.copy(first.id);
    await instances.copy(first.id);
    final council = CouncilController(
      catalog: runtime.catalog,
      launchInstances: instances,
    );
    addTearDown(council.close);
    await council.models.save(
      JevModelDefinition.council(
        name: 'committee',
        seats: council.models.availableBindings,
        timeout: const Duration(seconds: 2),
      ),
    );
    await council.scenarios.save(
      0,
      ModelScenario(
        displayName: 'alias',
        modelName: 'virtual',
        instanceId: first.id,
      ),
    );
    final monitor = RuntimeMonitorController.forInstances(instances);
    addTearDown(monitor.dispose);
    expect(monitor.targets(), isEmpty);
    await instances.start(first.id);
    await instances.start(second.id);
    final targets = monitor.targets();
    expect(targets.map((target) => target.id).toSet(), {first.id, second.id});
    expect(
      targets.map((target) => target.publicName),
      isNot(contains('virtual')),
    );
    expect(targets.first.engineName, contains('llama.cpp'));
    expect(targets.first.run!.inferenceConcurrency, 2);
    final identity = targets.first.identity;
    await instances.save(
      id: first.id,
      name: first.name,
      artifactId: first.artifactId,
      engineId: first.engineId,
      configuration: EngineLaunchConfiguration(argumentText: '-np 4'),
    );
    final pending = monitor.targets().singleWhere(
      (target) => target.id == first.id,
    );
    expect(pending.identity, identity);
    expect(pending.configuredConcurrency, isNull);
    expect(pending.run!.inferenceConcurrency, 2);
    await instances.stop(first.id);
    expect(monitor.targets().map((target) => target.id), [second.id]);
    await instances.stop(second.id);
    expect(monitor.targets(), isEmpty);
    expect(runtime.io.requests, isEmpty);
  });
  test('Splash inference slots respect the HTTP admission limit', () {
    final status = splashStatus();
    for (final (admission, expected) in [(2, 2), (4, 4), (256, 4), (0, 4)]) {
      status['http'] = {
        'requests': {'capacity': admission},
      };
      expect(RuntimeTelemetry.splash(status).capacity, expected);
    }
    status.remove('http');
    expect(RuntimeTelemetry.splash(status).capacity, 4);
    status['http'] = {
      'requests': {'capacity': 2},
    };
    status.remove('memory_plan');
    expect(RuntimeTelemetry.splash(status).capacity, isNull);
  });
  test(
    'unreported active requests stay unknown while explicit zero stays zero',
    () {
      final status = <String, Object?>{
        'ready': true,
        'scheduler': {
          'queued': 0,
          'waiting_resources': 0,
          'waiting_prefix': 0,
          'waiting_mask': 0,
        },
        'metrics': {'prefill_input_tokens': 0},
      };
      expect(RuntimeTelemetry.splash(status).running, isNull);
      status['active_requests'] = <Object?>[];
      expect(RuntimeTelemetry.splash(status).running, 0);
      expect(RuntimeTelemetry.splash(status).queued, 0);
    },
  );
  test('oMLX global totals do not become the selected instance totals', () {
    final data = RuntimeTelemetry.omlx({
      'total_requests': 1000,
      'total_prompt_tokens': 900000,
      'total_completion_tokens': 600000,
      'avg_generation_tps': 999,
      'active_models': {
        'models': [
          {'id': 'selected', 'active_requests': 0},
          {'id': 'other', 'active_requests': 7},
        ],
      },
    }, 'selected');
    expect(data.promptTokens, isNull);
    expect(data.generatedTokens, isNull);
    expect(data.totalRequests, isNull);
    expect(data.decodePerSecond, isNull);
  });
  test('Splash keeps engine totals separate from active request progress and rejects stale status', () {
    final status = splashStatus();
    final data = RuntimeTelemetry.splash(status);
    expect(data.running, 2);
    expect(data.queued, 1);
    expect(data.capacity, 4);
    expect(data.prefilling, 1);
    expect(data.decoding, 1);
    expect(data.requests.map((r) => r.phase), [
      RequestPhase.prefill,
      RequestPhase.decode,
      RequestPhase.queued,
    ]);
    expect(data.requests.first.processedTokens, 32);
    expect(data.promptTokens, 1200);
    expect(data.generatedTokens, 600);
    expect(data.prefillPerSecond, 200);
    expect(data.decodePerSecond, 50);
    expect(data.prefillSeconds, 6);
    expect(data.decodeSeconds, 12);
    status['transport'] = {'status_stale': true};
    expect(() => RuntimeTelemetry.splash(status), throwsFormatException);
  });
  test('llama exposes independent slot phases and metrics without inventing missing queue data', () {
    final slots = [
      {
        'id': 0,
        'is_processing': true,
        'n_prompt_tokens': 100,
        'n_prompt_tokens_processed': 40,
        'next_token': [
          {'n_decoded': 0},
        ],
      },
      {
        'id': 1,
        'is_processing': true,
        'next_token': [
          {'n_decoded': 6},
        ],
      },
      {
        'id': 2,
        'is_processing': false,
        'next_token': [
          {'n_decoded': 99},
        ],
      },
    ];
    final partial = RuntimeTelemetry.llama(slots: slots);
    expect(partial.capacity, 3);
    expect(partial.running, 2);
    expect(partial.requests.map((r) => r.phase), [
      RequestPhase.prefill,
      RequestPhase.decode,
    ]);
    expect(partial.queued, isNull);
    expect(partial.generatedTokens, isNull);
    expect(partial.notice, contains('--metrics'));
    final complete = RuntimeTelemetry.llama(
      slots: slots,
      metrics: 'llamacpp:requests_deferred 2\nllamacpp:prompt_tokens_total 1200\nllamacpp:tokens_predicted_total 600\nllamacpp:prompt_tokens_seconds 200\nllamacpp:predicted_tokens_seconds 50\nllamacpp:prompt_seconds_total 6\nllamacpp:tokens_predicted_seconds_total 12\n',
    );
    expect(complete.queued, 2);
    expect(complete.generatedTokens, 600);
    expect(complete.decodePerSecond, 50);
    expect(complete.prefillSeconds, 6);
    expect(complete.decodeSeconds, 12);
    expect(() => RuntimeTelemetry.llama(), throwsFormatException);
  });
  test('oMLX filters the selected model and handles waiting, prefill and decode rows', () {
    final data = RuntimeTelemetry.omlx({
      'total_requests': 3,
      'total_prompt_tokens': 1200,
      'total_completion_tokens': 600,
      'avg_prefill_tps': 200,
      'avg_generation_tps': 50,
      'active_models': {
        'models': [
          {'id': 'other', 'active_requests': 99},
          {
            'id': 'selected',
            'active_requests': 2,
            'waiting_requests': 1,
            'waiting': [
              {'request_id': 'a', 'prompt_tokens': 100},
            ],
            'prefilling': [
              {'request_id': 'b', 'total': 100, 'processed': 32, 'speed': 200},
            ],
            'generating': [
              {
                'request_id': 'c',
                'prompt_tokens': 100,
                'generated_tokens': 6,
                'max_tokens': 100,
                'tokens_per_second': 50,
              },
            ],
          },
        ],
      },
    }, 'selected');
    expect(data.capacity, isNull);
    expect(data.running, 2);
    expect(data.queued, 1);
    expect(data.requests.map((r) => r.id), ['a', 'b', 'c']);
    expect(data.requests.last.generatedTokens, 6);
    expect(data.totalRequests, isNull);
  });
  test(
    'HTTP monitoring cancels a pending response and enforces the body limit',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final entered = Completer<void>();
      final release = Completer<void>();
      server.listen((request) async {
        if (request.uri.path == '/hold') {
          entered.complete();
          await release.future;
        }
        try {
          request.response.write(
            request.uri.path == '/large'
                ? List.filled(2 * 1024 * 1024 + 1, 'x').join()
                : jsonEncode(splashStatus()),
          );
          await request.response.close();
        } on IOException {
          /* The cancelled client owns its close. */
        }
      });
      final cancellation = DecisionCancellation();
      final pending = readMonitorHttp(
        Uri.parse('http://127.0.0.1:${server.port}/hold'),
        cancellation: cancellation,
      );
      final rejected = expectLater(pending, throwsA(anything));
      await entered.future;
      cancellation.cancel();
      await rejected;
      release.complete();
      await expectLater(
        readMonitorHttp(
          Uri.parse('http://127.0.0.1:${server.port}/large'),
          cancellation: DecisionCancellation(),
        ),
        throwsFormatException,
      );
    },
  );
  test('one page polls at most 20 instances, minute buffers are bounded and inactive pages do not poll', () async {
    var now = DateTime.utc(2026, 10, 17);
    final source = TestMonitorSource()
      ..response = RuntimeTelemetry(
        promptTokens: 0,
        generatedTokens: 0,
        prefillSeconds: 0,
        decodeSeconds: 0,
      );
    final controller = RuntimeMonitorController(
      targets: () => [for (var i = 0; i < 25; i++) target('$i', source)],
      interval: const Duration(hours: 1),
      now: () => now,
    );
    addTearDown(controller.dispose);
    controller.setActive(true);
    await Future<void>.delayed(Duration.zero);
    expect(source.calls, 20);
    expect(source.maxActive, lessThanOrEqualTo(4));
    expect(controller.readings.length, 20);
    controller.setPage(1);
    await Future<void>.delayed(Duration.zero);
    expect(controller.readings.length, 5);
    expect(source.calls, 25);
    for (var i = 0; i < 125; i++) {
      now = now.add(const Duration(seconds: 1));
      source.response = RuntimeTelemetry(
        promptTokens: (i + 1) * 100,
        generatedTokens: (i + 1) * 20,
        prefillSeconds: (i + 1).toDouble(),
        decodeSeconds: (i + 1).toDouble(),
      );
      await controller.refresh();
    }
    expect(
      controller.bufferedSampleCount,
      lessThanOrEqualTo(25 * 2 * RuntimeMonitorController.minuteSampleLimit),
    );
    expect(controller.bufferedSampleCount, greaterThan(125));
    expect(controller.readings.first.minutePrefillPerSecond, 100);
    expect(controller.readings.first.minuteDecodePerSecond, 20);
    controller.setActive(false);
    final calls = source.calls;
    await controller.refresh();
    expect(source.calls, calls);
  });
  test('late results from a replaced generation or hidden page are never published', () async {
    final source = TestMonitorSource()..gate = Completer<RuntimeTelemetry>();
    var generation = 1;
    final controller = RuntimeMonitorController(
      targets: () => [target('a', source, generation: generation)],
      interval: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);
    controller.setActive(true);
    await Future<void>.delayed(Duration.zero);
    generation = 2;
    source.gate!.complete(RuntimeTelemetry(decodePerSecond: 999));
    await Future<void>.delayed(Duration.zero);
    expect(controller.readings.first.telemetry, isNull);
    source.gate = null;
    await controller.refresh();
    expect(controller.readings.first.target.run!.generation, 2);
    expect(controller.readings.first.minutePrefillPerSecond, isNull);
    final buffered = controller.bufferedSampleCount;
    source.gate = Completer<RuntimeTelemetry>();
    final pending = controller.refresh();
    controller.setActive(false);
    source.gate!.complete(RuntimeTelemetry(decodePerSecond: 888));
    await pending;
    expect(controller.bufferedSampleCount, buffered);
    expect(controller.readings.first.telemetry!.decodePerSecond, 50);
  });
  test('failed reads clear current minute metrics without turning missing data into zero', () async {
    final source = TestMonitorSource();
    final controller = RuntimeMonitorController(
      targets: () => [target('a', source)],
      interval: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);
    controller.setActive(true);
    await Future<void>.delayed(Duration.zero);
    source.fail = true;
    await controller.refresh();
    expect(controller.readings.first.telemetry, isNull);
    expect(controller.readings.first.error, contains('failed'));
    expect(controller.readings.first.minutePrefillPerSecond, isNull);
    expect(controller.readings.first.minuteDecodePerSecond, isNull);
  });

  group('T9 monitor polling, slot identity and keep-alive regressions', () {
    test(
      'setPage or refresh during busy triggers immediate follow-up refresh',
      () async {
        final source = TestMonitorSource()
          ..gate = Completer<RuntimeTelemetry>();
        final controller = RuntimeMonitorController(
          targets: () => [for (var i = 0; i < 21; i++) target('m$i', source)],
          interval: const Duration(hours: 1),
        );
        addTearDown(controller.dispose);
        controller.setActive(true);
        await Future<void>.delayed(Duration.zero);
        expect(source.calls, 4);

        // Trigger refresh while in-flight, then complete gate.
        unawaited(controller.refresh());
        source.gate!.complete(RuntimeTelemetry.splash(splashStatus()));
        source.gate = null;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(source.calls, greaterThan(20));
      },
    );

    test('transient TimeoutException retains last valid telemetry with stale: true and keeps baseline', () async {
      var now = DateTime.utc(2026, 1, 1, 0, 0, 0);
      final source = TestMonitorSource()
        ..response = RuntimeTelemetry(
          promptTokens: 100,
          prefillSeconds: 1.0,
          generatedTokens: 10,
          decodeSeconds: 1.0,
        );
      final controller = RuntimeMonitorController(
        targets: () => [target('a', source)],
        interval: const Duration(hours: 1),
        now: () => now,
      );
      addTearDown(controller.dispose);
      controller.setActive(true);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(seconds: 1));
      source.response = RuntimeTelemetry(
        promptTokens: 300,
        prefillSeconds: 2.0,
        generatedTokens: 50,
        decodeSeconds: 2.0,
      );
      await controller.refresh();
      expect(controller.readings.single.minuteDecodePerSecond, 40);
      final bufferedBefore = controller.bufferedSampleCount;

      source.failure = TimeoutException('slow');
      await controller.refresh();
      final reading = controller.readings.single;
      expect(reading.stale, isTrue);
      expect(reading.telemetry?.generatedTokens, 50);
      expect(reading.minuteDecodePerSecond, 40);
      expect(controller.bufferedSampleCount, bufferedBefore);
    });

    test(
      'idle and unchanged ticks emit zero redundant notifyListeners',
      () async {
        var notifications = 0;
        final emptyController = RuntimeMonitorController(
          targets: () => const [],
          interval: const Duration(hours: 1),
        )..addListener(() => notifications++);
        addTearDown(emptyController.dispose);
        emptyController.setActive(true);
        await Future<void>.delayed(Duration.zero);
        final afterFirst = notifications;
        await emptyController.refresh();
        await emptyController.refresh();
        expect(notifications, afterFirst);

        final source = TestMonitorSource()
          ..response = RuntimeTelemetry(capacity: 2, running: 0);
        var readyNotifications = 0;
        final readyController = RuntimeMonitorController(
          targets: () => [target('a', source)],
          interval: const Duration(hours: 1),
        )..addListener(() => readyNotifications++);
        addTearDown(readyController.dispose);
        readyController.setActive(true);
        await Future<void>.delayed(Duration.zero);
        final afterReadyInit = readyNotifications;
        await readyController.refresh();
        await readyController.refresh();
        expect(readyNotifications, afterReadyInit);
      },
    );

    test('llama RequestProgress.id includes id_task when present', () {
      final withoutTask = RuntimeTelemetry.llama(
        slots: [
          {'id': 0, 'is_processing': true},
        ],
      );
      expect(withoutTask.requests.single.id, 'slot-0');

      final withTask = RuntimeTelemetry.llama(
        slots: [
          {'id': 0, 'id_task': 77, 'is_processing': true},
        ],
      );
      expect(withTask.requests.single.id, 'slot-0-task-77');
    });

    test('Splash loosely sums partial optional queue fields and RuntimeMemory accepts whole double bytes', () {
      final partial = RuntimeTelemetry.splash({
        'scheduler': {'queued': 1, 'waiting_resources': 2},
        'active_requests': 0,
      });
      expect(partial.queued, 3);

      final invalid = RuntimeTelemetry.splash({
        'scheduler': {'queued': 'bad'},
        'active_requests': 0,
      });
      expect(invalid.queued, isNull);

      final memory = RuntimeMemory.splash({
        'memory_actual': {'current_bytes': 1024.0},
        'memory_governor': {'host_reserve_bytes': 2048.0},
        'memory_plan': {
          'budget': {'hard_budget_bytes': 4096.0},
        },
      }, encoder: false);
      expect(memory.summary?.bytes, 1024);
      expect(memory.summary?.limitBytes, 4096);
      final hostItem = memory.groups
          .expand((g) => g.items)
          .firstWhere((item) => item.label == '主机空闲预留目标');
      expect(hostItem.bytes, 2048);
      expect(hostItem.parameter, isNull);

      final fractional = RuntimeMemory.splash({
        'memory_actual': {'current_bytes': 1024.5},
      }, encoder: false);
      expect(fractional.summary, isNull);
    });

    test(
      'readMonitorHttp reuses shared keep-alive client and cancels promptly',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => server.close(force: true));
          final hold = Completer<void>();
          addTearDown(() {
            if (!hold.isCompleted) hold.complete();
          });
          server.listen((req) async {
            await req.drain<void>();
            if (req.uri.path == '/hang') {
              await hold.future;
            } else {
              req.response.write('ok');
            }
            await req.response.close();
          });
          final shared = HttpClient();
          addTearDown(() => shared.close(force: true));
          final uri = Uri.parse('http://127.0.0.1:${server.port}/ok');
          final body = await runWithMonitorHttpClient(
            shared,
            () => readMonitorHttp(uri, cancellation: DecisionCancellation()),
          );
          expect(body, 'ok');

          final cancellation = DecisionCancellation();
          final pending = runWithMonitorHttpClient(
            shared,
            () => readMonitorHttp(
              Uri.parse('http://127.0.0.1:${server.port}/hang'),
              cancellation: cancellation,
            ),
          );
          await Future<void>.delayed(const Duration(milliseconds: 20));
          cancellation.cancel();
          await expectLater(pending, throwsA(isA<HttpException>()));

          // Shared client remains usable for subsequent requests.
          expect(
            await runWithMonitorHttpClient(
              shared,
              () => readMonitorHttp(uri, cancellation: DecisionCancellation()),
            ),
            'ok',
          );
        }, _MonitorTestHttpOverrides());
      },
    );
  });
}

Map<String, Object?> encoderStatus({
  int inputTokens = 0,
  double wallSeconds = 0,
  double gpuSeconds = 0,
  int completed = 0,
}) => {
  'generation': false,
  'model_kind': 'h2o-lightning',
  'active_requests': 0,
  'telemetry': {
    'completed_requests': completed,
    'total_input_tokens': inputTokens,
    'total_prefill_wall_seconds': wallSeconds,
    'total_prefill_gpu_seconds': gpuSeconds,
  },
};

Map<String, Object?> splashStatus() => {
  'memory_plan': {
    'budget': {'maximum_batch_width': 4},
  },
  'transport': {'status_stale': false},
  'http': {
    'requests': {'capacity': 4},
  },
  'scheduler': {
    'queued': 1,
    'waiting_resources': 0,
    'waiting_prefix': 0,
    'waiting_mask': 0,
    'prefilling': 1,
    'decoding': 1,
  },
  'requests': {'submitted': 10},
  'metrics': {
    'prefill_input_tokens': 1200,
    'decode_output_tokens': 600,
    'prefill_tokens_per_second': 200,
    'decode_tokens_per_second': 50,
    'prefill_wall_ms': 6000,
    'decode_wall_ms': 12000,
  },
  'active_requests': [
    {
      'id': 1,
      'phase': 'prefill',
      'prompt_tokens': 100,
      'prompt_processed': 32,
      'generated_tokens': 0,
      'max_new_tokens': 100,
    },
    {
      'id': 2,
      'phase': 'decode',
      'prompt_tokens': 100,
      'prompt_processed': 100,
      'generated_tokens': 6,
      'max_new_tokens': 100,
    },
    {'id': 3, 'phase': 'queued', 'prompt_tokens': 100},
  ],
};

MonitorTarget target(
  String id,
  RuntimeMonitorSource source, {
  int generation = 1,
}) => MonitorTarget(
  id: id,
  name: 'instance $id',
  publicName: 'instance-$id',
  status: '运行中',
  source: source,
  run: RuntimeInstance(
    id: 'run-$id',
    artifactId: 'asset-$id',
    status: RuntimeInstanceStatus.ready,
    generation: generation,
    activeRequests: 0,
    acceptingRequests: true,
    hasLiveProcess: true,
    capabilities: {RuntimeCapability.textGeneration},
    inferenceConcurrency: 4,
  ),
);

class TestMonitorSource implements RuntimeMonitorSource {
  int calls = 0, active = 0, maxActive = 0;
  bool fail = false;
  Object? failure;
  RuntimeTelemetry? response;
  Completer<RuntimeTelemetry>? gate;
  @override
  Future<RuntimeTelemetry> readTelemetry(
    String instanceId, {
    required DecisionCancellation cancellation,
  }) async {
    calls++;
    active++;
    if (active > maxActive) maxActive = active;
    try {
      if (failure != null) throw failure!;
      if (fail) throw StateError('failed');
      return gate == null
          ? response ?? RuntimeTelemetry.splash(splashStatus())
          : await gate!.future;
    } finally {
      active--;
    }
  }
}

class _MonitorTestHttpOverrides extends HttpOverrides {}
