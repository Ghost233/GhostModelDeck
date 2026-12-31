import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/engines/omni_engine.dart';
import 'package:ghost_model_deck/engines/omni_engine_models.dart';
import 'package:ghost_model_deck/gateway/chat_protocol.dart';
import 'package:ghost_model_deck/storage/model_library.dart';

class _FakeChild implements EngineChild {
  _FakeChild(this.pid, {this.environment});
  @override
  final int pid;
  final Map<String, String>? environment;
  final _exit = Completer<int>();
  final stdoutController = StreamController<List<int>>.broadcast();
  final stderrController = StreamController<List<int>>.broadcast();
  final signals = <ProcessSignal>[];

  @override
  Future<int> get exitCode => _exit.future;
  @override
  Stream<List<int>> get stdout => stdoutController.stream;
  @override
  Stream<List<int>> get stderr => stderrController.stream;

  @override
  bool kill(ProcessSignal signal) {
    signals.add(signal);
    if (!_exit.isCompleted) _exit.complete(0);
    unawaited(stdoutController.close());
    unawaited(stderrController.close());
    return true;
  }
}

class _FakeProcessIO implements EnvironmentEngineProcessIO {
  _FakeProcessIO(this.onStart);
  final _FakeChild Function(
    String executable,
    List<String> arguments,
    Map<String, String>? environment,
  ) onStart;

  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    if (executable == '/usr/bin/file') {
      return const EngineCommandResult(0, 'Mach-O 64-bit executable arm64', '');
    }
    return const EngineCommandResult(0, 'comni de250a9', '');
  }

  @override
  Future<EngineChild> start(String executable, List<String> arguments) =>
      startWithEnvironment(executable, arguments);

  @override
  Future<EngineChild> startWithEnvironment(
    String executable,
    List<String> arguments, {
    Map<String, String>? environment,
  }) async => onStart(executable, arguments, environment);
}

class _RecordingProcessIO implements EngineProcessIO {
  _RecordingProcessIO(this.onRun);
  final EngineCommandResult Function(String exe, List<String> args, Duration timeout) onRun;
  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async => onRun(executable, arguments, timeout);
  @override
  Future<EngineChild> start(String executable, List<String> arguments) =>
      throw UnimplementedError();
}

class _FakeRelay implements OmniRelayHandle {
  _FakeRelay({
    required this.upstream,
    required this.options,
    required this.onEvent,
    required this.uri,
  });
  final Uri upstream;
  final OmniLaunchOptions options;
  final void Function(Map<String, Object?> event) onEvent;
  final Uri uri;
  bool started = false;
  bool closed = false;

  @override
  Future<Uri> start() async {
    started = true;
    return uri;
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

class _TestLibrary extends ModelLibrary {
  _TestLibrary(Directory root, List<LibraryArtifact> artifacts)
    : _testArtifacts = artifacts;
  final List<LibraryArtifact> _testArtifacts;

  @override
  LibraryState get state => LibraryState(artifacts: _testArtifacts);
}

Future<({Directory root, File binary, String sha, File model, LibraryArtifact asset})>
_createFixture() async {
  final rawRoot = await Directory.systemTemp.createTemp('gmd-omni-test-');
  final root = Directory(await rawRoot.resolveSymbolicLinks());
  final binDir = await Directory('${root.path}/bin').create();
  final binary = File('${binDir.path}/llama-omni-server');
  await binary.writeAsString('#!/bin/sh\nexit 0\n');
  await Process.run('chmod', ['+x', binary.path]);
  final sha = sha256.convert(await binary.readAsBytes()).toString();

  final modelDir = await Directory('${root.path}/model').create();
  final model = File('${modelDir.path}/omni-main.gguf');
  await model.writeAsString('GGUF');
  for (final name in OmniDefaults.requiredSiblingDirectories) {
    final dir = await Directory('${modelDir.path}/$name').create();
    await File('${dir.path}/asset.gguf').writeAsString('data');
  }
  final asset = LibraryArtifact(
    id: 'omni-asset-1',
    hasLesLayout: true,
    files: [LibraryFile(path: model.path, sizeBytes: 4)],
    format: 'GGUF',
    kind: AssetKind.chat,
    integrity: AssetIntegrity.complete,
    engineCapability: EngineCapability.awaitingVerification,
  );
  return (root: root, binary: binary, sha: sha, model: model, asset: asset);
}

void main() {
  group('OmniLaunchOptions', () {
    test('uses verified defaults and keeps WS config out of CLI args', () {
      final options = OmniLaunchOptions.fromConfiguration(
        EngineLaunchConfiguration(
          family: EngineFamily.llamaCppOmni,
          formValues: OmniDefaults.defaultFormValues(),
        ),
      );
      expect(options.contextSize, 131072);
      expect(options.moeSlotBank, 256);
      expect(options.moeDecodeWindow, 48);
      expect(options.mediaType, 2);
      expect(options.duplexMode, true);
      expect(options.useTts, false);
      expect(options.fcMode, false);
      expect(options.visionBackend, 'metal');
      expect(options.ttsGpuLayers, 100);
      expect(options.token2wavDevice, 'gpu:0');
      expect(options.sessionConfig, isEmpty);

      final args = options.serverArguments(modelPath: '/m.gguf', port: 12345);
      expect(args, [
        '-m',
        '/m.gguf',
        '--host',
        '127.0.0.1',
        '--port',
        '12345',
        '-c',
        '131072',
        '--moe-slot-bank',
        '256',
        '--moe-decode-window',
        '48',
      ]);
      expect(
        () => options.serverArguments(
          modelPath: '/m.gguf',
          port: 12345,
          extraArguments: ['--host', '0.0.0.0'],
        ),
        throwsFormatException,
      );
      expect(
        () => options.serverArguments(
          modelPath: '/m.gguf',
          port: 12345,
          extraArguments: ['--omni-use-tts', 'false'],
        ),
        throwsFormatException,
      );
    });

    test('parses optional sessionConfig aligned with ws_handler.cpp and enforces constraints', () {
      final options = OmniLaunchOptions.fromConfiguration(
        EngineLaunchConfiguration(
          family: EngineFamily.llamaCppOmni,
          formValues: {
            ...OmniDefaults.defaultFormValues(),
            '--omni-ls-decision-mode': 'binary',
            '--omni-speak-threshold': '0.45',
            '--omni-ls-strict-unit': 'true',
            '--omni-ls-log-prob': 'true',
            '--omni-sliding-window-mode': 'kv_surgery',
            '--omni-max-slice-nums': '4',
          },
        ),
      );
      expect(options.sessionConfig, {
        'ls_decision_mode': 'binary',
        'speak_threshold': 0.45,
        'ls_strict_unit': true,
        'ls_log_prob': true,
        'sliding_window_mode': 'kv_surgery',
        'max_slice_nums': 4,
      });
      for (final bad in ['0', '1', '1.5', '-0.1']) {
        expect(
          () => OmniLaunchOptions.fromConfiguration(
            EngineLaunchConfiguration(
              family: EngineFamily.llamaCppOmni,
              formValues: {'--omni-speak-threshold': bad},
            ),
          ),
          throwsFormatException,
        );
      }
      // FC mode only permits kv_surgery or capacity.
      expect(
        () => OmniLaunchOptions.fromConfiguration(
          EngineLaunchConfiguration(
            family: EngineFamily.llamaCppOmni,
            formValues: {
              '--omni-fc-mode': 'true',
              '--omni-sliding-window-mode': 'basic',
            },
          ),
        ),
        throwsFormatException,
      );
      expect(
        () => OmniLaunchOptions.fromConfiguration(
          EngineLaunchConfiguration(
            family: EngineFamily.llamaCppOmni,
            formValues: {'--omni-max-slice-nums': '10'},
          ),
        ),
        throwsFormatException,
      );
    });
  });

  group('OmniAssetLayout', () {
    test('maps media_type 1=audio and 2=omni and rejects empty asset dirs', () async {
      final tmp = await Directory.systemTemp.createTemp('gmd-assets-');
      addTearDown(() => tmp.delete(recursive: true));
      final model = File('${tmp.path}/main.gguf')..writeAsStringSync('GGUF');
      await Directory('${tmp.path}/vision').create();
      await File('${tmp.path}/vision/.DS_Store').writeAsString('junk');
      await File('${tmp.path}/vision/readme.txt').writeAsString('not gguf');
      await File('${tmp.path}/vision/empty.gguf').writeAsBytes(const []);
      final audioDir = await Directory('${tmp.path}/audio').create();
      await File('${audioDir.path}/a.gguf').writeAsString('ok');
      final layout = await OmniAssetLayout.inspect(model.path);
      expect(layout.present['vision'], false);
      expect(layout.present['audio'], true);
      expect(
        layout.missingFor(const OmniLaunchOptions(mediaType: 1, useTts: false)),
        isEmpty,
      );
      expect(
        layout.missingFor(const OmniLaunchOptions(mediaType: 2, useTts: false)),
        ['vision'],
      );
    });
  });

  group('OmniLiveStatus', () {
    test('parses 200 ok, 503 stalled with oldest_stall_ms, and stall_check off', () {
      final ok = OmniLiveStatus.parse(
        jsonEncode({'engine': 'comni', 'status': 'ok', 'sessions': 1, 'stalled': 0}),
        httpStatus: 200,
      );
      expect(ok.isOk, true);
      expect(ok.isStalled, false);
      expect(ok.sessions, 1);

      final stalled = OmniLiveStatus.parse(
        jsonEncode({
          'engine': 'comni',
          'status': 'stalled',
          'sessions': 1,
          'stalled': 1,
          'oldest_stall_ms': 4250.5,
        }),
        httpStatus: 503,
      );
      expect(stalled.isStalled, true);
      expect(stalled.oldestStallMs, 4250.5);

      final off = OmniLiveStatus.parse(
        jsonEncode({
          'engine': 'comni',
          'status': 'ok',
          'stall_check': 'off',
        }),
        httpStatus: 200,
      );
      expect(off.stallCheckOff, true);

      expect(
        () => OmniLiveStatus.parse('{"engine":"other","status":"ok"}', httpStatus: 200),
        throwsFormatException,
      );
    });
  });

  group('OmniMetricsReader', () {
    test('reads complete tail lines, skips partial trailing line, caps frames', () async {
      final tmp = await Directory.systemTemp.createTemp('gmd-metrics-');
      addTearDown(() => tmp.delete(recursive: true));
      final sessionDir = await Directory('${tmp.path}/omni_ws_42/s1').create(recursive: true);
      final csv = File('${sessionDir.path}/metrics.csv');
      await csv.writeAsString(
        '${OmniDefaults.metricsHeader}\n'
        '0,init,12.5,0,12.5,10,0,0\n'
        '1,listen,2.0,3.5,5.5,14,0,0\n'
        '2,listen_forced,1.0,2.0,3.0,18,0,0\n'
        '3,speak,1.2,4.8,6.0,22,8,0\n'
        '4,fc_unit,0.5,5.0,8.0,26,4,2.5\n'
        '5,speak,1.0,2.0',
      );
      const reader = OmniMetricsReader(maxFrames: 3);
      final result = await reader.readLatest(privateTmpDir: tmp, pid: 42);
      expect(result.error, isNull);
      expect(result.sessionDirName, 's1');
      expect(result.frames.map((f) => f.frame).toList(), [2, 3, 4]);
      expect(result.frames.first.kind, OmniFrameKind.listenForced);
      expect(result.frames.last.kind, OmniFrameKind.fcUnit);
      expect(result.frames.last.ttsTokens, 4);
      expect(result.frames.last.queueMs, 2.5);
    });

    test('rejects symlink traversal and handles deleted directory gracefully', () async {
      final tmp = await Directory.systemTemp.createTemp('gmd-metrics-sym-');
      final outside = await Directory.systemTemp.createTemp('gmd-metrics-out-');
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
        if (await outside.exists()) await outside.delete(recursive: true);
      });
      final outsideFile = File('${outside.path}/metrics.csv');
      await outsideFile.writeAsString('${OmniDefaults.metricsHeader}\n0,init,1,1,2,3,0,0\n');
      final wsDir = await Directory('${tmp.path}/omni_ws_99').create(recursive: true);
      await Link('${wsDir.path}/evil').create(outside.path);

      const reader = OmniMetricsReader();
      final result = await reader.readLatest(privateTmpDir: tmp, pid: 99);
      expect(result.frames, isEmpty);
      expect(result.error, isNull);

      final missing = await reader.readLatest(privateTmpDir: tmp, pid: 123456);
      expect(missing.frames, isEmpty);
      expect(missing.error, isNull);
    });
  });

  group('OmniSessionObservation', () {
    test('parses WS activated log, LS decision log, and sanitized relay events', () {
      var obs = OmniSessionObservation.applyLogLine(
        null,
        'WS /backend: session abc-123 activated, mode=full_duplex, fc=1',
      );
      expect(obs?.sessionId, 'abc-123');
      expect(obs?.mode, 'full_duplex');
      expect(obs?.fc, true);

      obs = OmniSessionObservation.applyLogLine(
        obs,
        'WS /backend: LS decision mode=prob fix=0 threshold=0.625 strict_unit=1 log_prob=1',
      );
      expect(obs?.lsMode, 'prob');
      expect(obs?.lsFix, false);
      expect(obs?.lsThreshold, 0.625);
      expect(obs?.lsStrictUnit, true);
      expect(obs?.lsLogProb, true);

      obs = OmniSessionObservation.applyRelayEvent(obs, {
        'type': 'session.init',
        'payload': {'mode': 'turn_based', 'use_tts': false, 'fc_duplex': true},
      });
      expect(obs?.mode, 'turn_based');
      expect(obs?.useTts, false);
      expect(obs?.fcDuplex, true);
      expect(obs?.relayConnected, true);

      obs = OmniSessionObservation.applyRelayEvent(obs, {
        'type': 'frame',
        'metrics': {
          'p_speak': 0.87,
          'ls_decision': 'speak',
          'vision_tokens': 256,
          'vision_slices': 4,
        },
      });
      expect(obs?.pSpeak, 0.87);
      expect(obs?.lsDecision, 'speak');
      expect(obs?.visionTokens, 256);
      expect(obs?.visionSlices, 4);

      obs = OmniSessionObservation.applyRelayEvent(obs, {'type': 'session.closed'});
      expect(obs?.relayConnected, false);
      expect(obs?.isEmpty, true);
    });
  });

  group('OmniEngine lifecycle and telemetry', () {
    test('fails refreshInstallation on tampered binary fingerprint', () async {
      final fx = await _createFixture();
      addTearDown(() => fx.root.delete(recursive: true));
      final engine = OmniEngine(
        library: _TestLibrary(fx.root, [fx.asset]),
        linkedInstallation: LinkedLlamaInstallation(
          path: fx.binary.path,
          version: 'comni de250a9',
          fingerprints: {fx.binary.path: 'deadbeef'},
          familyOverride: EngineFamily.llamaCppOmni,
        ),
        installationId: 'omni-1',
        io: _FakeProcessIO((_, _, _) => _FakeChild(1)),
      );
      addTearDown(engine.shutdown);
      await engine.refreshInstallation();
      expect(engine.state.installation, LlamaInstallationStatus.failed);
    });

    test('fails fast when required sibling asset directory is missing', () async {
      final fx = await _createFixture();
      addTearDown(() => fx.root.delete(recursive: true));
      _FakeChild? child;
      await Directory('${fx.model.parent.path}/vision').delete(recursive: true);
      final engine = OmniEngine(
        library: _TestLibrary(fx.root, [fx.asset]),
        linkedInstallation: LinkedLlamaInstallation(
          path: fx.binary.path,
          version: 'comni de250a9',
          fingerprints: {fx.binary.path: fx.sha},
          familyOverride: EngineFamily.llamaCppOmni,
        ),
        installationId: 'omni-1',
        io: _FakeProcessIO((_, _, _) => child = _FakeChild(77)),
        runtimeRoot: Directory('${fx.root.path}/rt'),
      );
      addTearDown(engine.shutdown);
      await expectLater(
        engine.startWithConfiguration(
          fx.asset.id,
          EngineLaunchConfiguration(family: EngineFamily.llamaCppOmni),
        ),
        throwsA(isA<OmniEngineException>().having((e) => e.message, 'message', contains('vision'))),
      );
      expect(child, isNull);
    });

    test('full loopback start: health -> omni_init -> relay -> /live 503 + metrics.csv -> idle clear -> stop', () async {
      final fx = await _createFixture();
      addTearDown(() => fx.root.delete(recursive: true));
      Map<String, Object?>? initBody;
      String? spawnedTmpDir;
      HttpServer? mockServer;
      _FakeRelay? relay;
      var liveMode = 'active';
      addTearDown(() => mockServer?.close(force: true));

      final engine = OmniEngine(
        library: _TestLibrary(fx.root, [fx.asset]),
        linkedInstallation: LinkedLlamaInstallation(
          path: fx.binary.path,
          version: 'comni de250a9',
          fingerprints: {fx.binary.path: fx.sha},
          familyOverride: EngineFamily.llamaCppOmni,
        ),
        installationId: 'omni-1',
        runtimeRoot: Directory('${fx.root.path}/rt'),
        healthPollInterval: const Duration(milliseconds: 20),
        io: _FakeProcessIO((exe, args, env) {
          final portIdx = args.indexOf('--port') + 1;
          final port = int.parse(args[portIdx]);
          expect(args, containsAllInOrder(['--moe-slot-bank', '256', '--moe-decode-window', '48']));
          expect(args, containsAllInOrder(['--cache-type-k', 'q4_0', '--cache-type-v', 'q4_0', '--flash-attn', 'on']));
          expect(env?['LLAMA_MOE_LOOKAHEAD_PREFETCH'], '1');
          expect(env?['LLAMA_MOE_LOOKAHEAD_PREFETCH_DEPTH'], '8');
          expect(env?['LLAMA_MOE_F_NOCACHE'], '0');
          expect(env?['LLAMA_MOE_IO_THREADS'], '8');
          spawnedTmpDir = env?['TMPDIR'];
          final child = _FakeChild(4242, environment: env);
          unawaited(HttpServer.bind(InternetAddress.loopbackIPv4, port).then((s) {
            mockServer = s;
            s.listen((req) async {
              req.response.headers.contentType = ContentType.json;
              if (req.uri.path == '/health') {
                req.response.write(jsonEncode({'engine': 'comni', 'status': 'ok'}));
              } else if (req.uri.path == '/v1/stream/omni_init') {
                final raw = await utf8.decodeStream(req);
                initBody = jsonDecode(raw) as Map<String, Object?>;
                req.response.write(jsonEncode({'success': true}));
              } else if (req.uri.path == '/live') {
                if (liveMode == 'stalled') {
                  req.response.statusCode = 503;
                  req.response.write(jsonEncode({
                    'engine': 'comni',
                    'status': 'stalled',
                    'sessions': 1,
                    'stalled': 1,
                    'oldest_stall_ms': 3500,
                  }));
                } else if (liveMode == 'error') {
                  req.response.statusCode = 500;
                  req.response.write('boom');
                } else {
                  req.response.write(jsonEncode({
                    'engine': 'comni',
                    'status': 'ok',
                    'sessions': 0,
                    'stalled': 0,
                  }));
                }
              }
              await req.response.close();
            });
          }));
          return child;
        }),
        relayFactory: ({required upstream, required options, required onEvent}) =>
            relay = _FakeRelay(
              upstream: upstream,
              options: options,
              onEvent: onEvent,
              uri: Uri.parse('ws://127.0.0.1:45678/backend'),
            ),
      );
      addTearDown(engine.shutdown);

      final run = await engine.startWithConfiguration(
        fx.asset.id,
        EngineLaunchConfiguration(
          family: EngineFamily.llamaCppOmni,
          formValues: OmniDefaults.defaultFormValues(),
        ),
        launchInstanceId: 'inst-1',
        launchRevision: 1,
      );
      expect(run.status, RuntimeInstanceStatus.ready);
      expect(run.capabilities, isEmpty);
      expect(run.acceptingRequests, false);
      expect(initBody?['media_type'], 2);
      expect(initBody?['duplex_mode'], true);
      expect(initBody?['use_tts'], false);
      expect(initBody?['fc_mode'], false);
      expect(initBody?['vision_backend'], 'metal');
      expect(initBody?['tts_gpu_layers'], 100);
      expect(initBody?['token2wav_device'], 'gpu:0');
      expect(initBody?['output_dir'], isA<String>());
      expect(spawnedTmpDir, isNotNull);
      expect(relay?.started, true);
      expect(engine.relayUriFor('inst-1'), Uri.parse('ws://127.0.0.1:45678/backend'));
      expect(engine.endpointUrlsFor('inst-1').last, contains('ws://127.0.0.1:45678/backend'));

      // Write metrics.csv into private TMPDIR/omni_ws_4242/s1/metrics.csv
      final csvDir = await Directory('$spawnedTmpDir/omni_ws_4242/s1').create(recursive: true);
      await File('${csvDir.path}/metrics.csv').writeAsString(
        '${OmniDefaults.metricsHeader}\n0,listen,2,3,5,10,0,0\n1,fc_unit,1,4,6,14,2,1.5\n',
      );
      // Simulate relay event from OmniRelay
      relay!.onEvent({
        'type': 'session.init',
        'payload': {'mode': 'turn_based', 'use_tts': false, 'fc_duplex': true},
      });

      relay!.onEvent({'type': 'session.created', 'session_id': 's1'});
      // /live 503 stalled + metrics.csv frames
      liveMode = 'stalled';
      final stalled = await engine.readTelemetry(run.id, cancellation: DecisionCancellation());
      expect(stalled.omni?.live?.isStalled, true);
      expect(stalled.omni?.live?.oldestStallMs, 3500);
      expect(stalled.omni?.frames.length, 2);
      expect(stalled.omni?.session?.mode, 'turn_based');
      expect(stalled.omni?.relayUri, Uri.parse('ws://127.0.0.1:45678/backend'));

      // /live HTTP error still preserves independent metrics.csv frames
      liveMode = 'error';
      final liveErr = await engine.readTelemetry(run.id, cancellation: DecisionCancellation());
      expect(liveErr.omni?.live, isNull);
      expect(liveErr.omni?.liveError, contains('500'));
      expect(liveErr.omni?.frames.length, 2);

      // A closed session retains its last numeric snapshot, even after CSV removal.
      relay!.onEvent({'type': 'session.closed'});
      liveMode = 'active';
      final idle = await engine.readTelemetry(run.id, cancellation: DecisionCancellation());
      expect(idle.omni?.live?.isOk, true);
      expect(idle.omni?.frames, hasLength(2));
      expect(idle.omni?.sessionEnded, true);
      relay!.onEvent({'type':'session.init','payload':{'mode':'full_duplex'}});
      liveMode = 'stalled';
      final reconnect = await engine.readTelemetry(
        run.id, cancellation: DecisionCancellation(),
      );
      expect(reconnect.omni!.frames, isEmpty);
      relay!.onEvent({'type': 'session.created', 'session_id': 's2'});
      final active = await engine.readTelemetry(
        run.id, cancellation: DecisionCancellation(),
      );
      expect(active.omni!.frames, isEmpty);
      liveMode = 'active';
      relay!.onEvent({'type':'response.output.delta','kind':'text','response_id':'s2_resp_1','metrics':{'p_speak':0.8}});
      relay!.onEvent({'type':'response.done','response_id':'s2_resp_1','metrics':{'wall_clock_ms':45,'kv_cache_length':83}});
      relay!.onEvent({'type':'session.closed'});
      final saved = await engine.readTelemetry(run.id, cancellation:DecisionCancellation());
      expect(saved.omni!.frames.single.wallMs,45);
      expect(saved.omni!.latestFrame!.nPast,83);
      expect(saved.omni!.session!.pSpeak,0.8);
      expect(saved.omni!.session!.relayConnected,false);
      expect(saved.omni!.sessionEnded,true);

      await engine.stop(run.id);
      expect(relay?.closed, true);
      expect(await Directory(spawnedTmpDir!).exists(), false);
    });

    test('omni_init success=false fails startup even when /live returns 200', () async {
      final fx = await _createFixture();
      addTearDown(() => fx.root.delete(recursive: true));
      HttpServer? mockServer;
      String? spawnedTmpDir;
      addTearDown(() => mockServer?.close(force: true));
      final engine = OmniEngine(
        library: _TestLibrary(fx.root, [fx.asset]),
        linkedInstallation: LinkedLlamaInstallation(
          path: fx.binary.path,
          version: 'comni de250a9',
          fingerprints: {fx.binary.path: fx.sha},
          familyOverride: EngineFamily.llamaCppOmni,
        ),
        installationId: 'omni-1',
        runtimeRoot: Directory('${fx.root.path}/rt'),
        healthPollInterval: const Duration(milliseconds: 20),
        io: _FakeProcessIO((exe, args, env) {
          final port = int.parse(args[args.indexOf('--port') + 1]);
          spawnedTmpDir = env?['TMPDIR'];
          unawaited(HttpServer.bind(InternetAddress.loopbackIPv4, port).then((s) {
            mockServer = s;
            s.listen((req) async {
              req.response.headers.contentType = ContentType.json;
              if (req.uri.path == '/health' || req.uri.path == '/live') {
                req.response.write(jsonEncode({'engine': 'comni', 'status': 'ok', 'sessions': 0, 'stalled': 0}));
              } else if (req.uri.path == '/v1/stream/omni_init') {
                req.response.write(jsonEncode({'success': false, 'error': 'init rejected'}));
              }
              await req.response.close();
            });
          }));
          return _FakeChild(4343, environment: env);
        }),
      );
      addTearDown(engine.shutdown);
      await expectLater(
        engine.startWithConfiguration(
          fx.asset.id,
          EngineLaunchConfiguration(family: EngineFamily.llamaCppOmni),
        ),
        throwsA(isA<OmniEngineException>().having((e) => e.message, 'message', contains('init rejected'))),
      );
      expect(engine.hasLiveInstances, false);
      expect(await Directory(spawnedTmpDir!).exists(), false);
    });

    test('cancellation during long omni_init aborts startup and cleans temp dirs', () async {
      final fx = await _createFixture();
      addTearDown(() => fx.root.delete(recursive: true));
      HttpServer? mockServer;
      String? spawnedTmpDir;
      final initEntered = Completer<void>();
      final cancel = DecisionCancellation();
      addTearDown(() => mockServer?.close(force: true));
      final engine = OmniEngine(
        library: _TestLibrary(fx.root, [fx.asset]),
        linkedInstallation: LinkedLlamaInstallation(
          path: fx.binary.path,
          version: 'comni de250a9',
          fingerprints: {fx.binary.path: fx.sha},
          familyOverride: EngineFamily.llamaCppOmni,
        ),
        installationId: 'omni-1',
        runtimeRoot: Directory('${fx.root.path}/rt'),
        healthPollInterval: const Duration(milliseconds: 20),
        io: _FakeProcessIO((exe, args, env) {
          final port = int.parse(args[args.indexOf('--port') + 1]);
          spawnedTmpDir = env?['TMPDIR'];
          unawaited(HttpServer.bind(InternetAddress.loopbackIPv4, port).then((s) {
            mockServer = s;
            s.listen((req) async {
              if (req.uri.path == '/health') {
                req.response.headers.contentType = ContentType.json;
                req.response.write(jsonEncode({'engine': 'comni', 'status': 'ok'}));
                await req.response.close();
              } else if (req.uri.path == '/v1/stream/omni_init') {
                if (!initEntered.isCompleted) initEntered.complete();
                await Future<void>.delayed(const Duration(seconds: 10));
                try {
                  await req.response.close();
                } catch (_) {}
              }
            });
          }));
          return _FakeChild(4444, environment: env);
        }),
      );
      addTearDown(engine.shutdown);
      final starting = engine.startWithConfiguration(
        fx.asset.id,
        EngineLaunchConfiguration(family: EngineFamily.llamaCppOmni),
        cancellation: cancel,
      );
      await initEntered.future.timeout(const Duration(seconds: 5));
      cancel.cancel();
      await expectLater(starting, throwsA(isA<OmniEngineException>()));
      expect(engine.hasLiveInstances, false);
      expect(await Directory(spawnedTmpDir!).exists(), false);
    });

    test('generateText and streamText reject ordinary OpenAI calls', () async {
      final fx = await _createFixture();
      addTearDown(() => fx.root.delete(recursive: true));
      final engine = OmniEngine(
        library: _TestLibrary(fx.root, [fx.asset]),
        linkedInstallation: LinkedLlamaInstallation(
          path: fx.binary.path,
          version: 'comni de250a9',
          fingerprints: {fx.binary.path: fx.sha},
          familyOverride: EngineFamily.llamaCppOmni,
        ),
        installationId: 'omni-1',
        io: _FakeProcessIO((_, _, _) => _FakeChild(1)),
      );
      addTearDown(engine.shutdown);
      expect(engine.generateText('x', TextRequest(prompt: 'hi')), throwsUnsupportedError);
      expect(engine.streamText('x', TextRequest(prompt: 'hi')), emitsError(isA<UnsupportedError>()));
    });

    test('reuses configuration.command() and monitors effective CLI overrides while locking --host', () async {
      final fx = await _createFixture();
      addTearDown(() => fx.root.delete(recursive: true));
      List<String>? spawnedArgs;
      HttpServer? mockServer;
      addTearDown(() => mockServer?.close(force: true));
      final config = EngineLaunchConfiguration(
        family: EngineFamily.llamaCppOmni,
        formValues: {...OmniDefaults.defaultFormValues(), '--omni-memory-guard': 'true'},
        argumentText: '--host 0.0.0.0 -c 32768 --moe-slot-bank 128 --moe-decode-window 32 --omni-use-tts false',
      );
      final engine = OmniEngine(
        library: _TestLibrary(fx.root, [fx.asset]),
        linkedInstallation: LinkedLlamaInstallation(
          path: fx.binary.path,
          version: 'comni de250a9',
          fingerprints: {fx.binary.path: fx.sha},
          familyOverride: EngineFamily.llamaCppOmni,
        ),
        installationId: 'omni-1',
        runtimeRoot: Directory('${fx.root.path}/rt'),
        healthPollInterval: const Duration(milliseconds: 20),
        relayFactory: ({required upstream, required options, required onEvent}) =>
            _FakeRelay(
              upstream: upstream,
              options: options,
              onEvent: onEvent,
              uri: Uri.parse('ws://127.0.0.1:45679/backend'),
            ),
        io: _FakeProcessIO((exe, args, env) {
          expect(env?['LLAMA_MOE_LOOKAHEAD_PREFETCH'], '0');
          expect(env?['LLAMA_MOE_F_NOCACHE'], '1');
          spawnedArgs = List.of(args);
          final port = int.parse(args[args.indexOf('--port') + 1]);
          unawaited(HttpServer.bind(InternetAddress.loopbackIPv4, port).then((s) {
            mockServer = s;
            s.listen((req) async {
              req.response.headers.contentType = ContentType.json;
              if (req.uri.path == '/health' || req.uri.path == '/live') {
                req.response.write(jsonEncode({'engine': 'comni', 'status': 'ok', 'sessions': 0, 'stalled': 0}));
              } else if (req.uri.path == '/v1/stream/omni_init') {
                req.response.write(jsonEncode({'success': true}));
              }
              await req.response.close();
            });
          }));
          return _FakeChild(4545, environment: env);
        }),
      );
      addTearDown(engine.shutdown);
      final run = await engine.startWithConfiguration(fx.asset.id, config);
      final port = int.parse(spawnedArgs![spawnedArgs!.indexOf('--port') + 1]);
      final expected = config.command(
        executable: fx.binary.path,
        modelPath: fx.model.path,
        port: port,
        recognition: engine.parameterRecognition,
      );
      expect(spawnedArgs, expected.arguments);
      expect(engine.actualCommandFor(run.id)?.arguments, expected.arguments);
      expect(spawnedArgs![spawnedArgs!.indexOf('--host') + 1], '127.0.0.1');
      expect(spawnedArgs!.any((a) => a.startsWith('--omni-')), false);
      expect(run.capacity?.contextPerSlot, 32768);
      final telemetry = await engine.readTelemetry(run.id, cancellation: DecisionCancellation());
      expect(telemetry.omni?.launchOptions.contextSize, 32768);
      expect(telemetry.omni?.launchOptions.moeSlotBank, 128);
      expect(telemetry.omni?.launchOptions.moeDecodeWindow, 32);
    });

    test('inspectLinkedOmni uses 60s timeout and rejects non-zero exit codes', () async {
      final fx = await _createFixture();
      addTearDown(() => fx.root.delete(recursive: true));
      final timeouts = <String, Duration>{};
      final io = _RecordingProcessIO((exe, args, timeout) {
        timeouts[args.join(' ')] = timeout;
        if (exe == '/usr/bin/file') {
          return const EngineCommandResult(0, 'Mach-O 64-bit executable arm64', '');
        }
        return const EngineCommandResult(0, 'comni de250a9', '');
      });
      final ok = await inspectLinkedOmni(fx.binary, io);
      expect(ok.family, EngineFamily.llamaCppOmni);
      expect(ok.fingerprints[fx.binary.path], fx.sha);
      expect(timeouts['--version'], const Duration(seconds: 60));
      expect(timeouts['--help'], const Duration(seconds: 60));

      final badHelpIo = _RecordingProcessIO((exe, args, timeout) {
        if (exe == '/usr/bin/file') {
          return const EngineCommandResult(0, 'Mach-O 64-bit executable arm64', '');
        }
        if (args.contains('--help')) {
          return const EngineCommandResult(2, '', 'bad help');
        }
        return const EngineCommandResult(0, 'comni de250a9', '');
      });
      await expectLater(
        inspectLinkedOmni(fx.binary, badHelpIo),
        throwsA(isA<LlamaEngineException>().having((e) => e.message, 'message', contains('--help'))),
      );
    });
  });
}
