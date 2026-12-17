import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/gateway/chat_protocol.dart';
import 'package:ghost_model_deck/gateway/council.dart';
import 'package:ghost_model_deck/gateway/decision_protocol.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/model_library.dart';

import 'fixtures/decision_gguf.dart';
import 'fixtures/engine_archive.dart';
import 'fixtures/typed_answers.dart';

void main() {
  test('llama lets the engine load a locally incomplete model', () async {
    final fixture = await _Fixture.create(
      ordinaryChat: true,
      missingChatTemplate: true,
    );
    addTearDown(fixture.close);
    expect(fixture.asset.integrity, AssetIntegrity.incomplete);
    final run = await fixture.engine.start(fixture.asset.id);
    expect(run.status, LlamaInstanceStatus.ready);
    await fixture.engine.stop(run.id);
  });
  test('managed llama enables native monitoring metrics at startup', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final run = await fixture.engine.start(fixture.asset.id);
    expect(run.launchCommand!.arguments, contains('--metrics'));
  });
  test('native logs retain both channels with owner key redaction', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    fixture.io.nativeLog = 'native started owner-private-key\n';
    final run = await fixture.engine.start(
      fixture.asset.id,
      configuration: EngineLaunchConfiguration(
        family: EngineFamily.llamaCpp,
        formValues: {'--api-key': 'owner-private-key'},
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final entries = fixture.engine.engineLogs.entries;
    expect(entries.map((entry) => entry.channel), ['stdout', 'stderr']);
    expect(
      entries.every((entry) => entry.message == 'native started [redacted]'),
      isTrue,
    );
    expect(entries.every((entry) => entry.instance.contains(run.id)), isTrue);
    await fixture.engine.stop(run.id);
    expect(fixture.engine.engineLogs.entries.length, 2);
  });
  test(
    'normal startup verifies health and identity without inference probes',
    () async {
      for (final chat in [true, false]) {
        final fixture = await _Fixture.create(ordinaryChat: chat);
        addTearDown(fixture.close);
        final instance = await fixture.engine.start(fixture.asset.id);
        expect(instance.status, LlamaInstanceStatus.ready);
        expect(fixture.io.textRequests, 0);
        expect(fixture.io.decisionRequests, 0);
        expect(fixture.io.typedRequests, isEmpty);
        expect(instance.lastTextResult, isNull);
        expect(instance.lastResult, isNull);
        expect(instance.typedEvidence, isEmpty);
        expect(instance.properties['model_alias'], instance.nativeAlias);
      }
    },
  );
  test('installation version budget rejects nonpositive explicit durations before native version execution', () async {
    for (final timeout in [Duration.zero, const Duration(microseconds: -1)]) {
      final root = await Directory.systemTemp.createTemp('gmd-invalid-budget-');
      addTearDown(() => root.delete(recursive: true));
      final archive = await File('${root.path}/release.tar.gz')
          .writeAsBytes(_archive());
      final library = ModelLibrary();
      addTearDown(library.close);
      final io = _InstallIO();
      final engine = LlamaEngine(
        library: library,
        installationDirectory: Directory('${root.path}/engines'),
        io: io,
        release: LlamaRelease(
          tag: 'b11381',
          commit: '836d57176',
          url: Uri.parse('https://github.com/fixture'),
          sha256: sha256.convert(await archive.readAsBytes()).toString(),
          sizeBytes: await archive.length(),
          installationVersionTimeout: timeout,
        ),
      );
      addTearDown(engine.close);
      await expectLater(
        engine.install(verifiedArchive: archive),
        throwsA(isA<LlamaEngineException>()),
      );
      expect(engine.state.installation, LlamaInstallationStatus.failed);
      expect(engine.state.error, contains('版本命令预算必须为正时长'));
      expect(io.versions, 0);
      expect(engine.executablePath, isNull);
      expect(await Directory('${root.path}/engines/b11381').exists(), isFalse);
    }
  });

  test('installation metadata uses its version budget once and refresh performs no native probe', () async {
    for (final candidate in [
      standardLlamaRelease,
      officialLlamaRelease,
      null,
    ]) {
      final root = await Directory.systemTemp.createTemp('gmd-version-budget-');
      addTearDown(() => root.delete(recursive: true));
      final bytes = engineArchive(
        artifactTag: candidate?.artifactTag ?? 'b11381',
      );
      final archive = await File('${root.path}/release.tar.gz')
          .writeAsBytes(bytes);
      // Substitute only archive bytes/source; retain the curated identity and
      // release budget. Legacy callers omit all new descriptor options.
      final release = candidate == null
          ? LlamaRelease(
              tag: 'b11381',
              commit: '836d57176',
              url: Uri.parse('https://github.com/fixture'),
              sha256: sha256.convert(bytes).toString(),
              sizeBytes: bytes.length,
            )
          : LlamaRelease(
              tag: candidate.tag,
              artifactTag: candidate.artifactTag,
              expectedBuild: candidate.expectedBuild,
              expectedBinaryVersion: candidate.expectedBinaryVersion,
              expectedPlatform: candidate.expectedPlatform,
              supportsSystemone: candidate.supportsSystemone,
              installationVersionTimeout: candidate.installationVersionTimeout,
              commit: candidate.commit,
              url: Uri.parse('https://github.com/fixture'),
              sha256: sha256.convert(bytes).toString(),
              sizeBytes: bytes.length,
            );
      final library = ModelLibrary();
      addTearDown(library.close);
      final io = _InstallIO()
        ..versionResponse = candidate == standardLlamaRelease
            ? const EngineCommandResult(
                0,
                'version: 0.5.0-dev (build 11146, commit 7fe450e19)\nbuilt with AppleClang for Darwin arm64',
                '',
              )
            : null;
      final directory = Directory('${root.path}/engines');
      final engine = LlamaEngine(
        library: library,
        installationDirectory: directory,
        release: release,
        io: io,
      );
      addTearDown(engine.close);
      await engine.install(verifiedArchive: archive);
      expect(engine.state.installation, LlamaInstallationStatus.installed);
      final reopened = LlamaEngine(
        library: library,
        installationDirectory: directory,
        release: release,
        io: io,
      );
      addTearDown(reopened.close);
      await reopened.refreshInstallation();
      expect(reopened.state.installation, LlamaInstallationStatus.installed);
      final expected = Duration(
        seconds: candidate == standardLlamaRelease ? 60 : 10,
      );
      expect(
        io.commandTimeouts
            .where((c) => c.arguments.singleOrNull == '--version')
            .map((c) => c.timeout),
        [expected],
        reason: candidate?.tag ?? 'legacy custom release',
      );
      expect(
        io.commandTimeouts
            .where((c) => c.executable == '/usr/bin/tar')
            .map((c) => c.timeout),
        [const Duration(seconds: 30), const Duration(seconds: 30)],
      );
      expect(reopened.state.instances, isEmpty);
      // Refresh ignores optional metadata commands; launching is the runtime check.
      final validResponse = io.versionResponse;
      for (final invalid in [
        const EngineCommandResult(1, '', 'native version failed'),
        const EngineCommandResult(
          0,
          'version: 0.4.0 (build 11146, commit 7fe450e19)\nfor Darwin arm64',
          '',
        ),
        const EngineCommandResult(
          0,
          'version: 0.5.0-dev (build 1, commit 7fe450e19)\nfor Darwin arm64',
          '',
        ),
        const EngineCommandResult(
          0,
          'version: 0.5.0-dev (build 11146, commit deadbeef0)\nfor Darwin arm64',
          '',
        ),
        const EngineCommandResult(
          0,
          'version: 0.5.0-dev (build 11146, commit 7fe450e19)\nfor Linux x86_64',
          '',
        ),
      ]) {
        if (candidate != standardLlamaRelease) break;
        io.versionResponse = invalid;
        await reopened.refreshInstallation();
        expect(reopened.state.installation, LlamaInstallationStatus.installed);
        expect(reopened.executablePath, isNotNull);
      }
      io.versionResponse = validResponse;
      io.versionFailure = TimeoutException(
        'native version exceeded budget',
        expected,
      );
      await reopened.refreshInstallation();
      expect(reopened.state.installation, LlamaInstallationStatus.installed);
      expect(reopened.executablePath, isNotNull);
      final failedInstall = LlamaEngine(
        library: library,
        installationDirectory: Directory('${root.path}/failed-engines'),
        release: release,
        io: io,
      );
      addTearDown(failedInstall.close);
      await failedInstall.install(verifiedArchive: archive);
      expect(failedInstall.observedVersion, '未知版本');
      expect(
        failedInstall.state.installation,
        LlamaInstallationStatus.installed,
      );
      expect(failedInstall.executablePath, isNotNull);
      expect(
        await Directory('${root.path}/failed-engines/${release.tag}').exists(),
        isTrue,
      );
      expect(failedInstall.state.instances, isEmpty);
    }
  });

  test('interface declaration does not fabricate typed evidence and explicit score errors remain real', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    fixture.io.failScore = true;
    final instance = await fixture.engine.start(fixture.asset.id);
    expect(instance.status, LlamaInstanceStatus.ready);
    expect(instance.capabilities, contains(LlamaCapability.choiceProbability));
    expect(instance.capabilities, contains(LlamaCapability.scoreProbability));
    expect(instance.capabilities, contains(LlamaCapability.noulScalar));
    expect(instance.typedEvidence, isEmpty);
    final before = fixture.io.typedRequests.length;
    await expectLater(
      fixture.engine.decideBatch(
        instance.id,
        DecisionBatchRequest(
          state: '',
          questions: {
            'q': ScoreQuestion(instructions: 'Rank', levels: ['Low', 'High']),
          },
        ),
      ),
      throwsA(
        isA<LlamaRequestException>().having(
          (e) => e.kind,
          'kind',
          DecisionFailureKind.invalidResponse,
        ),
      ),
    );
    expect(fixture.io.typedRequests.length, before + 1);
  });

  test(
    'typed cancellation drains owned permit and a late response cannot publish',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final instance = await fixture.engine.start(fixture.asset.id);
      final arrived = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      fixture.io.holdDecision = (_) async {
        arrived.complete();
        await release.future;
      };
      final cancel = DecisionCancellation();
      final pending = fixture.engine
          .decideBatch(
            instance.id,
            DecisionBatchRequest(
              state: 'held',
              questions: {
                'n': NoulQuestion(
                  instructions: 'Valid',
                  falseText: 'False',
                  trueText: 'True',
                ),
              },
            ),
            cancellation: cancel,
          )
          .then<Object>((v) => v, onError: (Object e) => e);
      await arrived.future;
      expect(fixture.engine.state.instances.single.activeRequests, 1);
      cancel.cancel();
      expect(
        await pending,
        isA<LlamaRequestException>().having(
          (e) => e.kind,
          'kind',
          DecisionFailureKind.cancelled,
        ),
      );
      expect(fixture.engine.state.instances.single.activeRequests, 0);
      expect(fixture.engine.state.instances.single.lastBatchResult, isNull);
      release.complete();
      await fixture.engine.stop(instance.id);
      expect(
        fixture.engine.state.instances.single.status,
        LlamaInstanceStatus.stopped,
      );
      expect(fixture.engine.state.instances.single.lastBatchResult, isNull);
    },
  );

  test('typed response bytes are bounded before JSON decoding and invalid bodies preserve resident readiness', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final instance = await fixture.engine.start(fixture.asset.id);
    fixture.io.decisionResponseOverride = ' ' * (decisionMaxResponseBytes + 1);
    await expectLater(
      fixture.engine.decideBatch(
        instance.id,
        DecisionBatchRequest(
          state: '',
          questions: {
            'n': NoulQuestion(
              instructions: 'Valid',
              falseText: 'False',
              trueText: 'True',
            ),
          },
        ),
      ),
      throwsA(
        isA<LlamaRequestException>().having(
          (e) => e.kind,
          'kind',
          DecisionFailureKind.invalidResponse,
        ),
      ),
    );
    expect(
      fixture.engine.state.instances.single.status,
      LlamaInstanceStatus.ready,
    );
    expect(fixture.engine.state.instances.single.activeRequests, 0);
    expect(fixture.engine.state.instances.single.lastBatchResult, isNull);
  });

  test('owned typed responses separately earn capabilities and batch uses the resident permit', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final instance = await fixture.engine.start(fixture.asset.id);
    expect(
      instance.capabilities,
      containsAll([
        LlamaCapability.choiceProbability,
        LlamaCapability.scoreProbability,
        LlamaCapability.noulScalar,
      ]),
    );
    final result = await fixture.engine.decideBatch(
      instance.id,
      DecisionBatchRequest(
        state: 'mixed',
        questions: {
          'rank': ScoreQuestion(instructions: 'Rank', levels: ['Low', 'High']),
          'valid': NoulQuestion(
            instructions: 'Valid',
            falseText: 'False',
            trueText: 'True',
          ),
        },
      ),
    );
    expect((result.answers['rank'] as ScoreAnswer).score, 0.75);
    expect((result.answers['valid'] as NoulAnswer).noul, 0.8);
    expect(result.model, instance.id);
    expect(fixture.engine.state.instances.single.activeRequests, 0);
    expect(fixture.io.children, hasLength(1));
  });

  test('master reports owned cleanup failure, stays sealed and retries without deleting assets', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final catalog = EngineCatalog(
      library: fixture.library,
      officialEngine: fixture.engine,
      useRegistry: ModelUseRegistry(fixture.library),
      registryFile: File('${fixture.root.path}/registry.json'),
    );
    addTearDown(catalog.close);
    await fixture.engine.start(fixture.asset.id);
    fixture.io.children.single.onKill = () {
      throw StateError('owned child refuses stop');
    };
    await expectLater(
      catalog.setRuntimeEnabled(false),
      throwsA(isA<LlamaEngineException>()),
    );
    expect(catalog.runtimeEnabled, isFalse);
    expect(catalog.state.runtimeError, contains('owned child refuses stop'));
    expect(fixture.engine.runtimeInstances.single.hasLiveProcess, isTrue);
    await expectLater(
      catalog.setRuntimeEnabled(true),
      throwsA(isA<StateError>()),
    );
    expect(catalog.runtimeEnabled, isFalse);
    fixture.io.children.single.onKill = null;
    await catalog.setRuntimeEnabled(false);
    expect(catalog.state.runtimeError, isNull);
    expect(fixture.engine.runtimeInstances.single.hasLiveProcess, isFalse);
    expect(await File(fixture.asset.files.single.path).exists(), isTrue);
    await catalog.setRuntimeEnabled(true);
    expect(catalog.runtimeEnabled, isTrue);
  });

  test('managed recycle attempts every owned child after a stop failure and exposes a retryable residual', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final a = await fixture.engine.start(fixture.asset.id);
    await fixture.engine.start(fixture.asset.id);
    final attempts = <int>[];
    fixture.io.children.first.onKill = () {
      attempts.add(a.pid!);
      throw StateError('owned recycle stop refused');
    };
    fixture.io.children.last.onKill = () {
      attempts.add(fixture.io.children.last.pid);
      expect(
        fixture.engine.state.instances.every(
          (i) => i.activeRequests == 0 && !i.acceptingRequests,
        ),
        isTrue,
      );
    };
    await expectLater(
      fixture.engine.stopManaged(),
      throwsA(
        isA<LlamaEngineException>().having(
          (e) => e.message,
          'message',
          contains('owned recycle stop refused'),
        ),
      ),
    );
    expect(attempts, [
      fixture.io.children.first.pid,
      fixture.io.children.last.pid,
    ]);
    expect(
      fixture.engine.state.instances.first.status,
      LlamaInstanceStatus.failed,
    );
    expect(fixture.engine.state.instances.first.hasLiveProcess, isTrue);
    expect(fixture.engine.state.instances.first.capabilities, isEmpty);
    expect(
      fixture.engine.state.instances.last.status,
      LlamaInstanceStatus.stopped,
    );
    expect(fixture.engine.state.instances.last.hasLiveProcess, isFalse);
    await expectLater(
      fixture.library.prepareDeletion([fixture.asset.id]),
      throwsA(isA<LibraryException>()),
    );
    await expectLater(
      fixture.engine.generateText(a.id, TextRequest(prompt: 'sealed')),
      throwsA(
        isA<LlamaRequestException>().having(
          (e) => e.kind,
          'kind',
          DecisionFailureKind.notReady,
        ),
      ),
    );
    final c = await fixture.engine.start(fixture.asset.id);
    expect(c.status, LlamaInstanceStatus.ready);
    fixture.io.children.first.onKill = null;
    await fixture.engine.stop(a.id);
    expect(fixture.engine.state.instances.first.hasLiveProcess, isFalse);
    expect(fixture.engine.state.instances.last.pid, c.pid);
    expect(
      fixture.engine.state.instances.last.status,
      LlamaInstanceStatus.ready,
    );
    expect(
      (await fixture.engine.generateText(
        c.id,
        TextRequest(prompt: 'restart'),
      )).text,
      'Hello.',
    );
    await fixture.engine.stopManaged();
    expect(
      fixture.engine.state.instances.every(
        (i) => i.status == LlamaInstanceStatus.stopped && !i.hasLiveProcess,
      ),
      isTrue,
    );
    expect(
      (await fixture.library.prepareDeletion([fixture.asset.id])).files,
      hasLength(1),
    );
  });

  test(
    'SSE timeout drains an idle upstream without forging a terminal result',
    () async {
      final fixture = await _Fixture.create(ordinaryChat: true);
      addTearDown(fixture.close);
      final a = await fixture.engine.start(fixture.asset.id);
      final b = await fixture.engine.start(fixture.asset.id);
      final arrived = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      fixture.io.streamResponse = (response, alias, body) async {
        arrived.complete();
        await release.future;
      };
      final events = <TextStreamEvent>[];
      final completed = fixture.engine
          .streamText(
            a.id,
            TextRequest(prompt: 'idle'),
            timeout: const Duration(seconds: 1),
          )
          .forEach(events.add);
      final checked = expectLater(
        completed,
        throwsA(
          isA<LlamaRequestException>().having(
            (e) => e.kind,
            'kind',
            DecisionFailureKind.timedOut,
          ),
        ),
      );
      await arrived.future;
      expect(fixture.engine.state.instances.first.activeRequests, 1);
      await checked;
      expect(fixture.engine.state.instances.first.activeRequests, 0);
      expect(
        fixture.engine.state.instances.first.lastTextResult,
        same(a.lastTextResult),
      );
      expect(events, isEmpty);
      expect(
        fixture.engine.state.instances.first.status,
        LlamaInstanceStatus.ready,
      );
      expect(fixture.engine.state.instances.last.pid, b.pid);
      expect(fixture.io.children.every((c) => !c.exited.isCompleted), isTrue);
      expect(
        (await fixture.engine.generateText(
          b.id,
          TextRequest(prompt: 'peer'),
        )).text,
        'Hello.',
      );
      release.complete();
    },
  );

  for (final action in ['external cancel', 'single stop', 'unexpected exit']) {
    test(
      'SSE $action cancels held work without terminal success or touching its peer',
      () async {
        final fixture = await _Fixture.create(ordinaryChat: true);
        addTearDown(fixture.close);
        final a = await fixture.engine.start(fixture.asset.id);
        final b = await fixture.engine.start(fixture.asset.id);
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        fixture.io.streamResponse = (response, alias, body) async {
          response.write(
            'data: ${jsonEncode({
              'model': alias,
              'choices': [
                {
                  'index': 0,
                  'delta': {'role': 'assistant', 'content': 'partial'},
                  'finish_reason': null,
                },
              ],
            })}\n\n',
          );
          await response.flush();
          await release.future;
        };
        fixture.io.children.first.onKill = () {
          expect(fixture.engine.state.instances.first.activeRequests, 0);
          expect(
            fixture.engine.state.instances.first.acceptingRequests,
            isFalse,
          );
          expect(fixture.engine.state.instances.last.pid, b.pid);
          expect(fixture.io.children.last.exited.isCompleted, isFalse);
        };
        final cancellation = DecisionCancellation();
        final received = Completer<void>();
        final failed = Completer<Object>();
        final events = <TextStreamEvent>[];
        final subscription = fixture.engine
            .streamText(
              a.id,
              TextRequest(prompt: 'held'),
              cancellation: cancellation,
            )
            .listen(
              (event) {
                events.add(event);
                if (!received.isCompleted) received.complete();
              },
              onError: (Object error) {
                if (!failed.isCompleted) failed.complete(error);
              },
            );
        await received.future;
        expect(fixture.engine.state.instances.first.activeRequests, 1);
        if (action == 'external cancel') cancellation.cancel();
        if (action == 'unexpected exit') {
          fixture.io.children.first.exited.complete(17);
        }
        if (action == 'single stop') await fixture.engine.stop(a.id);
        expect(
          await failed.future,
          isA<LlamaRequestException>().having(
            (e) => e.kind,
            'kind',
            DecisionFailureKind.cancelled,
          ),
        );
        await subscription.cancel();
        expect(fixture.engine.state.instances.first.activeRequests, 0);
        expect(events.where((e) => e.result != null), isEmpty);
        expect(
          fixture.engine.state.instances.first.lastTextResult,
          same(a.lastTextResult),
        );
        expect(
          fixture.engine.state.instances.first.status,
          action == 'external cancel'
              ? LlamaInstanceStatus.ready
              : action == 'single stop'
              ? LlamaInstanceStatus.stopped
              : LlamaInstanceStatus.failed,
        );
        expect(fixture.engine.state.instances.last.pid, b.pid);
        expect(fixture.engine.state.instances.last.generation, b.generation);
        expect(
          fixture.engine.state.instances.last.status,
          LlamaInstanceStatus.ready,
        );
        expect(
          (await fixture.engine.generateText(
            b.id,
            TextRequest(prompt: 'peer'),
          )).text,
          'Hello.',
        );
        await expectLater(
          fixture.library.prepareDeletion([fixture.asset.id]),
          throwsA(isA<LibraryException>()),
        );
        release.complete();
      },
    );
  }

  for (final invalid in [
    'foreign delta',
    'foreign usage',
    'missing usage',
    'missing finish',
    'missing DONE',
    'malformed JSON',
    'zero usage',
    'invalid finish',
    'wrong role',
    'duplicate usage',
    'data after DONE',
    'oversized frame',
  ]) {
    test(
      'SSE rejects $invalid without publishing success or changing its peer',
      () async {
        final fixture = await _Fixture.create(ordinaryChat: true);
        addTearDown(fixture.close);
        final a = await fixture.engine.start(fixture.asset.id);
        final b = await fixture.engine.start(fixture.asset.id);
        fixture.io.streamResponse = (response, alias, body) async {
          final delta = {
            'model': invalid == 'foreign delta' ? 'foreign' : alias,
            'choices': [
              {
                'index': 0,
                'delta': {
                  'role': invalid == 'wrong role' ? 'user' : 'assistant',
                  'content': 'partial',
                },
                'finish_reason': null,
              },
            ],
          };
          final finish = {
            'model': alias,
            'choices': [
              {
                'index': 0,
                'delta': <String, String>{},
                'finish_reason': invalid == 'invalid finish'
                    ? 'tool_calls'
                    : 'stop',
              },
            ],
          };
          final usage = {
            'model': invalid == 'foreign usage' ? 'foreign' : alias,
            'choices': [],
            'usage': {'completion_tokens': invalid == 'zero usage' ? 0 : 3},
          };
          final frames = <String>[
            if (invalid == 'oversized frame')
              'x' * (4 * 1024 * 1024 + 1)
            else if (invalid == 'malformed JSON')
              '{broken'
            else
              jsonEncode(delta),
            if (invalid != 'missing finish') jsonEncode(finish),
            if (invalid != 'missing usage') jsonEncode(usage),
            if (invalid == 'duplicate usage') jsonEncode(usage),
            if (invalid != 'missing DONE') '[DONE]',
            if (invalid == 'data after DONE') jsonEncode(delta),
          ];
          for (final data in frames) {
            response.write('data: $data\n\n');
          }
        };
        final events = <TextStreamEvent>[];
        await expectLater(
          fixture.engine
              .streamText(a.id, TextRequest(prompt: 'invalid'))
              .forEach(events.add),
          throwsA(
            isA<LlamaRequestException>().having(
              (e) => e.kind,
              'kind',
              DecisionFailureKind.invalidResponse,
            ),
          ),
        );
        expect(events.where((event) => event.result != null), isEmpty);
        expect(
          fixture.engine.state.instances.first.lastTextResult,
          same(a.lastTextResult),
        );
        expect(fixture.engine.state.instances.first.activeRequests, 0);
        expect(
          fixture.engine.state.instances.first.status,
          LlamaInstanceStatus.ready,
        );
        expect(fixture.engine.state.instances.last.pid, b.pid);
        expect(fixture.engine.state.instances.last.generation, b.generation);
        expect(
          (await fixture.engine.generateText(
            b.id,
            TextRequest(prompt: 'peer'),
          )).text,
          'Hello.',
        );
        expect(fixture.io.children.every((c) => !c.exited.isCompleted), isTrue);
      },
    );
  }

  test('SSE consumer cancellation closes only its upstream and drains before returning', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final a = await fixture.engine.start(fixture.asset.id);
    final b = await fixture.engine.start(fixture.asset.id);
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    final upstreamClosed = Completer<void>();
    fixture.io.streamResponse = (response, alias, body) async {
      // Observe actual remote EOF on the real socket, not HttpResponse.done
      // (that future describes response completion, not an idle peer's FIN).
      final socket = await response.detachSocket(writeHeaders: false);
      socket.listen(
        (_) {},
        onDone: () {
          if (!upstreamClosed.isCompleted) upstreamClosed.complete();
        },
        onError: (Object error) {
          if (!upstreamClosed.isCompleted) upstreamClosed.complete();
        },
      );
      try {
        socket.add(
          utf8.encode(
            'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: ${jsonEncode({
              'model': alias,
              'choices': [
                {
                  'index': 0,
                  'delta': {'role': 'assistant', 'content': 'partial'},
                  'finish_reason': null,
                },
              ],
            })}\n\n',
          ),
        );
        await socket.flush();
        await release.future;
      } finally {
        socket.destroy();
      }
    };
    final received = Completer<void>();
    final events = <dynamic>[];
    final subscription = fixture.engine
        .streamText(a.id, TextRequest(prompt: 'held'))
        .listen((event) {
          events.add(event);
          if (!received.isCompleted) received.complete();
        });
    await received.future;
    expect(fixture.engine.state.instances.first.activeRequests, 1);
    await subscription.cancel();
    expect(fixture.engine.state.instances.first.activeRequests, 0);
    await upstreamClosed.future.timeout(const Duration(seconds: 5));
    expect(events.map((e) => e.delta).join(), 'partial');
    expect(events.where((e) => e.result != null), isEmpty);
    expect(
      fixture.engine.state.instances.first.lastTextResult,
      same(a.lastTextResult),
    );
    expect(fixture.io.children.every((c) => !c.exited.isCompleted), isTrue);
    expect(fixture.engine.state.instances.last.pid, b.pid);
    expect(
      fixture.engine.state.instances.last.status,
      LlamaInstanceStatus.ready,
    );
    expect(
      (await fixture.engine.generateText(
        b.id,
        TextRequest(prompt: 'peer'),
      )).text,
      'Hello.',
    );
    expect(
      (await fixture.engine.generateText(
        a.id,
        TextRequest(prompt: 'retry'),
      )).text,
      'Hello.',
    );
    await expectLater(
      fixture.library.prepareDeletion([fixture.asset.id]),
      throwsA(isA<LibraryException>()),
    );
    release.complete();
  });

  test('resident text SSE binds fragmented frames and returns only actual terminal usage', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final instance = await fixture.engine.start(fixture.asset.id);
    fixture.io.streamResponse = (response, alias, body) async {
      final frames = [
        {
          'model': alias,
          'choices': [
            {
              'index': 0,
              'delta': {'role': 'assistant', 'content': 'Hello 🌙'},
              'finish_reason': null,
            },
          ],
        },
        {
          'model': alias,
          'choices': [
            {'index': 0, 'delta': {}, 'finish_reason': 'length'},
          ],
        },
        {
          'model': alias,
          'choices': [],
          'usage': {'completion_tokens': 3},
        },
      ];
      final bytes = utf8.encode(
        ': heartbeat\r\n\r\n${frames.map((frame) => 'data: ${jsonEncode(frame).replaceFirst(',"choices"', ',\r\ndata: "choices"')}\r\n\r\n').join()}data: [DONE]\r\n\r\n',
      );
      for (final byte in bytes) {
        response.add([byte]);
        await response.flush();
      }
    };
    final events = await fixture.engine
        .streamText(instance.id, TextRequest(prompt: 'stream'))
        .toList();
    expect(
      events.where((e) => e.result == null).map((e) => e.delta).join(),
      'Hello 🌙',
    );
    final result = events.last.result!;
    expect(result.model, instance.id);
    expect(result.text, 'Hello 🌙');
    expect(result.finishReason, 'length');
    expect(result.outputTokens, 3);
    expect(result.rawResponse, contains('"completion_tokens":3'));
    expect(result.rawResponse, contains('[DONE]'));
    expect(events.where((e) => e.result != null), hasLength(1));
    expect(fixture.engine.state.instances.single.lastTextResult, same(result));
    expect(fixture.engine.state.instances.single.activeRequests, 0);
    expect(
      fixture.engine.state.instances.single.status,
      LlamaInstanceStatus.ready,
    );
  });

  test('single instance stop seals an accepted spawn and cleans its late child without touching the peer', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final peer = await fixture.engine.start(fixture.asset.id);
    final arrived = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    fixture.io.holdSpawn = () async {
      arrived.complete();
      await release.future;
    };
    final starting = fixture.engine
        .start(fixture.asset.id)
        .then<Object>((value) => value, onError: (Object error) => error);
    await arrived.future;
    final pending = fixture.engine.state.instances.last;
    expect(pending.status, LlamaInstanceStatus.starting);
    expect(pending.hasLiveProcess, isFalse);
    final stopping = fixture.engine
        .stop(pending.id)
        .then<Object>((_) => 'stopped', onError: (Object error) => error);
    expect(
      fixture.engine.state.instances.last.status,
      LlamaInstanceStatus.stopping,
    );
    release.complete();
    expect(
      await starting,
      isA<LlamaEngineException>().having(
        (e) => e.message,
        'message',
        contains('取消'),
      ),
    );
    expect(await stopping, 'stopped');
    expect(fixture.io.children.last.exited.isCompleted, isTrue);
    expect(fixture.io.textRequests, 0);
    final stopped = fixture.engine.state.instances.firstWhere(
      (i) => i.id == pending.id,
    );
    expect(stopped.status, LlamaInstanceStatus.stopped);
    expect(stopped.capabilities, isEmpty);
    expect(stopped.hasLiveProcess, isFalse);
    expect(
      fixture.engine.state.instances.first.status,
      LlamaInstanceStatus.ready,
    );
    expect(fixture.engine.state.instances.first.pid, peer.pid);
    expect(fixture.io.children.first.exited.isCompleted, isFalse);
    expect(
      (await fixture.engine.generateText(
        peer.id,
        TextRequest(prompt: 'peer'),
      )).text,
      'Hello.',
    );
    await expectLater(
      fixture.library.prepareDeletion([fixture.asset.id]),
      throwsA(isA<LibraryException>()),
    );
    fixture.io.holdSpawn = null;
    final restarted = await fixture.engine.start(fixture.asset.id);
    expect(restarted.id, isNot(pending.id));
    expect(pending.generation, greaterThan(peer.generation));
    expect(restarted.generation, greaterThan(pending.generation));
    expect(stopped.generation, pending.generation);
    expect(restarted.status, LlamaInstanceStatus.ready);
  });

  test('stopManaged cancels active startup identity verification without waiting for its response', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final arrived = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    fixture.io.holdIdentity = () async {
      arrived.complete();
      await release.future;
    };
    final starting = fixture.engine
        .start(fixture.asset.id)
        .then<Object>((value) => value, onError: (Object error) => error);
    await arrived.future;
    final stopping = fixture.engine.stopManaged();
    final result = await starting;
    expect(
      result,
      isA<LlamaEngineException>().having(
        (e) => e.message,
        'message',
        contains('取消'),
      ),
    );
    await stopping;
    expect(fixture.io.children.single.exited.isCompleted, isTrue);
    release.complete();
    expect(fixture.engine.state.instances.single.capabilities, isEmpty);
  });
  test(
    'stopManaged seals accepted starts and cleans a late spawn before restart',
    () async {
      final fixture = await _Fixture.create(ordinaryChat: true);
      addTearDown(fixture.close);
      final spawned = Completer<void>();
      final release = Completer<void>();
      fixture.io.holdSpawn = () async {
        spawned.complete();
        await release.future;
      };
      final starting = fixture.engine
          .start(fixture.asset.id)
          .then<Object>((value) => value, onError: (Object error) => error);
      await spawned.future;
      final stopping = fixture.engine.stopManaged();
      final refused = fixture.engine
          .start(fixture.asset.id)
          .then<Object>((value) => value, onError: (Object error) => error);
      release.complete();
      expect(await starting, isA<LlamaEngineException>());
      await stopping;
      expect(await refused, isA<LlamaEngineException>());
      expect(
        fixture.engine.state.instances.every(
          (i) => i.status != LlamaInstanceStatus.ready,
        ),
        isTrue,
      );
      expect(fixture.io.children.single.exited.isCompleted, isTrue);
      expect(fixture.io.textRequests, 0);
      fixture.io.holdSpawn = null;
      final restarted = await fixture.engine.start(fixture.asset.id);
      expect(restarted.status, LlamaInstanceStatus.ready);
      expect(fixture.io.children.last.exited.isCompleted, isFalse);
    },
  );
  test('nonstream completion respects public cancellation before response and after success', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final instance = await fixture.engine.start(fixture.asset.id);
    final arrived = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    fixture.io.holdText = (body) async {
      if ((body['messages'] as List).single['content'] == 'held completion') {
        arrived.complete();
        await release.future;
      }
    };
    final cancelled = DecisionCancellation();
    final outcome = fixture.engine
        .generateText(
          instance.id,
          TextRequest(prompt: 'held completion'),
          cancellation: cancelled,
        )
        .then<Object>((value) => value, onError: (Object error) => error);
    await arrived.future.timeout(const Duration(seconds: 3));
    cancelled.cancel();
    expect(
      await outcome.timeout(const Duration(seconds: 3)),
      isA<LlamaRequestException>().having(
        (e) => e.kind,
        'kind',
        DecisionFailureKind.cancelled,
      ),
    );
    release.complete();
    expect(
      fixture.engine.state.instances.single.lastTextResult,
      same(instance.lastTextResult),
    );
    final afterSuccess = DecisionCancellation();
    final completed = await fixture.engine.generateText(
      instance.id,
      TextRequest(prompt: 'completed'),
      cancellation: afterSuccess,
    );
    expect(completed.text, 'Hello.');
    afterSuccess.cancel();
    expect(
      fixture.engine.state.instances.single.lastTextResult,
      same(completed),
    );
    expect(fixture.engine.state.instances.single.activeRequests, 0);
    expect(
      fixture.engine.state.instances.single.status,
      LlamaInstanceStatus.ready,
    );
  });
  test('stopping one instance drains its request before kill and preserves its peer', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final first = await fixture.engine.start(fixture.asset.id);
    final peer = await fixture.engine.start(fixture.asset.id);
    final arrived = Completer<void>();
    final release = Completer<void>();
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });
    fixture.io.holdText = (body) async {
      if ((body['messages'] as List).single['content'] == 'held') {
        arrived.complete();
        await release.future;
      }
    };
    var settled = false;
    var drainedAtKill = false;
    fixture.io.children.first.onKill = () {
      drainedAtKill = settled;
    };
    final pending = fixture.engine.generateText(
      first.id,
      TextRequest(prompt: 'held'),
    );
    final outcome = pending.then<Object>(
      (value) {
        settled = true;
        return value;
      },
      onError: (Object error) {
        settled = true;
        return error;
      },
    );
    await arrived.future;
    await fixture.engine.stop(first.id);
    release.complete();
    final result = await outcome;
    expect(
      result,
      isA<LlamaRequestException>().having(
        (e) => e.kind,
        'kind',
        DecisionFailureKind.cancelled,
      ),
    );
    expect(drainedAtKill, isTrue);
    await expectLater(
      fixture.engine.generateText(first.id, TextRequest(prompt: 'rejected')),
      throwsA(isA<LlamaRequestException>()),
    );
    expect(
      (await fixture.engine.generateText(
        peer.id,
        TextRequest(prompt: 'peer'),
      )).text,
      'Hello.',
    );
    expect(fixture.engine.state.instances.last.pid, peer.pid);
    expect(
      fixture.engine.state.instances.last.status,
      LlamaInstanceStatus.ready,
    );
    expect(fixture.io.children.last.exited.isCompleted, isFalse);
    expect(fixture.io.textRequests, 2);
    await expectLater(
      fixture.library.prepareDeletion([fixture.asset.id]),
      throwsA(isA<LibraryException>()),
    );
  });
  test('healthy identity permits startup while explicit invalid text remains rejected', () async {
    for (final raw in [
      '{"model":"foreign","choices":[{"index":0,"message":{"role":"assistant","content":"Hello."},"finish_reason":"stop"}],"usage":{"completion_tokens":2}}',
      '{"model":"ALIAS","choices":[{"index":0,"message":{"role":"assistant","content":"Hello."},"finish_reason":"stop"}],"usage":{"completion_tokens":0}}',
      '{"model":"ALIAS","answers":{"council_choice":{"type":"choice","choice":"yes","probabilities":{"yes":0.5,"no":0.5}}},"usage":{"output_tokens":0}}',
    ]) {
      final fixture = await _Fixture.create(ordinaryChat: true);
      addTearDown(fixture.close);
      fixture.io.textResponseOverride = raw;
      final started = await fixture.engine.start(fixture.asset.id);
      expect(fixture.io.textRequests, 0);
      await expectLater(
        fixture.engine.generateText(started.id, TextRequest(prompt: 'Hello')),
        throwsA(isA<LlamaRequestException>()),
      );
      final instance = fixture.engine.state.instances.single;
      expect(instance.status, LlamaInstanceStatus.ready);
      expect(instance.capabilities, contains(LlamaCapability.textGeneration));
      expect(instance.lastTextResult, isNull);
      await expectLater(
        fixture.library.prepareDeletion([fixture.asset.id]),
        throwsA(isA<LibraryException>()),
      );
      await fixture.engine.stop(instance.id);
      expect(await fixture.io.child!.exitCode, 0);
      expect(
        (await fixture.library.prepareDeletion([fixture.asset.id]))
            .files
            .single
            .path,
        fixture.asset.files.single.path,
      );
      expect(await File(fixture.asset.files.single.path).exists(), isTrue);
    }
  });
  test('a resident text instance serves explicit text requests but never becomes a council seat', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final catalog = EngineCatalog(
      library: fixture.library,
      officialEngine: fixture.engine,
      useRegistry: fixture.engine.useRegistry,
      registryFile: File('${fixture.root.path}/registry.json'),
    );
    addTearDown(catalog.close);
    final council = CouncilController(catalog: catalog);
    addTearDown(council.close);
    final instance = await fixture.engine.start(fixture.asset.id);
    expect(council.availableSeats, isEmpty);
    expect(
      () => council.selectSeats(['${EngineCatalog.officialId}/${instance.id}']),
      throwsA(isA<DecisionProtocolException>()),
    );
    final text = await fixture.engine.generateText(
      instance.id,
      TextRequest(prompt: 'Hello'),
    );
    expect(text.text, 'Hello.');
    expect(text.outputTokens, 2);
    expect(text.model, instance.id);
    expect(text.rawResponse, contains('completion_tokens'));
    expect(fixture.io.textRequests, 1);
    expect(fixture.io.decisionRequests, 0);
    await fixture.engine.stop(instance.id);
    await expectLater(
      fixture.engine.generateText(instance.id, TextRequest(prompt: 'Hello')),
      throwsA(isA<LlamaRequestException>()),
    );
    expect(fixture.io.textRequests, 1);
  });
  test('ordinary GGUF starts through health and identity and an undeclared JEV interface stays rejected', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    expect(fixture.asset.kind, AssetKind.chat);
    final instance = await fixture.engine.start(fixture.asset.id);
    expect(instance.status, LlamaInstanceStatus.ready);
    expect(instance.lastResult, isNull);
    expect(fixture.io.textRequests, 0);
    expect(fixture.io.decisionRequests, 0);
    await expectLater(
      fixture.engine.decide(
        instance.id,
        DecisionRequest(
          state: '',
          instructions: 'Choose',
          options: {'yes': 'Yes', 'no': 'No'},
        ),
      ),
      throwsA(isA<LlamaRequestException>()),
    );
    expect(fixture.io.decisionRequests, 0);
  });
  test('verified release publishes a version checked installation and refuses a corrupt replacement', () async {
    final root = await Directory.systemTemp.createTemp('jev-llama-install-');
    addTearDown(() => root.delete(recursive: true));
    final archive = await File('${root.path}/release.tar.gz')
        .writeAsBytes(_archive());
    final release = LlamaRelease(
      tag: 'b11381',
      commit: '836d57176',
      url: Uri.parse(
        'https://github.com/ggml-org/llama.cpp/releases/download/b11381/fixture.tar.gz',
      ),
      sha256: sha256.convert(await archive.readAsBytes()).toString(),
      sizeBytes: await archive.length(),
    );
    final library = ModelLibrary();
    addTearDown(library.close);
    final io = _InstallIO();
    final engine = LlamaEngine(
      library: library,
      installationDirectory: Directory('${root.path}/engines'),
      io: io,
      release: release,
    );

    await engine.install(verifiedArchive: archive);
    expect(engine.observedVersion, contains('build 11381, commit 836d57176'));
    final binary = File(engine.executablePath!);
    expect(await binary.readAsString(), 'server fixture');
    final previous = engine.executablePath;
    final corrupted = await archive.readAsBytes();
    corrupted[5] ^= 1;
    await archive.writeAsBytes(corrupted);
    await expectLater(
      engine.install(verifiedArchive: archive),
      throwsA(isA<Exception>()),
    );
    expect(engine.executablePath, previous);
    expect(await binary.readAsString(), 'server fixture');
    expect(io.versions, 1);
  });

  test('a verified model becomes ready only after a bound typed response and remains protected until its owned child stops', () async {
    final root = await Directory.systemTemp.createTemp('jev-llama-start-');
    addTearDown(() => root.delete(recursive: true));
    final models = Directory('${root.path}/models');
    await writeDecisionKev(models);
    final library = ModelLibrary();
    addTearDown(library.close);
    final asset = (await library.scan(models, verifyFiles: true)).single;
    final archive = await File('${root.path}/release.tar.gz')
        .writeAsBytes(_archive());
    final io = _InstallIO();
    final engine = LlamaEngine(
      library: library,
      installationDirectory: Directory('${root.path}/engines'),
      io: io,
      release: LlamaRelease(
        tag: 'b11381',
        commit: '836d57176',
        url: Uri.parse('https://github.com/fixture'),
        sha256: sha256.convert(await archive.readAsBytes()).toString(),
        sizeBytes: await archive.length(),
      ),
    );
    addTearDown(engine.close);
    await engine.install(verifiedArchive: archive);

    final instance = await engine.start(asset.id);
    expect(instance.status, LlamaInstanceStatus.ready);
    expect(instance.pid, 12345);
    expect(instance.properties['model_path'], asset.files.single.path);
    expect(instance.lastResult, isNull);
    final explicit = await engine.decide(
      instance.id,
      DecisionRequest(
        state: 'A change has been requested.',
        instructions: 'Choose an action.',
        options: {'keep': 'Keep', 'change': 'Change'},
      ),
    );
    expect(explicit.probabilities, {'keep': 0.25, 'change': 0.75});
    await expectLater(
      library.prepareDeletion([asset.id]),
      throwsA(isA<LibraryException>()),
    );
    final result = await engine.decide(
      instance.id,
      DecisionRequest(
        state: '中文上下文',
        instructions: '遵循规则',
        options: {'yes': '执行', 'no': '拒绝'},
      ),
    );
    expect(result.probabilities, {'yes': 0.25, 'no': 0.75});
    await engine.stop(instance.id);
    expect(engine.state.instances.single.status, LlamaInstanceStatus.stopped);
    expect(await io.child!.exitCode, 0);
    expect(
      (await library.prepareDeletion([asset.id])).files.single.path,
      asset.files.single.path,
    );
  });

  test('spawn failure leaves a failed launch and releases the model without claiming readiness', () async {
    final root = await Directory.systemTemp.createTemp('jev-llama-spawn-');
    addTearDown(() => root.delete(recursive: true));
    final models = Directory('${root.path}/models');
    await writeDecisionKev(models);
    final library = ModelLibrary();
    addTearDown(library.close);
    final asset = (await library.scan(models, verifyFiles: true)).single;
    final archive = await File('${root.path}/release.tar.gz')
        .writeAsBytes(_archive());
    final engine = LlamaEngine(
      library: library,
      installationDirectory: Directory('${root.path}/engines'),
      io: _InstallIO()..failSpawn = true,
      release: LlamaRelease(
        tag: 'b11381',
        commit: '836d57176',
        url: Uri.parse('https://github.com/fixture'),
        sha256: sha256.convert(await archive.readAsBytes()).toString(),
        sizeBytes: await archive.length(),
      ),
    );
    addTearDown(engine.close);
    await engine.install(verifiedArchive: archive);

    await expectLater(
      engine.start(asset.id),
      throwsA(isA<LlamaEngineException>()),
    );
    expect(engine.state.instances.single.status, LlamaInstanceStatus.failed);
    expect(engine.state.instances.single.pid, isNull);
    expect(
      (await library.prepareDeletion([asset.id])).files.single.path,
      asset.files.single.path,
    );
  });

  test('invalid probabilities fail only that request and preserve the resident model', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final instance = await fixture.engine.start(fixture.asset.id);
    fixture.io.invalidProbabilities = true;
    await expectLater(
      fixture.engine.decide(
        instance.id,
        DecisionRequest(
          state: '',
          instructions: 'Choose',
          options: {'yes': 'Yes', 'no': 'No'},
        ),
      ),
      throwsA(isA<LlamaEngineException>()),
    );
    expect(
      fixture.engine.state.instances.single.status,
      LlamaInstanceStatus.ready,
    );
    expect(fixture.io.child!.exited.isCompleted, isFalse);
    expect(fixture.engine.state.instances.single.pid, instance.pid);
    await expectLater(
      fixture.library.prepareDeletion([fixture.asset.id]),
      throwsA(isA<Exception>()),
    );
    fixture.io.invalidProbabilities = false;
    final next = await fixture.engine.decide(
      instance.id,
      DecisionRequest(
        state: '',
        instructions: 'Choose',
        options: {'yes': 'Yes', 'no': 'No'},
      ),
    );
    expect(next.choice, 'no');
    await fixture.engine.stop(instance.id);
    expect(
      (await fixture.library.prepareDeletion([fixture.asset.id])).files,
      hasLength(1),
    );
  });

  test(
    'a changed instance identity invalidates and stops only the owned child',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      final instance = await fixture.engine.start(fixture.asset.id);
      fixture.io.foreignEndpoint = true;
      await expectLater(
        fixture.engine.decide(
          instance.id,
          DecisionRequest(
            state: '',
            instructions: 'Choose',
            options: {'yes': 'Yes', 'no': 'No'},
          ),
        ),
        throwsA(isA<LlamaEngineException>()),
      );
      expect(
        fixture.engine.state.instances.single.status,
        LlamaInstanceStatus.failed,
      );
      expect(fixture.engine.state.instances.single.error, contains('alias'));
      expect(await fixture.io.child!.exitCode, 0);
      expect(
        (await fixture.library.prepareDeletion([fixture.asset.id])).files,
        hasLength(1),
      );
    },
  );

  test('healthy foreign endpoint cannot become owned ready and is not stopped by failed launch cleanup', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    fixture.io.foreignEndpoint = true;
    await expectLater(
      fixture.engine.start(fixture.asset.id),
      throwsA(isA<LlamaEngineException>()),
    );
    expect(
      fixture.engine.state.instances.single.status,
      LlamaInstanceStatus.failed,
    );
    expect(fixture.engine.state.instances.single.error, '引擎实际 alias 或模型路径不匹配');
    final client = HttpClient();
    try {
      final response = await (await client.getUrl(
        Uri.parse('http://127.0.0.1:${fixture.io.child!.server.port}/health'),
      )).close();
      expect(response.statusCode, 200);
      expect(await utf8.decoder.bind(response).join(), '{"status":"ok"}');
    } finally {
      client.close(force: true);
    }
    expect(
      (await fixture.library.prepareDeletion([fixture.asset.id])).files,
      hasLength(1),
    );
  });

  test(
    'failed owned stop preserves the residual and peer until explicit retry',
    () async {
      final fixture = await _Fixture.create(ordinaryChat: true);
      addTearDown(fixture.close);
      final a = await fixture.engine.start(fixture.asset.id);
      final b = await fixture.engine.start(fixture.asset.id);
      expect(a.pid, isNot(b.pid));
      fixture.io.children.first.onKill = () =>
          throw StateError('owned stop refused');
      await expectLater(fixture.engine.stop(a.id), throwsA(isA<StateError>()));
      final residual = fixture.engine.state.instances.firstWhere(
        (i) => i.id == a.id,
      );
      expect(residual.status, LlamaInstanceStatus.failed);
      expect(residual.hasLiveProcess, isTrue);
      expect(residual.pid, a.pid);
      expect(residual.capabilities, isEmpty);
      expect(residual.acceptingRequests, isFalse);
      expect(residual.activeRequests, 0);
      expect(residual.error, contains('owned stop refused'));
      expect(fixture.io.children.first.exited.isCompleted, isFalse);
      expect(fixture.io.children.last.exited.isCompleted, isFalse);
      await expectLater(
        fixture.engine.generateText(a.id, TextRequest(prompt: 'rejected')),
        throwsA(
          isA<LlamaRequestException>().having(
            (e) => e.kind,
            'kind',
            DecisionFailureKind.notReady,
          ),
        ),
      );
      await expectLater(
        fixture.library.prepareDeletion([fixture.asset.id]),
        throwsA(isA<LibraryException>()),
      );
      expect(
        (await fixture.engine.generateText(
          b.id,
          TextRequest(prompt: 'peer'),
        )).text,
        'Hello.',
      );
      fixture.io.children.first.onKill = null;
      await fixture.engine.stop(a.id);
      final stopped = fixture.engine.state.instances.firstWhere(
        (i) => i.id == a.id,
      );
      expect(stopped.status, LlamaInstanceStatus.stopped);
      expect(stopped.hasLiveProcess, isFalse);
      expect(stopped.capabilities, isEmpty);
      final peer = fixture.engine.state.instances.firstWhere(
        (i) => i.id == b.id,
      );
      expect(peer.status, LlamaInstanceStatus.ready);
      expect(peer.pid, b.pid);
      expect(peer.hasLiveProcess, isTrue);
      expect(fixture.io.children.last.exited.isCompleted, isFalse);
      await expectLater(
        fixture.library.prepareDeletion([fixture.asset.id]),
        throwsA(isA<LibraryException>()),
      );
      await fixture.engine.stop(b.id);
      expect(
        (await fixture.library.prepareDeletion([fixture.asset.id])).files,
        hasLength(1),
      );
    },
  );

  test('failed owned stop reconciles a later natural exit without retry or peer revocation', () async {
    final fixture = await _Fixture.create(ordinaryChat: true);
    addTearDown(fixture.close);
    final a = await fixture.engine.start(fixture.asset.id);
    final b = await fixture.engine.start(fixture.asset.id);
    expect(a.pid, isNot(b.pid));
    expect(a.generation, isNot(b.generation));
    final child = fixture.io.children.first;
    child.onKill = () => throw StateError('owned stop refused');
    addTearDown(() => child.onKill = null);
    addTearDown(() => child.server.close(force: true));
    await expectLater(fixture.engine.stop(a.id), throwsA(isA<StateError>()));
    final residual = fixture.engine.state.instances.firstWhere(
      (i) => i.id == a.id,
    );
    expect(residual.status, LlamaInstanceStatus.failed);
    expect(residual.hasLiveProcess, isTrue);
    expect(residual.capabilities, isEmpty);
    expect(residual.acceptingRequests, isFalse);
    expect(residual.activeRequests, 0);
    await expectLater(
      fixture.library.prepareDeletion([fixture.asset.id]),
      throwsA(isA<LibraryException>()),
    );
    final exited = fixture.engine.changes.firstWhere(
      (s) => s.instances.any(
        (i) =>
            i.id == a.id &&
            i.status == LlamaInstanceStatus.failed &&
            !i.hasLiveProcess,
      ),
    );
    child.exited.complete(17);
    final dead = (await exited.timeout(const Duration(seconds: 2))).instances
        .firstWhere((i) => i.id == a.id);
    expect(dead.status, LlamaInstanceStatus.failed);
    expect(dead.pid, a.pid);
    expect(dead.generation, a.generation);
    expect(dead.activeRequests, 0);
    expect(dead.capabilities, isEmpty);
    expect(dead.acceptingRequests, isFalse);
    expect(dead.error, contains('owned stop refused'));
    expect(dead.error, contains('受管引擎已退出 (17)'));
    await expectLater(
      fixture.engine.generateText(a.id, TextRequest(prompt: 'rejected')),
      throwsA(
        isA<LlamaRequestException>().having(
          (e) => e.kind,
          'kind',
          DecisionFailureKind.notReady,
        ),
      ),
    );
    final peer = fixture.engine.state.instances.firstWhere((i) => i.id == b.id);
    expect(peer.status, LlamaInstanceStatus.ready);
    expect(peer.pid, b.pid);
    expect(peer.generation, b.generation);
    expect(peer.hasLiveProcess, isTrue);
    expect(peer.acceptingRequests, isTrue);
    expect(fixture.io.children.last.exited.isCompleted, isFalse);
    expect(
      (await fixture.engine.generateText(
        b.id,
        TextRequest(prompt: 'peer'),
      )).text,
      'Hello.',
    );
    await expectLater(
      fixture.library.prepareDeletion([fixture.asset.id]),
      throwsA(isA<LibraryException>()),
    );
    await fixture.engine.stop(b.id);
    expect(
      (await fixture.library.prepareDeletion([fixture.asset.id])).files,
      hasLength(1),
    );
    await fixture.engine.stopManaged();
    final settled = fixture.engine.state.instances.firstWhere(
      (i) => i.id == a.id,
    );
    expect(settled.status, LlamaInstanceStatus.failed);
    expect(settled.hasLiveProcess, isFalse);
    expect(settled.error, contains('owned stop refused'));
  });

  test(
    'unexpected exit cancels active work and revokes only the exited instance',
    () async {
      final fixture = await _Fixture.create(ordinaryChat: true);
      addTearDown(fixture.close);
      final a = await fixture.engine.start(fixture.asset.id);
      final b = await fixture.engine.start(fixture.asset.id);
      expect(a.pid, isNot(b.pid));
      final arrived = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      fixture.io.holdText = (body) async {
        if (body['model'] == a.id) {
          arrived.complete();
          await release.future;
        }
      };
      final pending = fixture.engine
          .generateText(
            a.id,
            TextRequest(prompt: 'held'),
            timeout: const Duration(seconds: 1),
          )
          .then<Object>((value) => value, onError: (Object error) => error);
      await arrived.future;
      final failed = fixture.engine.changes.firstWhere(
        (s) =>
            s.instances.firstWhere((i) => i.id == a.id).status ==
            LlamaInstanceStatus.failed,
      );
      fixture.io.children.first.exited.complete(17);
      await failed;
      expect(
        await pending,
        isA<LlamaRequestException>().having(
          (e) => e.kind,
          'kind',
          DecisionFailureKind.cancelled,
        ),
      );
      final dead = fixture.engine.state.instances.firstWhere(
        (i) => i.id == a.id,
      );
      expect(dead.error, '受管引擎已退出 (17)');
      expect(dead.capabilities, isEmpty);
      expect(dead.acceptingRequests, isFalse);
      expect(dead.hasLiveProcess, isFalse);
      expect(dead.activeRequests, 0);
      final peer = fixture.engine.state.instances.firstWhere(
        (i) => i.id == b.id,
      );
      expect(peer.status, LlamaInstanceStatus.ready);
      expect(peer.pid, b.pid);
      expect(peer.hasLiveProcess, isTrue);
      expect(fixture.io.children.last.exited.isCompleted, isFalse);
      expect(
        (await fixture.engine.generateText(
          b.id,
          TextRequest(prompt: 'peer'),
        )).text,
        'Hello.',
      );
      await expectLater(
        fixture.library.prepareDeletion([fixture.asset.id]),
        throwsA(isA<LibraryException>()),
      );
      release.complete();
      await fixture.engine.stop(b.id);
      expect(
        (await fixture.library.prepareDeletion([fixture.asset.id])).files,
        hasLength(1),
      );
      expect(
        fixture.engine.state.instances.firstWhere((i) => i.id == a.id).status,
        LlamaInstanceStatus.failed,
      );
    },
  );

  test('unexpected child exit immediately invalidates readiness and the next decision', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final instance = await fixture.engine.start(fixture.asset.id);
    final failed = fixture.engine.changes.firstWhere(
      (state) => state.instances.single.status == LlamaInstanceStatus.failed,
    );
    fixture.io.child!.exited.complete(17);
    expect((await failed).instances.single.error, '受管引擎已退出 (17)');
    await expectLater(
      fixture.engine.decide(
        instance.id,
        DecisionRequest(
          state: '',
          instructions: 'Choose',
          options: {'yes': 'Yes', 'no': 'No'},
        ),
      ),
      throwsA(isA<LlamaEngineException>()),
    );
  });

  test('reopening discovers an executable without hashing and leaves failures to actual startup', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final reopened = LlamaEngine(
      library: fixture.library,
      installationDirectory: fixture.engine.installationDirectory,
      io: fixture.io,
      release: fixture.engine.release,
    );
    addTearDown(reopened.close);
    await reopened.refreshInstallation();
    expect(reopened.state.installation, LlamaInstallationStatus.installed);
    await File(fixture.engine.executablePath!).writeAsString('modified engine');
    await reopened.refreshInstallation();
    expect(reopened.state.installation, LlamaInstallationStatus.installed);
    expect(reopened.executablePath, fixture.engine.executablePath);
    expect(reopened.binarySha256, isNull);
    expect(
      await File(fixture.engine.executablePath!).readAsString(),
      'modified engine',
    );
  });

  test('HTTP installation verifies the downloaded release before publishing and retains it on HTTP failure', () async {
    final root = await Directory.systemTemp.createTemp('jev-llama-download-');
    addTearDown(() => root.delete(recursive: true));
    final archive = _archive();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var status = 200;
    server.listen((request) async {
      request.response.statusCode = status;
      if (status == 200) request.response.add(archive);
      await request.response.close();
    });
    final library = ModelLibrary();
    addTearDown(library.close);
    final engine = LlamaEngine(
      library: library,
      installationDirectory: Directory('${root.path}/engines'),
      io: _InstallIO(),
      release: LlamaRelease(
        tag: 'b11381',
        commit: '836d57176',
        url: Uri.parse('http://127.0.0.1:${server.port}/official.tar.gz'),
        sha256: sha256.convert(archive).toString(),
        sizeBytes: archive.length,
      ),
    );
    addTearDown(engine.close);
    await engine.install();
    expect(engine.state.installation, LlamaInstallationStatus.installed);
    final binary = File(engine.executablePath!);
    expect(await binary.readAsString(), 'server fixture');
    status = 503;
    await expectLater(engine.install(), throwsA(isA<LlamaEngineException>()));
    expect(engine.state.error, '引擎下载 HTTP 503');
    expect(await binary.readAsString(), 'server fixture');
  });

  test(
    'symlinked GGUF passes identity check with resolved model_path',
    () async {
      final root = await Directory.systemTemp.createTemp('gmd-llama-symlink-');
      addTearDown(() => root.delete(recursive: true));
      final realDir = await Directory('${root.path}/blobs').create();
      await writeDecisionKev(realDir);
      final realFile = realDir
          .listSync(recursive: true)
          .whereType<File>()
          .firstWhere((f) => f.path.endsWith('.gguf'));
      final models = await Directory('${root.path}/models').create();
      final linkFile = Link('${models.path}/linked.gguf');
      await linkFile.create(realFile.path);
      final library = ModelLibrary();
      addTearDown(library.close);
      final asset = (await library.scan(models, verifyFiles: true)).single;
      final io = _InstallIO();
      final archive = _archive();
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        request.response.add(archive);
        request.response.close();
      });
      final engine = LlamaEngine(
        library: library,
        installationDirectory: Directory('${root.path}/engines'),
        io: io,
        release: LlamaRelease(
          tag: 'b11381',
          commit: '836d57176',
          url: Uri.parse('http://127.0.0.1:${server.port}/official.tar.gz'),
          sha256: sha256.convert(archive).toString(),
          sizeBytes: archive.length,
        ),
      );
      addTearDown(engine.close);
      await engine.install();

      final instance = await engine.start(asset.id);
      expect(instance.status, LlamaInstanceStatus.ready);
      expect(
        instance.properties['model_path'],
        await realFile.resolveSymbolicLinks(),
      );
      await engine.shutdown();
    },
  );

  test('stop during in-flight identity check keeps stopped status without overwriting to failed', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final instance = await fixture.engine.start(fixture.asset.id);

    final entered = Completer<void>();
    final release = Completer<void>();
    fixture.io.holdIdentity = () async {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    };

    final pending = fixture.engine
        .generateText(instance.id, TextRequest(prompt: 'Hi'))
        .then<Object>((value) => value, onError: (Object error) => error);
    await entered.future.timeout(const Duration(seconds: 3));

    final stopping = fixture.engine.stop(instance.id);
    release.complete();
    await stopping.timeout(const Duration(seconds: 3));

    expect(await pending, isA<LlamaRequestException>());
    final updated = fixture.engine.state.instances.single;
    expect(updated.status, LlamaInstanceStatus.stopped);
    expect(updated.error, isNull);
  });

  test(
    'stopManaged preserves historical failed instance status and error',
    () async {
      final fixture = await _Fixture.create();
      addTearDown(fixture.close);
      await fixture.engine.start(fixture.asset.id);

      final crashed = fixture.engine.changes.firstWhere(
        (s) => s.instances.single.status == LlamaInstanceStatus.failed,
      );
      fixture.io.children.single.exited.complete(17);
      await crashed.timeout(const Duration(seconds: 3));
      final originalError = fixture.engine.state.instances.single.error;
      expect(originalError, isNotNull);

      await fixture.engine.stopManaged();
      final after = fixture.engine.state.instances.single;
      expect(after.status, LlamaInstanceStatus.failed);
      expect(after.error, originalError);
    },
  );

  test('concurrent refreshInstallation during start does not crash with null executablePath', () async {
    final fixture = await _Fixture.create();
    addTearDown(fixture.close);
    final entered = Completer<void>();
    final release = Completer<void>();
    fixture.io.holdIdentity = () async {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    };

    final starting = fixture.engine.start(fixture.asset.id);
    await entered.future.timeout(const Duration(seconds: 3));
    final refreshing = fixture.engine.refreshInstallation();
    release.complete();

    final instance = await starting.timeout(const Duration(seconds: 5));
    await refreshing.timeout(const Duration(seconds: 5));
    expect(instance.status, LlamaInstanceStatus.ready);
  });
}

class _Fixture {
  _Fixture(this.root, this.library, this.asset, this.io, this.engine);
  final Directory root;
  final ModelLibrary library;
  final LibraryArtifact asset;
  final _InstallIO io;
  final LlamaEngine engine;
  static Future<_Fixture> create({
    bool ordinaryChat = false,
    bool missingChatTemplate = false,
  }) async {
    final root = await Directory.systemTemp.createTemp('jev-llama-boundary-');
    final models = Directory('${root.path}/models');
    await writeDecisionKev(
      models,
      ordinaryChat: ordinaryChat,
      missingChatTemplate: missingChatTemplate,
    );
    final library = ModelLibrary();
    final asset = (await library.scan(models, verifyFiles: true)).single;
    final archive = await File('${root.path}/release.tar.gz')
        .writeAsBytes(_archive());
    final io = _InstallIO();
    final engine = LlamaEngine(
      library: library,
      installationDirectory: Directory('${root.path}/engines'),
      io: io,
      release: LlamaRelease(
        tag: 'b11381',
        commit: '836d57176',
        url: Uri.parse('https://github.com/fixture'),
        sha256: sha256.convert(await archive.readAsBytes()).toString(),
        sizeBytes: await archive.length(),
        supportsSystemone: !ordinaryChat,
      ),
    );
    await engine.install(verifiedArchive: archive);
    return _Fixture(root, library, asset, io, engine);
  }

  Future<void> close() async {
    if (io.child != null) await io.child!.server.close(force: true);
    await engine.stopManaged();
    engine.close();
    library.close();
    await root.delete(recursive: true);
  }
}

class _InstallIO implements EngineProcessIO {
  String? nativeLog;
  int versions = 0;
  EngineCommandResult? versionResponse;
  TimeoutException? versionFailure;
  final commandTimeouts =
      <({String executable, List<String> arguments, Duration timeout})>[];
  int textRequests = 0;
  String? textResponseOverride;
  int decisionRequests = 0;
  final typedRequests = <Map>[];
  String? decisionResponseOverride;
  bool failScore = false;
  bool failNoul = false;
  Future<void> Function(Map body)? holdDecision;
  _Child? child;
  final children = <_Child>[];
  Future<void> Function()? holdIdentity;
  Future<void> Function(Map body)? holdText;
  Future<void> Function(HttpResponse response, String alias, Map body)?
  streamResponse;
  Future<void> Function()? holdSpawn;
  bool failSpawn = false;
  bool invalidProbabilities = false;
  bool foreignEndpoint = false;
  @override
  Future<EngineChild> start(String executable, List<String> arguments) async {
    if (failSpawn) {
      throw const ProcessException('llama-server', [], 'native spawn refused');
    }
    await holdSpawn?.call();
    String arg(String name) => arguments[arguments.indexOf(name) + 1];
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      int.parse(arg('--port')),
    );
    child = _Child(
      server,
      pid: 12345 + children.length,
      stopServer: !foreignEndpoint,
      nativeLog: nativeLog,
    );
    children.add(child!);
    server.listen((request) async {
      if (request.uri.path == '/health') {
        request.response.write('{"status":"ok"}');
      } else if (request.uri.path == '/props') {
        await holdIdentity?.call();
        request.response.write(
          jsonEncode({
            'model_alias': foreignEndpoint ? 'foreign-alias' : arg('--alias'),
            'model_path': arg('--model'),
          }),
        );
      } else if (request.uri.path == '/v1/chat/completions') {
        textRequests++;
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body['model'], arg('--alias'));
        if (body['stream'] == true) {
          expect(body['stream_options'], {'include_usage': true});
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          request.response.bufferOutput = false;
          try {
            await streamResponse!(request.response, arg('--alias'), body);
            await request.response.close();
          } on HttpException {
            // A consumer may disconnect while this real server is still held.
          }
          return;
        }
        expect(body['stream'], false);
        await holdText?.call(body);
        request.response.write(
          textResponseOverride?.replaceAll('ALIAS', arg('--alias')) ??
              jsonEncode({
                'model': arg('--alias'),
                'choices': [
                  {
                    'index': 0,
                    'message': {'role': 'assistant', 'content': 'Hello.'},
                    'finish_reason': 'stop',
                  },
                ],
                'usage': {
                  'prompt_tokens': 4,
                  'completion_tokens': 2,
                  'total_tokens': 6,
                },
              }),
        );
      } else {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final questions = body['questions'] as Map;
        if (!questions.containsKey('council_choice')) {
          typedRequests.add(body);
          await holdDecision?.call(body);
          request.response.write(
            decisionResponseOverride?.replaceAll('ALIAS', arg('--alias')) ??
                jsonEncode({
                  'model': arg('--alias'),
                  'answers':
                      (failScore &&
                              questions.values.any(
                                (q) => q['type'] == 'score',
                              ) ||
                          failNoul &&
                              questions.values.any((q) => q['type'] == 'noul'))
                      ? {}
                      : typedAnswers(questions),
                  'usage': {'input_tokens': 10, 'output_tokens': 0},
                }),
          );
          await request.response.close();
          return;
        }
        decisionRequests++;
        final options = questions['council_choice']['criteria'] as Map;
        request.response.write(
          jsonEncode({
            'model': arg('--alias'),
            'answers': {
              'council_choice': {
                'type': 'choice',
                'confidence': 0.5,
                'choice': options.keys.last,
                'probabilities': {
                  options.keys.first: 0.25,
                  options.keys.last: invalidProbabilities ? 0.25 : 0.75,
                },
              },
            },
            'usage': {'input_tokens': 10, 'output_tokens': 0},
          }),
        );
      }
      await request.response.close();
    });
    return child!;
  }

  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    commandTimeouts.add((
      executable: executable,
      arguments: List.unmodifiable(arguments),
      timeout: timeout,
    ));
    if (arguments.singleOrNull == '--version') {
      versions++;
      if (versionFailure != null) throw versionFailure!;
      return versionResponse ??
          const EngineCommandResult(
            0,
            'version: 0.5.0-dev (build 11381, commit 836d57176)\nbuilt with AppleClang for Darwin arm64',
            '',
          );
    }
    final result = await Process.run(executable, arguments);
    return EngineCommandResult(
      result.exitCode,
      '${result.stdout}',
      '${result.stderr}',
    );
  }
}

class _Child implements EngineChild {
  _Child(
    this.server, {
    required this.pid,
    this.stopServer = true,
    this.nativeLog,
  });
  final String? nativeLog;
  final HttpServer server;
  final bool stopServer;
  final exited = Completer<int>();
  void Function()? onKill;
  @override
  final int pid;
  @override
  Future<int> get exitCode => exited.future;
  @override
  Stream<List<int>> get stdout => nativeLog == null
      ? const Stream.empty()
      : Stream.value(utf8.encode(nativeLog!));
  @override
  Stream<List<int>> get stderr => nativeLog == null
      ? const Stream.empty()
      : Stream.value(utf8.encode(nativeLog!));
  @override
  bool kill(ProcessSignal signal) {
    onKill?.call();
    final finished = stopServer
        ? server.close(force: true)
        : Future<void>.value();
    finished.then((_) {
      if (!exited.isCompleted) exited.complete(0);
    });
    return true;
  }
}

List<int> _archive() {
  final body = utf8.encode('server fixture');
  final header = Uint8List(512);
  void field(int offset, int length, String value) =>
      header.setRange(offset, offset + value.length, ascii.encode(value));
  field(0, 100, 'llama-b11381/llama-server');
  field(100, 8, '0000755\x00');
  field(108, 8, '0000000\x00');
  field(116, 8, '0000000\x00');
  field(124, 12, '${body.length.toRadixString(8).padLeft(11, '0')}\x00');
  field(136, 12, '00000000000\x00');
  header.fillRange(148, 156, 32);
  header[156] = 48;
  field(257, 6, 'ustar\x00');
  field(263, 2, '00');
  field(
    148,
    8,
    '${header.fold(0, (a, b) => a + b).toRadixString(8).padLeft(6, '0')}\x00 ',
  );
  return gzip.encode([
    ...header,
    ...body,
    ...List.filled((512 - body.length % 512) % 512 + 1024, 0),
  ]);
}
