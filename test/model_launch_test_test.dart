import 'dart:io';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/generation_configuration.dart';
import 'package:ghost_model_deck/engines/generation_seed.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/engines/model_launch_test.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/engines/splash_engine.dart';
import 'package:ghost_model_deck/gateway/public_gateway.dart';

import 'splash_engine_test.dart' show SplashRuntimeFixture;
import 'fixtures/llm_test_runtime.dart' show LlmTestRuntime;

void main() {
  test('public Splash launch test preserves exact integer seed and explicit short-test overrides', () async {
    final fixture = await SplashRuntimeFixture.create();
    addTearDown(fixture.close);
    final cpp = LlamaEngine(
      library: fixture.library,
      installationDirectory: Directory('${fixture.root.path}/cpp'),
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
    });
    final registration = await catalog.link(fixture.source.path);
    await catalog.bindSplashModel(
      registration.id,
      fixture.asset.id,
      fixture.assembly,
    );
    final before = await catalog.registryFile.readAsBytes();
    final runtime = catalog.runtimeFor(registration.id) as SplashEngine;
    for (final seed in [
      '-1',
      '0',
      '9007199254740991',
      '9007199254740992',
      '9007199254740993',
      '9223372036854775807',
      '9223372036854775808',
      '18446744073709551615',
    ]) {
      final result = await testModelLaunch(
        catalog: catalog,
        engineId: registration.id,
        artifact: fixture.asset,
        configuration: EngineLaunchConfiguration(
          family: EngineFamily.splash,
          generation: GenerationConfiguration({
            'seed': parseGenerationSeed(seed),
            'max_tokens': null,
            'temperature': 0,
            'chat_template_kwargs': {
              'enable_thinking': true,
              'preserve_thinking': true,
            },
          }),
        ),
        cancellation: DecisionCancellation(),
      );
      expect(result, contains('HTTP 200'), reason: seed);
      final raw = fixture.io.rawChatBodies.last;
      expect(
        RegExp('"seed"\\s*:\\s*${RegExp.escape(seed)}(?=[,}])').hasMatch(raw),
        isTrue,
        reason: '$seed: $raw',
      );
      expect(
        fixture.io.chatBodies.last['max_tokens'],
        32,
        reason:
            'The connection test deliberately overrides the configured limit.',
      );
      expect(fixture.io.chatBodies.last['temperature'], 0);
      expect(fixture.io.chatBodies.last['stream'], false);
      expect(
        fixture.io.chatBodies.last['chat_template_kwargs'],
        {'enable_thinking': false, 'preserve_thinking': true},
        reason: 'The probe disables thinking while retaining other template options.',
      );
      expect(
        runtime.runtimeInstances.every((instance) => !instance.hasLiveProcess),
        isTrue,
      );
    }

    fixture.io.emptyText = true;
    await expectLater(
      testModelLaunch(
        catalog: catalog,
        engineId: registration.id,
        artifact: fixture.asset,
        configuration: EngineLaunchConfiguration(family: EngineFamily.splash),
        cancellation: DecisionCancellation(),
      ),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'empty upstream response',
          contains('上游引擎未返回非空正文'),
        ),
      ),
    );
    expect(
      runtime.runtimeInstances.every((instance) => !instance.hasLiveProcess),
      isTrue,
    );
    expect(await catalog.registryFile.readAsBytes(), before);
  });

  test('public llama launch test uses legal uint32 seeds and rejects larger generation seeds', () async {
    final fixture = await LlmTestRuntime.create();
    addTearDown(fixture.close);
    for (final seed in ['-1', '0', '4294967295']) {
      final result = await testModelLaunch(
        catalog: fixture.catalog,
        engineId: EngineCatalog.officialId,
        artifact: fixture.asset,
        configuration: EngineLaunchConfiguration(
          generation: GenerationConfiguration({
            'seed': parseGenerationSeed(seed),
            'max_tokens': 999,
          }),
        ),
        cancellation: DecisionCancellation(),
      );
      expect(result, contains('HTTP 200'));
      expect(fixture.io.bodies.last['seed'], int.parse(seed));
      expect(fixture.io.bodies.last['max_tokens'], 32);
      expect(
        fixture.io.bodies.last.containsKey('chat_template_kwargs'),
        isFalse,
        reason: 'llama.cpp does not take chat_template_kwargs.',
      );
    }
    for (final seed in [
      '4294967296',
      '9007199254740991',
      '9007199254740992',
      '9007199254740993',
      '9223372036854775807',
      '9223372036854775808',
      '18446744073709551615',
    ]) {
      final sent = fixture.io.bodies.length;
      await expectLater(
        testModelLaunch(
          catalog: fixture.catalog,
          engineId: EngineCatalog.officialId,
          artifact: fixture.asset,
          configuration: EngineLaunchConfiguration(
            generation: GenerationConfiguration({
              'seed': parseGenerationSeed(seed),
            }),
          ),
          cancellation: DecisionCancellation(),
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'public rejection',
            contains('HTTP 400'),
          ),
        ),
      );
      expect(fixture.io.bodies.length, sent, reason: seed);
    }
    expect(
      fixture.engine.runtimeInstances
          .where((instance) => instance.temporaryTest)
          .every((instance) => !instance.hasLiveProcess),
      isTrue,
    );
  });

  test('master off cancels a running draft HTTP test, stops all owned instances and preserves saved configuration', () async {
    final fixture = await SplashRuntimeFixture.create();
    addTearDown(fixture.close);
    final cpp = LlamaEngine(
      library: fixture.library,
      installationDirectory: Directory('${fixture.root.path}/cpp'),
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
    });
    final registration = await catalog.link(fixture.source.path);
    await catalog.bindSplashModel(
      registration.id,
      fixture.asset.id,
      fixture.assembly,
    );
    final saved = EngineLaunchConfiguration(
      family: EngineFamily.splash,
      formValues: {'--max-context': '1024'},
    );
    await catalog.saveLaunchDefaults(registration.id, saved);
    final runtime = catalog.runtimeFor(registration.id) as SplashEngine;
    final peer = await runtime.startRuntime(fixture.asset.id);
    final before = await catalog.registryFile.readAsBytes();
    fixture.io.holdChatResponses = true;
    final token = DecisionCancellation();
    final pending = testModelLaunch(
      catalog: catalog,
      engineId: registration.id,
      artifact: fixture.asset,
      configuration: EngineLaunchConfiguration(
        family: EngineFamily.splash,
        formValues: {'--max-context': '2048'},
      ),
      cancellation: token,
    ).then<Object>((result) => result, onError: (Object error) => error);
    try {
      await fixture.io.holdReached.future.timeout(const Duration(seconds: 5));
      expect(
        runtime.runtimeInstances.where(
          (run) =>
              run.temporaryTest &&
              run.hasLiveProcess &&
              run.activeRequests == 1,
        ),
        hasLength(1),
      );
      await catalog
          .setRuntimeEnabled(false)
          .timeout(const Duration(seconds: 5));
      final result = await pending.timeout(const Duration(seconds: 5));
      expect(
        result,
        isA<StateError>().having(
          (error) => error.message,
          'HTTP cancellation',
          contains('HTTP 499'),
        ),
      );
      expect(
        token.isCancelled,
        isFalse,
        reason: 'Cancellation must come from the master switch, not the draft button token',
      );
      expect(
        runtime.runtimeInstances.every(
          (run) => !run.hasLiveProcess && run.activeRequests == 0,
        ),
        isTrue,
      );
      expect(
        runtime.runtimeInstances.singleWhere((run) => run.id == peer.id).status,
        RuntimeInstanceStatus.stopped,
      );
      expect(await catalog.registryFile.readAsBytes(), before);
      expect(await File(fixture.asset.files.first.path).exists(), isTrue);
    } finally {
      if (!fixture.io.releaseHeld.isCompleted) {
        fixture.io.releaseHeld.complete();
      }
    }
  });

  test(
    'unsaved launch uses public HTTP and preserves peer and saved parameters',
    () async {
      final fixture = await SplashRuntimeFixture.create();
      addTearDown(fixture.close);
      final cpp = LlamaEngine(
        library: fixture.library,
        installationDirectory: Directory('${fixture.root.path}/cpp'),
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
      });
      final registration = await catalog.link(fixture.source.path);
      await catalog.bindSplashModel(
        registration.id,
        fixture.asset.id,
        fixture.assembly,
      );
      final saved = EngineLaunchConfiguration(
        family: EngineFamily.splash,
        formValues: {'--max-context': '1024'},
        argumentText: '--disable-ane',
      );
      await catalog.saveModelLaunchOverrides(
        registration.id,
        fixture.asset.id,
        saved,
      );
      final before = await catalog.registryFile.readAsBytes();
      final runtime = catalog.runtimeFor(registration.id) as SplashEngine;
      final peer = await runtime.startRuntime(fixture.asset.id);
      expect(
        fixture.io.httpPaths.where((p) => p == '/v1/chat/completions'),
        isEmpty,
      );
      final routes = PublicModelRoutes(
        library: fixture.library,
        runtimes: [runtime],
      );
      await routes.enable(fixture.asset.id);
      addTearDown(routes.close);
      var observedTemporary = false;
      List<String>? temporaryArguments;
      final observation = catalog.changes.listen((_) {
        for (final v in runtime.runtimeInstances) {
          if (v.temporaryTest && v.status == RuntimeInstanceStatus.ready) {
            observedTemporary = true;
            temporaryArguments = runtime.actualCommandFor(v.id)?.arguments;
            expect(
              routes.resolve(routes.publicIdFor(fixture.asset.id)).instance.id,
              peer.id,
            );
          }
        }
      });
      addTearDown(observation.cancel);
      final result = await testModelLaunch(
        catalog: catalog,
        engineId: registration.id,
        artifact: fixture.asset,
        configuration: EngineLaunchConfiguration(
          family: EngineFamily.splash,
          formValues: {'--max-context': '2048'},
          argumentText: '--disable-ane',
        ),
        cancellation: DecisionCancellation(),
      );
      expect(result, contains('HTTP 200'));
      expect(observedTemporary, isTrue);
      expect(await catalog.registryFile.readAsBytes(), before);
      expect(
        runtime.runtimeInstances.singleWhere((v) => v.id == peer.id).status,
        RuntimeInstanceStatus.ready,
      );
      expect(
        runtime.runtimeInstances
            .where((v) => v.id != peer.id)
            .every((v) => !v.hasLiveProcess),
        isTrue,
      );
      expect(temporaryArguments, containsAllInOrder(['--max-context', '2048']));
      expect(
        fixture.io.httpPaths.where((p) => p == '/v1/chat/completions').length,
        1,
      );
      // Cancellation during real cold startup must leave the peer intact.
      fixture.io.identityEntered = Completer<void>();
      fixture.io.identityRelease = Completer<void>();
      final token = DecisionCancellation();
      final pending = testModelLaunch(
        catalog: catalog,
        engineId: registration.id,
        artifact: fixture.asset,
        configuration: saved,
        cancellation: token,
        splashAssembly: fixture.assembly,
      );
      final rejected = expectLater(
        pending,
        throwsA(isA<SplashEngineException>()),
      );
      await fixture.io.identityEntered!.future;
      token.cancel();
      fixture.io.identityRelease!.complete();
      await rejected;
      expect(await catalog.registryFile.readAsBytes(), before);
      expect(
        runtime.runtimeInstances
            .where((v) => v.id != peer.id)
            .every((v) => !v.hasLiveProcess),
        isTrue,
      );
      expect(
        routes.resolve(routes.publicIdFor(fixture.asset.id)).instance.id,
        peer.id,
      );
      final cancelled = DecisionCancellation()..cancel();
      final starts = fixture.io.starts;
      await expectLater(
        testModelLaunch(
          catalog: catalog,
          engineId: registration.id,
          artifact: fixture.asset,
          configuration: saved,
          cancellation: cancelled,
        ),
        throwsA(isA<StateError>()),
      );
      expect(fixture.io.starts, starts);
      expect(
        runtime.runtimeInstances
            .singleWhere((v) => v.id == peer.id)
            .hasLiveProcess,
        isTrue,
      );
    },
  );

  test('Splash decision model routes testModelLaunch to /v1/systemone and stops temporary instance', () async {
    final fixture = await SplashRuntimeFixture.create(
      ordinaryChat: false,
      supportsSystemone: true,
    );
    addTearDown(fixture.close);
    final cpp = LlamaEngine(
      library: fixture.library,
      installationDirectory: Directory('${fixture.root.path}/cpp'),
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
    });
    final registration = await catalog.link(fixture.source.path);
    await catalog.bindSplashModel(
      registration.id,
      fixture.asset.id,
      fixture.assembly,
    );
    final runtime = catalog.runtimeFor(registration.id) as SplashEngine;
    final result = await testModelLaunch(
      catalog: catalog,
      engineId: registration.id,
      artifact: fixture.asset,
      configuration: EngineLaunchConfiguration(family: EngineFamily.splash),
      cancellation: DecisionCancellation(),
    );
    expect(result, contains('HTTP 200'));
    expect(fixture.io.httpPaths, contains('/v1/systemone'));
    expect(
      runtime.runtimeInstances.every((instance) => !instance.hasLiveProcess),
      isTrue,
    );
  });

  test('text probe strips conflicting generation keys and disables thinking on llama.cpp', () async {
    final llama = await LlmTestRuntime.create();
    addTearDown(llama.close);
    final llamaResult = await testModelLaunch(
      catalog: llama.catalog,
      engineId: EngineCatalog.officialId,
      artifact: llama.asset,
      configuration: EngineLaunchConfiguration(
        generation: GenerationConfiguration({
          'response_format': {'type': 'json_object'},
          'stop': ['END'],
          'reasoning_effort': 'high',
          'reasoning_budget_tokens': 256,
          'repeat_penalty': 1.2,
        }),
      ),
      cancellation: DecisionCancellation(),
    );
    expect(llamaResult, contains('HTTP 200'));
    final llamaBody = llama.io.bodies.last;
    expect(llamaBody['reasoning_effort'], 'none');
    expect(llamaBody.containsKey('reasoning_budget_tokens'), isFalse);
    expect(llamaBody.containsKey('response_format'), isFalse);
    expect(llamaBody.containsKey('chat_template_kwargs'), isFalse);
    expect(llamaBody.containsKey('stop'), isFalse);
    expect(llamaBody['repeat_penalty'], 1.2);
  });
}
