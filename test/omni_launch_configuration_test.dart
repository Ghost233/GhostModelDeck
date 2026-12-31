import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_definitions.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/engines/omni_engine.dart';
import 'package:ghost_model_deck/engines/omni_engine_models.dart';
import 'package:ghost_model_deck/engines/omni_memory_guard.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/ui/instances_page.dart';

import 'fixtures/council_runtime.dart';
import 'fixtures/decision_gguf.dart';

class _NetworkBoundary extends HttpOverrides {}

class _FakeOmniEngine extends OmniEngine {
  _FakeOmniEngine({
    required super.library,
    required super.linkedInstallation,
    required super.installationId,
    required this.runs,
    required this.relay,
  });

  final List<RuntimeInstance> runs;
  final Uri relay;

  @override
  List<RuntimeInstance> get runtimeInstances => runs;

  @override
  int? portFor(String launchInstanceId) {
    final live = runs
        .where(
          (run) =>
              run.launchInstanceId == launchInstanceId && run.hasLiveProcess,
        )
        .firstOrNull;
    return live == null ? null : 18080;
  }

  @override
  Uri? relayUriFor(String launchInstanceId) {
    final live = runs
        .where(
          (run) =>
              run.launchInstanceId == launchInstanceId && run.hasLiveProcess,
        )
        .firstOrNull;
    return live == null ? null : relay;
  }
}

void main() {
  group('Omni parameter definitions', () {
    test(
      'cover launch flags, init defaults and optional WS session fields',
      () {
        final definitions = EngineParameterDefinitions.known(
          EngineFamily.llamaCppOmni,
        );
        EngineParameterDefinition field(String name) =>
            definitions.singleWhere((definition) => definition.name == name);

        final ctx = field('--ctx-size');
        expect(ctx.initial, '131072');
        expect(ctx.group, 'context');
        expect(ctx.kind, ParameterKind.integer);

        final slotBank = field('--moe-slot-bank');
        expect(slotBank.initial, '256');
        expect(slotBank.group, 'runtime');
        expect(slotBank.kind, ParameterKind.integer);

        final decodeWindow = field('--moe-decode-window');
        expect(decodeWindow.initial, '48');
        expect(field('--omni-memory-guard').initial, 'false');
        expect(decodeWindow.group, 'runtime');
        expect(decodeWindow.kind, ParameterKind.integer);

        final mediaType = field('--omni-media-type');
        expect(mediaType.initial, '2');
        expect(mediaType.choices, ['0', '1', '2']);
        expect(mediaType.group, 'omni');
        expect(mediaType.kind, ParameterKind.choice);
        expect(mediaType.help, contains('omni_init'));
        expect(mediaType.help, contains('2=全模态'));

        for (final (name, initial) in [
          ('--omni-duplex-mode', 'true'),
          ('--omni-use-tts', 'false'),
          ('--omni-fc-mode', 'false'),
        ]) {
          final flag = field(name);
          expect(flag.initial, initial);
          expect(flag.group, 'omni');
          expect(flag.kind, ParameterKind.flag);
          expect(flag.help, contains('session.init'));
        }
        expect(field('--omni-use-tts').help, contains('仅控制'));
        expect(field('--omni-vision-backend').initial, 'metal');
        expect(field('--omni-vision-backend').kind, ParameterKind.text);
        expect(field('--omni-tts-gpu-layers').initial, '100');
        expect(field('--omni-tts-gpu-layers').kind, ParameterKind.integer);
        expect(field('--omni-token2wav-device').initial, 'gpu:0');
        expect(field('--omni-token2wav-device').kind, ParameterKind.text);

        for (final name in ['--model', '--host', '--port']) {
          expect(field(name).managed, isTrue);
        }

        for (final name in [
          '--omni-ls-decision-mode',
          '--omni-speak-threshold',
          '--omni-ls-strict-unit',
          '--omni-ls-log-prob',
          '--omni-sliding-window-mode',
          '--omni-max-slice-nums',
        ]) {
          final optional = field(name);
          expect(optional.initial, isEmpty);
          expect(optional.group, 'omni');
          expect(optional.advanced, isTrue);
          expect(optional.help, contains('不进入 CLI'));
        }
        expect(field('--omni-ls-decision-mode').choices, ['legacy', 'binary']);
        expect(field('--omni-speak-threshold').kind, ParameterKind.decimal);
        expect(field('--omni-ls-strict-unit').choices, ['true', 'false']);
        expect(field('--omni-ls-log-prob').choices, ['true', 'false']);
        expect(field('--omni-sliding-window-mode').choices, [
          'capacity',
          'off',
          'basic',
          'kv_surgery',
          'context',
        ]);
        expect(field('--omni-max-slice-nums').kind, ParameterKind.integer);
      },
    );

    test('recognition exposes omni aliases and consumes help safely', () {
      final built = EngineParameterRecognition.builtIn(
        family: EngineFamily.llamaCppOmni,
      );
      expect(built.canonicalName('-c'), '--ctx-size');
      expect(built.canonicalName('-m'), '--model');
      expect(built.recognizes('--omni-media-type'), isTrue);
      expect(
        built.descriptionFor('--omni-speak-threshold')!.description,
        contains('session.init'),
      );

      final help = [
        '  -c, --ctx-size N          context size',
        '  --moe-slot-bank N         MoE slot bank',
        '  --moe-decode-window N     MoE decode window',
        '  -ctk, --cache-type-k N          runtime setting',
        '  -ctv, --cache-type-v N          runtime setting',
        '  -fa, --flash-attn N          runtime setting',
        '  -ngl, --gpu-layers N          runtime setting',
        '  -b, --batch-size N          runtime setting',
        '  -ub, --ubatch-size N          runtime setting',
        '  -t, --threads N          runtime setting',
        '  -s, --seed N          runtime setting',
        '  -m, --model FNAME         model path',
        '  --host HOST               listen host',
        '  --port PORT               listen port',
      ].join('\n');
      final observed = EngineParameterRecognition.fromHelp(
        help,
        family: EngineFamily.llamaCppOmni,
        version: 'test',
      );
      expect(observed.status, EngineHelpStatus.available);
      expect(observed.canonicalName('-c'), '--ctx-size');
      expect(observed.canonicalName('-m'), '--model');
      expect(observed.recognizes('--ctx-size'), isTrue);
      expect(observed.notices.join(' '), isNot(contains('--omni-')));
    });
  });

  group('Omni launch configuration', () {
    test(
      'memory guard stops early on either measurement or missing telemetry',
      () {
        expect(OmniMemoryGuard.check(3999999999, 1), isNull);
        expect(OmniMemoryGuard.check(4000000000, 1), isNotNull);
        expect(OmniMemoryGuard.check(1, 4000000000), isNotNull);
        expect(OmniMemoryGuard.check(null, null), isNotNull);
        if (Platform.isMacOS) {
          final guard = OmniMemoryGuard(pid, (reason) => fail(reason));
          guard.start();
          expect(guard.peakRss, greaterThan(0));
          expect(guard.peakFootprint, greaterThan(0));
          guard.close();
          guard.close();
          final gone = OmniMemoryGuard(2147483647, (reason) => fail(reason));
          gone.start();
          gone.close();
        }
      },
    );
    test(
      'preview selects LES by metadata independently of the GGUF filename',
      () async {
        final tmp = await Directory.systemTemp.createTemp('gmd-les-');
        addTearDown(() => tmp.delete(recursive: true));
        final lib = ModelLibrary();
        addTearDown(lib.close);
        await writeDecisionKev(
          Directory('${tmp.path}/packed'),
          ordinaryChat: true,
          les: true,
        );
        final plain = await writeDecisionKev(
          Directory('${tmp.path}/plain'),
          ordinaryChat: true,
        );
        await plain.rename('${plain.parent.path}/LCO-plain.gguf');
        final assets = await lib.scanPath(tmp.path);
        expect(assets, hasLength(2));
        final engine = OmniEngine(
          library: lib,
          installationId: 'same',
          linkedInstallation: LinkedLlamaInstallation(
            path: '/bin/llama-omni-server',
            version: 'test',
            fingerprints: {},
            familyOverride: EngineFamily.llamaCppOmni,
          ),
        );
        addTearDown(engine.shutdown);
        for (final a in assets) {
          final packed = a.files.first.path.contains('/packed/');
          expect(a.hasLesLayout, packed);
          final args = engine.previewLaunch(a.id).arguments;
          expect(args.contains('--moe-slot-bank'), packed);
          expect(args.contains('--moe-decode-window'), packed);
        }
      },
    );
    test('one Omni binary supports independent LES, duplex, vision and TTS settings', () {
      for (final mode in ['auto', 'les', 'mmap']) {
        for (final packed in [false, true]) {
          for (final duplex in [false, true]) {
            final config = EngineLaunchConfiguration(
              family: EngineFamily.llamaCppOmni,
              formValues: {
                ...OmniDefaults.defaultFormValues(),
                '--omni-weight-loading': mode,
                '--omni-duplex-mode': '$duplex',
              },
            );
            if (mode == 'les' && !packed) {
              expect(
                () => config.command(
                  executable: 'llama-omni-server',
                  modelPath: '/renamed.gguf',
                  hasLesLayout: packed,
                ),
                throwsFormatException,
              );
              continue;
            }
            final cmd = config.command(
              executable: 'llama-omni-server',
              modelPath: '/renamed.gguf',
              hasLesLayout: packed,
            );
            final options = OmniLaunchOptions.fromConfiguration(
              config,
              hasLesLayout: packed,
            );
            final stream = mode == 'les' || mode == 'auto' && packed;
            expect(cmd.arguments.contains('--moe-slot-bank'), stream);
            expect(cmd.arguments.contains('--moe-decode-window'), stream);
            expect(
              cmd.arguments.where((a) => a.startsWith('--omni-')),
              isEmpty,
            );
            expect(options.moeSlotBank, stream ? 256 : 0);
            expect(options.moeDecodeWindow, stream ? 48 : 0);
            final init = options.toInitPayload(outputDirectory: '/tmp');
            expect(init['duplex_mode'], duplex);
            expect(init['use_tts'], false);
            expect(init['media_type'], 2);
          }
        }
      }
    });
    test(
      'saved TTS stays enabled and mapped loading rejects streaming overrides',
      () {
        final config = EngineLaunchConfiguration(
          family: EngineFamily.llamaCppOmni,
          formValues: const {
            '--omni-use-tts': 'true',
            '--omni-weight-loading': 'mmap',
          },
          argumentText: '--moe-slot-bank 128',
        );
        expect(OmniLaunchOptions.fromConfiguration(config).useTts, isTrue);
        expect(
          () => config.command(
            executable: 'llama-omni-server',
            modelPath: '/m.gguf',
          ),
          throwsFormatException,
        );
      },
    );
    test('saved Omni configuration retains its own cache and window', () {
      final command = EngineLaunchConfiguration(
        family: EngineFamily.llamaCppOmni,
        formValues: const {
          '--ctx-size': '8192',
          '--moe-decode-window': '8',
          '--omni-memory-guard': 'true',
        },
      ).command(executable: 'omni', modelPath: '/m.gguf', hasLesLayout: true);
      expect(
        command.arguments,
        containsAllInOrder(['--ctx-size', '8192', '--moe-decode-window', '8']),
      );
      expect(command.arguments, isNot(contains('--cache-type-v')));
      expect(command.arguments, isNot(contains('--omni-memory-guard')));
    });
    test('uses OmniDefaults form values, context and concurrency', () {
      final configuration = EngineLaunchConfiguration(
        family: EngineFamily.llamaCppOmni,
      );
      expect(configuration.formValues, OmniDefaults.defaultFormValues());
      expect(configuration.contextLengthFor(), 131072);
      expect(configuration.inferenceConcurrency, 1);

      final shortFlag = EngineLaunchConfiguration(
        family: EngineFamily.llamaCppOmni,
        formValues: const {},
        argumentText: '-c 8192',
      );
      expect(shortFlag.contextLengthFor(), 8192);

      final explicit = EngineLaunchConfiguration(
        family: EngineFamily.llamaCppOmni,
        formValues: {
          ...OmniDefaults.defaultFormValues(),
          '--ctx-size': '32768',
        },
      );
      expect(explicit.contextLengthFor(), 32768);
      expect(
        EngineLaunchConfiguration(family: EngineFamily.omlx)
            .inferenceConcurrency,
        isNull,
      );
    });

    test(
      'command preview keeps omni_init fields out of CLI and locks host',
      () {
        final configuration = EngineLaunchConfiguration(
          family: EngineFamily.llamaCppOmni,
          formValues: {
            ...OmniDefaults.defaultFormValues(),
            '--omni-media-type': '1',
            '--omni-duplex-mode': 'false',
            '--omni-use-tts': 'false',
            '--omni-fc-mode': 'true',
            '--omni-vision-backend': 'cpu',
            '--omni-tts-gpu-layers': '20',
            '--omni-token2wav-device': 'cpu',
            '--omni-ls-decision-mode': 'binary',
            '--omni-speak-threshold': '0.45',
            '--omni-ls-strict-unit': 'true',
            '--omni-ls-log-prob': 'true',
            '--omni-sliding-window-mode': 'kv_surgery',
            '--omni-max-slice-nums': '4',
            '--host': '0.0.0.0',
            '--model': '/models/override.gguf',
          },
          argumentText: '--omni-media-type 0 --host 0.0.0.0 --threads 8',
        );
        final command = configuration.command(
          executable: 'llama-omni-server',
          modelPath: '/models/omni.gguf',
          port: 18080,
        );
        expect(command.arguments, [
          '-m',
          '/models/omni.gguf',
          '--host',
          '127.0.0.1',
          '--port',
          '18080',
          '--ctx-size',
          '131072',
          '--moe-slot-bank',
          '256',
          '--moe-decode-window',
          '48',
          '--cache-type-k',
          'q4_0',
          '--cache-type-v',
          'q4_0',
          '--flash-attn',
          'on',
          '--gpu-layers',
          '99',
          '--batch-size',
          '2048',
          '--ubatch-size',
          '512',
          '--seed',
          '123',
          '--threads',
          '8',
        ]);
        expect(
          command.arguments.where((argument) => argument.startsWith('--omni-')),
          isEmpty,
        );
        expect(command.argumentPreview, isNot(contains('--omni-')));
        expect(command.argumentPreview, isNot(contains('0.0.0.0')));
        expect(command.argumentPreview, contains('--host 127.0.0.1'));
        expect(command.notices.join(' '), contains('--host 由软件管理'));
        expect(command.notices.join(' '), contains('不进入 CLI 参数'));

        final provisional =
            EngineLaunchConfiguration(family: EngineFamily.llamaCppOmni)
                .command(
                  executable: 'llama-omni-server',
                  modelPath: '/models/omni.gguf',
                );
        expect(
          provisional.arguments,
          containsAllInOrder([
            '-m',
            '/models/omni.gguf',
            '--host',
            '127.0.0.1',
            '--port',
            '<启动时分配的端口>',
          ]),
        );
        expect(provisional.provisional, isTrue);
      },
    );
  });

  testWidgets(
    'instances page shows native Omni endpoints, relay address and stop control',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final verified = await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(() async {
          final runtime = await CouncilRuntime.create(modelCount: 1);
          final asset = runtime.library.state.artifacts.single;
          final storeFile = File('${runtime.root.path}/omni-instances.json');
          final configuration = EngineLaunchConfiguration(
            family: EngineFamily.llamaCppOmni,
          );
          Map<String, Object?> instance(
            String id,
            String name,
            String publicName,
          ) => {
            'id': id,
            'name': name,
            'public_name': publicName,
            'artifact_id': asset.id,
            'engine_id': EngineCatalog.officialId,
            'configuration': configuration.toJson(),
            'revision': 1,
            'splash_assembly': null,
            'jev_request_timeout_seconds': 60,
          };
          await storeFile.writeAsString(
            jsonEncode({
              'schema': 1,
              'instances': [
                instance('omni-idle', 'Omni 空闲', 'omni-idle'),
                instance('omni-live', 'Omni 运行', 'omni-live'),
              ],
            }),
          );
          final store = LaunchInstances(
            catalog: runtime.catalog,
            file: storeFile,
          );
          final fake = _FakeOmniEngine(
            installationId: 'test-omni',
            library: runtime.library,
            linkedInstallation: LinkedLlamaInstallation(
              path: '/tmp/llama-omni-server',
              version: 'test',
              fingerprints: const {},
            ),
            runs: [
              RuntimeInstance(
                id: 'omni-run-live',
                artifactId: asset.id,
                status: RuntimeInstanceStatus.initializing,
                generation: 1,
                activeRequests: 0,
                acceptingRequests: false,
                hasLiveProcess: true,
                capabilities: const <RuntimeCapability>{},
                launchInstanceId: 'omni-live',
                inferenceConcurrency: 1,
              ),
            ],
            relay: Uri.parse('ws://127.0.0.1:19090/backend'),
          );
          try {
            await store.load();
            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(
                  body: InstancesPage(instances: store, runtimes: [fake]),
                ),
              ),
            );
            await tester.pumpAndSettle();

            expect(
              find.byKey(const Key('omni-endpoints-panel')),
              findsOneWidget,
            );
            String endpointText(String id, int index) => tester
                .widget<SelectableText>(
                  find.byKey(ValueKey('omni-endpoint:$id:$index')),
                )
                .data!;

            for (
              var index = 0;
              index < OmniDefaults.nativeEndpoints.length;
              index++
            ) {
              expect(
                endpointText('omni-idle', index),
                OmniDefaults.nativeEndpoints[index],
              );
            }
            expect(
              endpointText('omni-live', 0),
              'GET http://127.0.0.1:18080/health',
            );
            expect(
              endpointText('omni-live', 1),
              'GET http://127.0.0.1:18080/live',
            );
            expect(
              endpointText('omni-live', 2),
              'POST http://127.0.0.1:18080/v1/stream/omni_init',
            );
            expect(
              endpointText('omni-live', 3),
              'WS ws://127.0.0.1:19090/backend（转发）',
            );
            for (final id in ['omni-idle', 'omni-live']) {
              expect(
                tester
                    .widget<Text>(find.byKey(ValueKey('omni-unsupported:$id')))
                    .data,
                '不支持普通 OpenAI 端点（/v1/chat/completions、/v1/models、/slots、/metrics、/props）',
              );
            }
            expect(find.text('初始化中'), findsOneWidget);
            expect(find.widgetWithText(TextButton, '停止'), findsOneWidget);
            expect(tester.takeException(), isNull);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            fake.close();
            await store.close();
            await runtime.close();
          }
          return true;
        }, _NetworkBoundary()),
      );
      expect(verified, isTrue);
    },
  );
}
