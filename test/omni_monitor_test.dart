import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/omni_engine_models.dart';
import 'package:ghost_model_deck/engines/runtime_monitor.dart';
import 'package:ghost_model_deck/engines/runtime_monitor_controller.dart';
import 'package:ghost_model_deck/ui/omni_monitor_panel.dart';
import 'package:ghost_model_deck/ui/runtime_monitor_page.dart';

import 'fixtures/council_runtime.dart';

void main() {
  testWidgets('首屏显示最新帧、概率与容量，选择历史帧可查看耗时', (tester) async {
    final data = omni(
      frames: [
        OmniFrameMetric.tryParseCsvLine('8,listen,4,8,12,200,0,0')!,
        OmniFrameMetric.tryParseCsvLine('9,speak,5,22,27,8192,3,0')!,
      ],
      session: const OmniSessionObservation(pSpeak: 0.72, lsThreshold: 0.5),
    );
    await pumpPanel(tester, data, details: false);
    expect(find.text('正在说话'), findsOneWidget);
    expect(find.text('72%'), findsOneWidget);
    expect(find.text('50%'), findsOneWidget);
    expect(find.textContaining('--ctx-size'), findsNothing);
    expect(find.byKey(const Key('omni-frame-9')), findsNothing);
    await tester.tap(find.byKey(const Key('omni-bar-8')));
    await tester.pump();
    expect(find.text('第 8 帧 · 听'), findsOneWidget);
    expect(find.text('12 ms'), findsOneWidget);
    await tester.tap(find.text('回到最新'));
    await tester.pump();
    expect(find.text('27 ms'), findsWidgets);
    await tester.tap(find.text('上下文'));
    await tester.pumpAndSettle();
    expect(find.text('8192 Token'), findsOneWidget);
    await tester.tap(find.text('语音'));
    await tester.pumpAndSettle();
    expect(find.text('3 Token'), findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(350, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
  testWidgets('/live HTTP 200 ok shows normal status, sessions and stalled', (
    tester,
  ) async {
    final live = OmniLiveStatus.parse(
      '{"engine":"comni","status":"ok","sessions":2,"stalled":0}',
      httpStatus: 200,
    );
    expect(live.isOk, isTrue);
    await pumpPanel(tester, omni(live: live));
    expect(find.text('正常'), findsOneWidget);
    expect(find.textContaining('活跃会话 sessions：2'), findsOneWidget);
    expect(find.textContaining('卡顿会话 stalled：0'), findsOneWidget);
    expect(find.text('卡顿（HTTP 503）'), findsNothing);
    expect(find.text('引擎无响应'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    '/live HTTP 503 stalled shows error label, stalled and oldest_stall_ms',
    (tester) async {
      final live = OmniLiveStatus.parse(
        '{"engine":"comni","status":"stalled","sessions":1,"stalled":1,"oldest_stall_ms":1500}',
        httpStatus: 503,
      );
      expect(live.isStalled, isTrue);
      await pumpPanel(tester, omni(live: live));
      expect(find.text('卡顿（HTTP 503）'), findsOneWidget);
      expect(find.textContaining('卡顿会话 stalled：1'), findsOneWidget);
      expect(
        find.textContaining('最长卡顿 oldest_stall_ms：1500 ms'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('/live stall_check off is called out explicitly', (tester) async {
    final live = OmniLiveStatus.parse(
      '{"engine":"comni","status":"ok","sessions":0,"stalled":0,"stall_check":"off"}',
      httpStatus: 200,
    );
    expect(live.stallCheckOff, isTrue);
    await pumpPanel(tester, omni(live: live));
    expect(find.text('卡顿检测已关闭（stall_check: off）'), findsOneWidget);
    expect(find.text('空闲，已清除旧帧'), findsOneWidget);
  });

  testWidgets('/live failure still shows metrics.csv frames independently', (
    tester,
  ) async {
    final frames = [
      OmniFrameMetric.tryParseCsvLine('7,speak,12.5,340,352.5,1024,48,18')!,
    ];
    await pumpPanel(tester, omni(liveError: '监控接口 HTTP 500', frames: frames));
    expect(find.byKey(const Key('omni-live-error')), findsOneWidget);
    expect(find.textContaining('监控接口 HTTP 500'), findsOneWidget);
    expect(find.byKey(const Key('omni-frame-7')), findsOneWidget);
    expect(find.text('说'), findsOneWidget);
    expect(find.textContaining('12.5'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('metrics.csv error keeps /live status visible', (tester) async {
    final live = OmniLiveStatus.parse(
      '{"engine":"comni","status":"ok","sessions":2,"stalled":0}',
      httpStatus: 200,
    );
    await pumpPanel(
      tester,
      omni(live: live, liveError: null, metricsError: 'metrics.csv 表头格式不匹配'),
    );
    expect(find.text('正常'), findsOneWidget);
    expect(
      find.textContaining('metrics.csv 读取错误：metrics.csv 表头格式不匹配'),
      findsOneWidget,
    );
  });

  testWidgets(
    'idleCleared clears old frames and empty idle sessions show idle',
    (tester) async {
      final frames = [
        OmniFrameMetric.tryParseCsvLine('7,speak,12.5,340,352.5,1024,48,18')!,
      ];
      await pumpPanel(tester, omni(idleCleared: true, frames: frames));
      expect(find.text('空闲，已清除旧帧'), findsOneWidget);
      expect(find.byKey(const Key('omni-frame-7')), findsNothing);

      final live = OmniLiveStatus.parse(
        '{"engine":"comni","status":"ok","sessions":0,"stalled":0}',
        httpStatus: 200,
      );
      await pumpPanel(tester, omni(live: live));
      expect(find.text('空闲，已清除旧帧'), findsOneWidget);
      expect(find.byKey(const Key('omni-frame-7')), findsNothing);
    },
  );

  testWidgets(
    'launch configuration is distinct from observed WS session overrides',
    (tester) async {
      const options = OmniLaunchOptions(
        contextSize: 8192,
        moeSlotBank: 128,
        moeDecodeWindow: 24,
        mediaType: 2,
        duplexMode: true,
        useTts: true,
        fcMode: false,
        visionBackend: 'metal',
        ttsGpuLayers: 99,
        token2wavDevice: 'cpu',
        lsDecisionMode: 'binary',
        speakThreshold: 0.6,
        lsStrictUnit: true,
        lsLogProb: false,
        slidingWindowMode: 'kv_surgery',
        maxSliceNums: 4,
      );
      const session = OmniSessionObservation(
        sessionId: 'sess-1',
        mode: 'full_duplex',
        fc: true,
        useTts: false,
        fcDuplex: true,
        pSpeak: 0.42,
        lsDecision: 'speak',
        visionTokens: 128,
        visionSlices: 3,
        lsMode: 'hybrid',
        lsFix: true,
        lsThreshold: 0.55,
        lsStrictUnit: true,
        lsLogProb: false,
        relayConnected: true,
      );
      await pumpPanel(tester, omni(launchOptions: options, session: session));
      expect(
        find.textContaining('客户端可在 session.init 中覆盖模式、TTS、FC 和会话参数。'),
        findsOneWidget,
      );
      expect(find.text('全双工 duplex_mode：true'), findsOneWidget);
      expect(find.text('媒体类型 media_type：2'), findsOneWidget);
      expect(find.text('TTS use_tts：true'), findsOneWidget);
      expect(find.text('FC fc_mode：false'), findsOneWidget);
      expect(find.text('视觉后端 vision_backend：metal'), findsOneWidget);
      expect(find.text('TTS GPU 层 tts_gpu_layers：99'), findsOneWidget);
      expect(find.text('Token2Wav 设备 token2wav_device：cpu'), findsOneWidget);
      expect(find.text('上下文 --ctx-size：8192'), findsOneWidget);
      expect(find.text('权重加载：LES 按需加载'), findsOneWidget);
      expect(find.text('MoE Slot Bank --moe-slot-bank：128'), findsOneWidget);
      expect(
        find.text('MoE Decode Window --moe-decode-window：24'),
        findsOneWidget,
      );
      expect(find.text('ls_decision_mode：binary'), findsOneWidget);
      expect(find.text('speak_threshold：0.6'), findsOneWidget);
      expect(find.text('ls_strict_unit：true'), findsOneWidget);
      expect(find.text('ls_log_prob：false'), findsOneWidget);
      expect(find.text('sliding_window_mode：kv_surgery'), findsOneWidget);
      expect(find.text('max_slice_nums：4'), findsOneWidget);
      expect(find.text('会话 ID：sess-1'), findsOneWidget);
      expect(find.text('mode：full_duplex'), findsOneWidget);
      expect(find.text('fc：true'), findsOneWidget);
      expect(find.text('use_tts：false'), findsOneWidget);
      expect(find.text('fc_duplex：true'), findsOneWidget);
      expect(find.text('转发连接：true'), findsOneWidget);
      expect(find.text('决策模式：hybrid'), findsOneWidget);
      expect(find.text('决策修正：true'), findsOneWidget);
      expect(find.text('说话阈值：0.55'), findsOneWidget);
      expect(find.text('严格单元：true'), findsOneWidget);
      expect(find.text('记录概率：false'), findsOneWidget);
      expect(find.text('听说决策 ls_decision：speak'), findsOneWidget);
      expect(find.text('说话概率 p_speak：0.42'), findsOneWidget);
      expect(find.text('视觉 Token：128'), findsOneWidget);
      expect(find.text('视觉切片：3'), findsOneWidget);
      expect(find.text('等待客户端建立会话'), findsNothing);
    },
  );

  testWidgets('empty WS session explains only launch configuration is shown', (
    tester,
  ) async {
    await pumpPanel(tester, omni(session: const OmniSessionObservation()));
    expect(find.text('等待客户端建立会话'), findsOneWidget);
    expect(find.text('ls_decision_mode：默认'), findsOneWidget);
  });

  testWidgets(
    'relayUri is promoted, endpoints and unsupported OpenAI list shown',
    (tester) async {
      await pumpPanel(
        tester,
        omni(relayUri: Uri.parse('ws://127.0.0.1:9001/backend')),
      );
      expect(find.text('WS 转发地址：ws://127.0.0.1:9001/backend'), findsOneWidget);
      expect(
        find.text(
          '原生端点：GET /health · GET /live · POST /v1/stream/omni_init · WS /backend',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('不支持普通 OpenAI 端点'), findsOneWidget);
      expect(find.textContaining('/v1/chat/completions'), findsOneWidget);

      await pumpPanel(tester, omni(port: 8080));
      expect(find.textContaining('127.0.0.1:8080'), findsOneWidget);
      expect(find.textContaining('未启用转发'), findsOneWidget);
    },
  );

  testWidgets('frame metrics never fabricate throughput', (tester) async {
    final frames = [
      OmniFrameMetric.tryParseCsvLine('1,init,10,0,10,0,0,0')!,
      OmniFrameMetric.tryParseCsvLine('2,listen,20,0,20,64,0,0')!,
      OmniFrameMetric.tryParseCsvLine('3,listen_forced,0,0,0,64,0,0')!,
      OmniFrameMetric.tryParseCsvLine('4,speak,30,400,430,64,24,12.5')!,
      OmniFrameMetric.tryParseCsvLine('5,fc_unit,5,15,20,80,2,0')!,
    ];
    final live = OmniLiveStatus.parse(
      '{"engine":"comni","status":"ok","sessions":1,"stalled":0}',
      httpStatus: 200,
    );
    await pumpPanel(tester, omni(live: live, frames: frames));
    expect(find.byKey(const Key('omni-frame-5')), findsOneWidget);
    expect(find.text('初始化'), findsOneWidget);
    expect(find.text('听'), findsOneWidget);
    expect(find.text('强制听'), findsOneWidget);
    expect(find.text('FC 单元'), findsOneWidget);
    expect(find.textContaining('队列 ms（主要 FC）'), findsOneWidget);
    final texts = tester
        .widgetList<Text>(find.byType(Text))
        .map((widget) => widget.data ?? '')
        .join('\n');
    expect(texts, isNot(contains('token/s')));
    expect(texts, isNot(contains('tokens/s')));
    expect(texts, isNot(contains('TPS')));
    expect(texts, isNot(contains('估算速度')));
  });

  testWidgets('asset layout shows present and missing sibling directories', (
    tester,
  ) async {
    final present = <String, bool>{
      for (final name in OmniDefaults.requiredSiblingDirectories)
        name: name != 'audio',
    };
    final assets = OmniAssetLayout(
      modelDirectory: '/tmp/omni-model',
      present: present,
    );
    await pumpPanel(tester, omni(assets: assets));
    expect(find.byKey(const Key('omni-assets')), findsOneWidget);
    expect(find.text('模型组合资产状态'), findsOneWidget);
    expect(find.text('vision/：就绪'), findsOneWidget);
    expect(find.text('audio/：缺失'), findsOneWidget);
    expect(find.text('tts/：就绪'), findsOneWidget);
    expect(
      find.text('${OmniDefaults.requiredSiblingDirectories.last}/：就绪'),
      findsOneWidget,
    );
  });

  testWidgets('instance header shows name, status, engine and stale hint', (
    tester,
  ) async {
    await pumpPanel(
      tester,
      omni(),
      stale: true,
      error: 'TimeoutException: 读取超时',
    );
    expect(find.text('Omni 实例'), findsOneWidget);
    expect(find.text('运行中'), findsOneWidget);
    expect(find.text('llama-omni-server'), findsOneWidget);
    expect(find.text('引擎无响应'), findsOneWidget);
  });

  test('RuntimeMonitorController detects Omni live, frames, session and relayUri changes', () async {
    final source = _Source();
    final controller = RuntimeMonitorController(
      targets: () => [_target(source)],
      interval: const Duration(hours: 1),
    );
    addTearDown(controller.dispose);
    var notifications = 0;
    controller.addListener(() => notifications++);
    final live = OmniLiveStatus.parse(
      '{"engine":"comni","status":"ok","sessions":1,"stalled":0}',
      httpStatus: 200,
    );
    source.response = omniRuntime(omni: omni(live: live));
    controller.setActive(true);
    for (var i = 0; i < 50; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
      if (controller.readings.isNotEmpty &&
          controller.readings.single.telemetry != null) {
        break;
      }
    }
    expect(controller.readings.single.telemetry?.omni?.live?.sessions, 1);
    final initial = notifications;
    await controller.refresh();
    expect(notifications, initial, reason: 'unchanged Omni telemetry');

    final stalled = OmniLiveStatus(
      httpStatus: 503,
      engine: 'comni',
      status: 'stalled',
      sessions: 1,
      stalled: 1,
      oldestStallMs: 1200,
    );
    source.response = omniRuntime(omni: omni(live: stalled));
    await controller.refresh();
    expect(notifications, greaterThan(initial));
    var last = notifications;

    final frames = [
      OmniFrameMetric.tryParseCsvLine('1,speak,30,400,430,64,24,12.5')!,
    ];
    source.response = omniRuntime(
      omni: omni(live: stalled, frames: frames),
    );
    await controller.refresh();
    expect(notifications, greaterThan(last));
    last = notifications;

    const session = OmniSessionObservation(
      sessionId: 'sess-1',
      mode: 'full_duplex',
      pSpeak: 0.42,
      visionTokens: 128,
    );
    source.response = omniRuntime(
      omni: omni(live: stalled, frames: frames, session: session),
    );
    await controller.refresh();
    expect(notifications, greaterThan(last));
    last = notifications;

    source.response = omniRuntime(
      omni: omni(
        live: stalled,
        frames: frames,
        session: session,
        relayUri: Uri.parse('ws://127.0.0.1:9999/backend'),
      ),
    );
    await controller.refresh();
    expect(notifications, greaterThan(last));
    expect(
      controller.readings.single.telemetry?.omni?.relayUri.toString(),
      'ws://127.0.0.1:9999/backend',
    );
  });

  test('readMonitorHttpWithStatus returns 200 and accepted 503 bodies while readMonitorHttp still rejects 503', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        await request.drain<void>();
        if (request.uri.path == '/live-stalled') {
          request.response.statusCode = HttpStatus.serviceUnavailable;
          request.response.write(
            '{"engine":"comni","status":"stalled","sessions":1,"stalled":1,"oldest_stall_ms":1200}',
          );
        } else if (request.uri.path == '/boom') {
          request.response.statusCode = HttpStatus.internalServerError;
          request.response.write('boom');
        } else {
          request.response.write('ok');
        }
        await request.response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final ok = await readMonitorHttpWithStatus(
        Uri.parse('$base/ok'),
        cancellation: DecisionCancellation(),
      );
      expect(ok.statusCode, 200);
      expect(ok.body, 'ok');
      final stalled = await readMonitorHttpWithStatus(
        Uri.parse('$base/live-stalled'),
        cancellation: DecisionCancellation(),
        acceptedStatuses: const {200, 503},
      );
      expect(stalled.statusCode, 503);
      expect(stalled.body, contains('stalled'));
      final parsed = OmniLiveStatus.parse(
        stalled.body,
        httpStatus: stalled.statusCode,
      );
      expect(parsed.isStalled, isTrue);
      expect(parsed.oldestStallMs, 1200);
      await expectLater(
        readMonitorHttp(
          Uri.parse('$base/live-stalled'),
          cancellation: DecisionCancellation(),
        ),
        throwsA(isA<HttpException>()),
      );
      await expectLater(
        readMonitorHttpWithStatus(
          Uri.parse('$base/boom'),
          cancellation: DecisionCancellation(),
          acceptedStatuses: const {200, 503},
        ),
        throwsA(isA<HttpException>()),
      );
    }, _TestHttpOverrides());
  });

  testWidgets(
    'RuntimeMonitorPage renders OmniMonitorPanel for Omni telemetry',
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
      final live = OmniLiveStatus.parse(
        '{"engine":"comni","status":"ok","sessions":1,"stalled":0}',
        httpStatus: 200,
      );
      final source = _Source()..response = omniRuntime(omni: omni(live: live));
      final controller = RuntimeMonitorController(
        targets: () => [_target(source)],
        interval: const Duration(hours: 1),
      );
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RuntimeMonitorPage(
              instances: instances,
              active: true,
              controller: controller,
            ),
          ),
        ),
      );
      for (
        var i = 0;
        i < 20 && find.byType(OmniMonitorPanel).evaluate().isEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(find.byType(OmniMonitorPanel), findsOneWidget);
      expect(find.text('正常'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

OmniTelemetry omni({
  OmniLaunchOptions launchOptions = const OmniLaunchOptions(),
  OmniLiveStatus? live,
  String? liveError,
  List<OmniFrameMetric> frames = const [],
  String? metricsError,
  String? metricsSessionDir,
  bool idleCleared = false,
  OmniSessionObservation? session,
  OmniAssetLayout? assets,
  int? port = 8080,
  Uri? relayUri,
}) => OmniTelemetry(
  launchOptions: launchOptions,
  live: live,
  liveError: liveError,
  frames: frames,
  metricsError: metricsError,
  metricsSessionDir: metricsSessionDir,
  idleCleared: idleCleared,
  session: session,
  assets: assets,
  port: port,
  relayUri: relayUri,
);

RuntimeTelemetry omniRuntime({OmniTelemetry? omni}) => RuntimeTelemetry(
  omni: omni,
  notice: 'Omni 不提供 /slots、/metrics 或 OpenAI 文本端点；不估算吞吐速度。',
);

MonitorTarget _target(RuntimeMonitorSource source) => MonitorTarget(
  id: 'omni',
  name: 'instance omni',
  publicName: 'Omni 实例',
  status: '运行中',
  engineName: 'llama-omni-server',
  source: source,
  run: RuntimeInstance(
    id: 'run-omni',
    artifactId: 'asset-omni',
    status: RuntimeInstanceStatus.ready,
    generation: 1,
    activeRequests: 0,
    acceptingRequests: true,
    hasLiveProcess: true,
    capabilities: {RuntimeCapability.textGeneration},
    inferenceConcurrency: 2,
  ),
);

MonitorReading readingFor(
  RuntimeTelemetry? data, {
  bool stale = false,
  String? error,
}) => MonitorReading(
  MonitorTarget(
    id: 'omni',
    name: 'instance omni',
    publicName: 'Omni 实例',
    status: '运行中',
    engineName: 'llama-omni-server',
  ),
  telemetry: data,
  stale: stale,
  error: error,
  updatedAt: DateTime.utc(2026, 12, 30),
);

Future<void> pumpPanel(
  WidgetTester tester,
  OmniTelemetry data, {
  bool details = true,
  bool stale = false,
  String? error,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: OmniMonitorPanel(
            reading: readingFor(
              omniRuntime(omni: data),
              stale: stale,
              error: error,
            ),
            omni: data,
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  if (details && find.byKey(const Key('omni-live')).evaluate().isEmpty) {
    final tile = find.text('参数与逐帧明细');
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }
}

class _Source implements RuntimeMonitorSource {
  RuntimeTelemetry? response;
  @override
  Future<RuntimeTelemetry> readTelemetry(
    String instanceId, {
    required DecisionCancellation cancellation,
  }) async => response!;
}

class _TestHttpOverrides extends HttpOverrides {}
