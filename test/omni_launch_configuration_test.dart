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
import 'package:ghost_model_deck/ui/instances_page.dart';

import 'fixtures/council_runtime.dart';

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
        expect(ctx.initial, '16384');
        expect(ctx.group, 'context');
        expect(ctx.kind, ParameterKind.integer);

        final slotBank = field('--moe-slot-bank');
        expect(slotBank.initial, '256');
        expect(slotBank.group, 'runtime');
        expect(slotBank.kind, ParameterKind.integer);

        final decodeWindow = field('--moe-decode-window');
        expect(decodeWindow.initial, '48');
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
          ('--omni-use-tts', 'true'),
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
    test('uses OmniDefaults form values, context and concurrency', () {
      final configuration = EngineLaunchConfiguration(
        family: EngineFamily.llamaCppOmni,
      );
      expect(configuration.formValues, OmniDefaults.defaultFormValues());
      expect(configuration.contextLengthFor(), 16384);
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
          '16384',
          '--moe-slot-bank',
          '256',
          '--moe-decode-window',
          '48',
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
