import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/app/app_shell_controller.dart';
import 'package:ghost_model_deck/ui/byte_size_formatter.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_definitions.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/local_model_package.dart';
import 'package:ghost_model_deck/engines/model_launch_draft_controller.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/platform/native_bridge.dart';
import 'package:ghost_model_deck/ui/parameter_value_field.dart';

import 'fixtures/actual_app_environment.dart';
import 'splash_engine_test.dart' show SplashRuntimeFixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('formatByteSize', () {
    test('formats binary, decimal, and TiB units as requested', () {
      expect(formatByteSize(50), '50 B');
      expect(formatByteSize(1536), '1.5 KiB');
      expect(formatByteSize(40 * 1024 * 1024, binaryLabels: false), '40.0 MB');
      expect(
        formatByteSize(
          8 * 1024 * 1024 * 1024,
          gibDecimals: 1,
          includeTib: true,
        ),
        '8.0 GiB',
      );
      expect(
        formatByteSize(
          3 * 1024 * 1024 * 1024 * 1024,
          gibDecimals: 1,
          includeTib: true,
        ),
        '3.0 TiB',
      );
    });
  });

  group('NativeBridge', () {
    const channel = MethodChannel('com.ghost233.ghostmodeldeck/native');
    const bridge = NativeBridge(channel: channel);
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      bridge.clearHandler();
    });

    test('dispatches revealInFinder and pickParameterPath methods', () async {
      final calls = <(String, Object?)>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add((call.method, call.arguments));
        return switch (call.method) {
          'pickParameterFile' => '/tmp/draft.gguf',
          'pickLibraryDirectory' => '/tmp/models',
          _ => null,
        };
      });

      await bridge.revealInFinder('/tmp/log.txt');
      final file = await bridge.pickParameterPath(
        isFile: true,
        extensions: const ['gguf'],
      );
      final dir = await bridge.pickParameterPath(isFile: false);

      expect(file, '/tmp/draft.gguf');
      expect(dir, '/tmp/models');
      expect(calls, hasLength(3));
      expect(calls[0].$1, 'revealInFinder');
      expect(calls[0].$2, equals({'path': '/tmp/log.txt'}));
      expect(calls[1].$1, 'pickParameterFile');
      expect(
        calls[1].$2,
        equals({
          'extensions': ['gguf'],
        }),
      );
      expect(calls[2].$1, 'pickLibraryDirectory');
      expect(calls[2].$2, isNull);
    });

    test(
      'handles prepareToQuit success, failure, and unknown methods',
      () async {
        var failures = <String>[];
        bridge.setPrepareToQuitHandler(() async => failures);

        final okBytes = await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(const MethodCall('prepareToQuit')),
          (_) {},
        );
        expect(channel.codec.decodeEnvelope(okBytes!), isTrue);

        failures = ['a', 'b'];
        final failBytes = await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(const MethodCall('prepareToQuit')),
          (_) {},
        );
        expect(
          () => channel.codec.decodeEnvelope(failBytes!),
          throwsA(
            isA<PlatformException>()
                .having((e) => e.code, 'code', 'shutdown_failed')
                .having((e) => e.message, 'message', 'a; b'),
          ),
        );

        final unknownBytes = await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(const MethodCall('unknownMethod')),
          (_) {},
        );
        expect(unknownBytes, isNull);
      },
    );
  });

  testWidgets('ParameterValueField invokes injected onPickPath callback', (
    tester,
  ) async {
    String? pickedValue;
    var receivedIsFile = false;
    List<String>? receivedExtensions;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ParameterValueField(
            id: 'test-field',
            definition: const EngineParameterDefinition(
              'drafter-path',
              '草稿模型',
              'speculative',
              ParameterKind.file,
            ),
            value: null,
            onChanged: (value) => pickedValue = value as String?,
            onPickPath: ({required isFile, extensions}) async {
              receivedIsFile = isFile;
              receivedExtensions = extensions;
              return '/tmp/drafter.gguf';
            },
          ),
        ),
      ),
    );

    await tester.tap(find.text('选择…'));
    await tester.pump();

    expect(receivedIsFile, isTrue);
    expect(receivedExtensions, const ['gguf']);
    expect(pickedValue, '/tmp/drafter.gguf');
  });

  group('AppShellController', () {
    test('tracks navigation tabs, lazy pages, and clears error on retry', () async {
      final env = await ActualAppEnvironment.create();
      addTearDown(env.close);

      final controller = AppShellController(onExit: (_) {});
      addTearDown(() async {
        await controller.mcp.stop();
        controller.dispose();
      });

      expect(controller.page, AppPage.modelSearch);
      expect(controller.isPageOpened(AppPage.modelSearch), isTrue);
      expect(controller.isPageOpened(AppPage.settings), isFalse);

      controller.navigate(AppPage.settings);
      expect(controller.page, AppPage.settings);
      expect(controller.workspaceTabIndex, 0);
      expect(controller.isPageOpened(AppPage.settings), isTrue);

      controller.selectWorkspace(1);
      expect(controller.workspaceTabIndex, 1);
      expect(controller.page, AppPage.llmPlayground);

      controller.selectCapability(1);
      expect(controller.capabilityTabIndex, 1);
      expect(controller.page, AppPage.jevPlayground);

      controller.navigate(AppPage.benchmark);
      expect(controller.capabilityTabIndex, 1);
      expect(controller.page, AppPage.benchmark);

      final profileMarker = File(
        '${Platform.environment['HOME']}/Library/Application Support/GhostModelDeck/configuration-profile.json',
      );
      await profileMarker.parent.create(recursive: true);
      await profileMarker.writeAsString(jsonEncode({'profile': 'bad'}));

      await controller.loadSettings();
      expect(controller.settingsError, isNotNull);
      expect(controller.libraryPath, isNull);

      await profileMarker.delete();
      await controller.loadSettings();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(controller.settingsError, isNull);
      expect(controller.libraryPath, isNotNull);
    });
  });

  group('ModelLaunchDraftController', () {
    test('preserves initialVariantId check across model switch and keeps legacyDrafter until confirmed', () async {
      final fixture = await SplashRuntimeFixture.create();
      final cpp = LlamaEngine(
        library: fixture.library,
        installationDirectory: fixture.source,
      );
      final catalog = EngineCatalog(
        library: fixture.library,
        officialEngine: cpp,
        useRegistry: ModelUseRegistry(fixture.library),
        registryFile: File('${fixture.root.path}/engines.json'),
        splashIO: fixture.io,
      );
      addTearDown(() async {
        await catalog.shutdown();
        catalog.close();
        cpp.close();
        await fixture.close();
      });

      final manifest = File('${fixture.assembly.path}/model.json');
      final data =
          jsonDecode(await manifest.readAsString()) as Map<String, dynamic>;
      data['sources'] = {
        'draft': {'repo': '/old/drafter/source'},
      };
      await manifest.writeAsString(jsonEncode(data));
      final entry = await catalog.link(fixture.source.path);

      final asset1 = fixture.asset;
      final secondDir = await Directory('${fixture.root.path}/lib2').create();
      final file2 = File('${secondDir.path}/second.gguf');
      await File(asset1.files.first.path).copy(file2.path);
      final scanned = await fixture.library.scanPaths([
        fixture.root.path,
        secondDir.path,
      ]);
      final asset2 = scanned.firstWhere((a) => a.id != asset1.id);
      final variant1 = LocalModelVariant(
        id: asset1.id,
        label: 'GGUF',
        artifacts: [asset1],
      );
      final package1 = localModelPackageFromArtifact(asset1, variant: variant1);

      final controller = ModelLaunchDraftController(
        catalog: catalog,
        initialPackage: package1,
        initialVariant: variant1,
        initialEngineId: entry.id,
        initialConfiguration: EngineLaunchConfiguration(
          family: EngineFamily.splash,
        ),
        initialSplashAssemblyPath: fixture.assembly.path,
        modelChoices: [asset1, asset2],
      );
      addTearDown(controller.dispose);

      controller.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));

      expect(controller.legacyDrafter, isTrue);
      controller.setDrafter(
        const DrafterConfiguration(enabled: true, path: '/still/old'),
      );
      expect(controller.legacyDrafter, isTrue);

      controller.markLegacyDrafterResolved();
      expect(controller.legacyDrafter, isFalse);

      await controller.selectModel(asset2.id);
      expect(controller.variant.id, asset2.id);
      expect(controller.drafter?.path, isNot('/still/old'));
    });
  });
}
