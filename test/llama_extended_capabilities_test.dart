import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/gateway/chat_protocol.dart';
import 'package:ghost_model_deck/gateway/decision_protocol.dart';
import 'package:ghost_model_deck/gateway/embedding_protocol.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/gateway/jev_debug.dart';
import 'package:ghost_model_deck/storage/model_library.dart';

import 'fixtures/decision_gguf.dart';
import 'fixtures/engine_archive.dart';
import 'fixtures/typed_answers.dart';

void main() {
  test('source declaration routes any text model natively and preserves unsupported errors', () async {
    final harness = await _Harness.create(sourceSystemone: true);
    addTearDown(harness.close);
    final instance = await harness.engine.start(harness.asset.id);
    expect(harness.io.nativeTypedRequests, 0);
    expect(
      instance.capabilities,
      containsAll([
        LlamaCapability.textGeneration,
        LlamaCapability.choiceProbability,
        LlamaCapability.scoreProbability,
        LlamaCapability.noulScalar,
      ]),
    );
    expect(instance.typedEvidence, isEmpty);
    expect(
      instance.decisionSourceIdentity!['capability_origin'],
      'source_declaration',
    );
    expect(
      instance.decisionSourceIdentity!['requested_ref'],
      'feature/systemone',
    );
    expect(instance.maxDecisionConcurrentRequests, 2);
    await expectLater(
      harness.engine.decideBatch(
        instance.id,
        DecisionBatchRequest(
          state: 'state',
          questions: {
            'q': ChoiceQuestion(
              instructions: 'Pick.',
              options: {'a': 'A', 'b': 'B'},
            ),
          },
        ),
      ),
      throwsA(
        isA<LlamaRequestException>().having(
          (e) => e.message,
          'upstream error',
          contains('HTTP 404'),
        ),
      ),
    );
    expect(harness.io.nativeTypedRequests, 1);
    expect(harness.io.nativeTypedPaths, ['/v1/systemone']);
    expect(
      harness.engine.state.instances.single.status,
      LlamaInstanceStatus.ready,
    );
    expect(harness.engine.runtimeInstances.single.activeRequests, 0);
    expect(
      (await harness.engine.generateText(
        instance.id,
        TextRequest(prompt: 'Hi'),
      )).text,
      'Hello.',
    );
  });

  test(
    'source declaration can disable native JEV without changing text readiness',
    () async {
      final harness = await _Harness.create(sourceSystemone: false);
      addTearDown(harness.close);
      final instance = await harness.engine.start(harness.asset.id);
      expect(instance.capabilities, {LlamaCapability.textGeneration});
      expect(harness.io.nativeTypedRequests, 0);
      await expectLater(
        harness.engine.decideBatch(
          instance.id,
          DecisionBatchRequest(
            state: 'state',
            questions: {
              'q': ChoiceQuestion(
                instructions: 'Pick.',
                options: {'a': 'A', 'b': 'B'},
              ),
            },
          ),
        ),
        throwsA(
          isA<LlamaRequestException>().having(
            (e) => e.kind,
            'kind',
            DecisionFailureKind.notReady,
          ),
        ),
      );
      expect(harness.io.nativeTypedRequests, 0);
    },
  );

  test('normal startup does not attach a model readout or manufacture typed evidence', () async {
    final harness = await _Harness.create();
    addTearDown(harness.close);
    final instance = await harness.engine.start(harness.asset.id);
    expect(
      instance.capabilities,
      containsAll([
        LlamaCapability.textGeneration,
        LlamaCapability.choiceProbability,
        LlamaCapability.scoreProbability,
        LlamaCapability.noulScalar,
      ]),
    );
    expect(instance.typedEvidence, isEmpty);
    expect(harness.io.nativeTypedRequests, 0);
    expect(harness.io.textRequests, 0);
    expect(instance.decisionEndpoint, instance.endpoint);
    expect(instance.decisionPid, instance.pid);
    expect(instance.decisionSourceIdentity!['generation'], instance.generation);
    expect(
      instance.decisionSourceIdentity!['native_endpoint'],
      instance.endpoint.toString(),
    );
    expect(instance.maxDecisionConcurrentRequests, 2);
    expect(
      harness.engine.runtimeInstances.single.capacity!.contextPerSlot,
      262144,
    );
    await expectLater(
      harness.engine.decideBatch(
        instance.id,
        DecisionBatchRequest(
          state: 'A change is requested.',
          questions: {
            'choice': ChoiceQuestion(
              instructions: 'Pick.',
              options: {'no': 'No', 'yes': 'Yes'},
            ),
            'score': ScoreQuestion(
              instructions: 'Rate.',
              levels: ['No', 'Yes'],
            ),
            'noul': NoulQuestion(
              instructions: 'Change?',
              falseText: 'No',
              trueText: 'Yes',
            ),
          },
        ),
      ),
      throwsA(
        isA<LlamaRequestException>().having(
          (error) => error.message,
          'real error',
          contains('HTTP 404'),
        ),
      ),
    );
    expect(harness.io.nativeTypedRequests, 1);
    expect(
      (await harness.engine.generateText(
        instance.id,
        TextRequest(prompt: 'Hi'),
      )).text,
      'Hello.',
    );
    await harness.engine.stop(instance.id);
    expect(harness.io.child!.ended.isCompleted, isTrue);
    expect(harness.engine.runtimeInstances.single.capacity, isNull);
    expect(harness.engine.runtimeInstances.single.capabilities, isEmpty);
  });

  test('explicit native Chinese decisions use UTF8 Content-Length without startup probes', () async {
    final harness = await _Harness.create();
    addTearDown(harness.close);
    harness.io.successfulNativeTyped = true;
    harness.io.requireContentLength = true;
    final instance = await harness.engine.start(harness.asset.id);
    expect(harness.io.nativeTypedWire, isEmpty);
    final trace = DecisionIOTrace();
    final result = await harness.engine.decideBatch(
      instance.id,
      DecisionBatchRequest(
        state: {'请求': '请把蓝色背景改成绿色 😀'},
        questions: {
          '中文判断': ChoiceQuestion(
            instructions: '请选择满足用户请求的操作。',
            options: {'保留': '保持当前状态', '修改': '应用变更 😀'},
          ),
        },
      ),
      ioTrace: trace,
    );
    expect(result.answers, hasLength(1));
    final frame = harness.io.nativeTypedWire.single;
    final text = frame['text'] as String;
    final bytes = frame['bytes'] as List<int>;
    expect(text, contains('请把蓝色背景改成绿色'));
    expect(bytes.length, greaterThan(text.length));
    expect(frame['length'], bytes.length);
    expect(bytes, utf8.encode(text));
    expect(frame['transfer'], isNull);
    expect(trace.toJson()['request_body'], text);
    expect(trace.toJson()['http_status'], 200);
  });

  test(
    'native exit revokes declared interfaces without starting a readout',
    () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      final instance = await harness.engine.start(harness.asset.id);
      final failed = harness.engine.changes.firstWhere(
        (state) => state.instances.any(
          (value) =>
              value.id == instance.id &&
              value.status == LlamaInstanceStatus.failed,
        ),
      );
      await harness.io.child!.exitUnexpectedly(17);
      await failed.timeout(const Duration(seconds: 5));
      expect(harness.io.child!.ended.isCompleted, isTrue);
      expect(harness.engine.runtimeInstances.single.capabilities, isEmpty);
      expect(harness.engine.runtimeInstances.single.capacity, isNull);
      await expectLater(
        harness.engine.decideBatch(
          instance.id,
          DecisionBatchRequest(
            state: 'state',
            questions: {
              'q': ChoiceQuestion(
                instructions: 'pick',
                options: {'a': 'a', 'b': 'b'},
              ),
            },
          ),
        ),
        throwsA(isA<LlamaRequestException>()),
      );
    },
  );

  test('failed native shutdown retains its residual owner until explicit stop succeeds', () async {
    final harness = await _Harness.create();
    addTearDown(harness.close);
    final instance = await harness.engine.start(harness.asset.id);
    harness.io.child!.remainingKillFailures = 1;
    await expectLater(
      harness.engine.stop(instance.id),
      throwsA(isA<StateError>()),
    );
    final residual = harness.engine.runtimeInstances.single;
    expect(residual.status, RuntimeInstanceStatus.failed);
    expect(residual.hasLiveProcess, isTrue);
    expect(residual.acceptingRequests, isFalse);
    expect(residual.capabilities, isEmpty);
    expect(residual.capacity, isNull);
    expect(residual.error, contains('native stop denied'));
    await expectLater(
      harness.library.prepareDeletion([harness.asset.id]),
      throwsA(isA<LibraryException>()),
    );
    await harness.engine.stop(instance.id);
    expect(harness.io.child!.ended.isCompleted, isTrue);
    expect(harness.engine.hasLiveInstances, isFalse);
    expect(
      harness.engine.runtimeInstances.single.status,
      RuntimeInstanceStatus.stopped,
    );
    expect(
      (await harness.library.prepareDeletion([harness.asset.id])).files,
      isNotEmpty,
    );
  });

  for (final failedCleanup in [false, true]) {
    test(
      'native identity failure before readiness retains ${failedCleanup ? 'failed' : 'normal'} cleanup ownership',
      () async {
        final harness = await _Harness.create();
        addTearDown(harness.close);
        harness.io.invalidIdentity = true;
        harness.io.identityRequested = Completer<void>();
        harness.io.identityRelease = Completer<void>();
        final start = harness.engine.start(harness.asset.id);
        Object? startupError;
        final rejected = expectLater(
          start,
          throwsA(
            predicate((Object error) {
              startupError = error;
              return true;
            }),
          ),
        );
        await harness.io.identityRequested!.future.timeout(
          const Duration(seconds: 5),
        );
        harness.io.child!.remainingKillFailures = failedCleanup ? 2 : 0;
        harness.io.identityRelease!.complete();
        await rejected;
        final instance = harness.engine.runtimeInstances.single;
        expect(instance.status, RuntimeInstanceStatus.failed);
        expect(instance.acceptingRequests, isFalse);
        expect(instance.capabilities, isEmpty);
        expect(instance.capacity, isNull);
        expect(harness.io.nativeTypedRequests, 0);
        expect(harness.io.textRequests, 0);
        if (failedCleanup) {
          expect(harness.io.child!.ended.isCompleted, isFalse);
          expect(instance.hasLiveProcess, isTrue);
          expect(startupError.toString(), contains('native stop denied'));
          await expectLater(
            harness.library.prepareDeletion([harness.asset.id]),
            throwsA(isA<LibraryException>()),
          );
          harness.io.child!.remainingKillFailures = 0;
        } else {
          expect(harness.io.child!.ended.isCompleted, isTrue);
          expect(harness.engine.hasLiveInstances, isFalse);
        }
        await harness.engine.stop(instance.id);
        expect(harness.engine.hasLiveInstances, isFalse);
        expect(
          (await harness.library.prepareDeletion([harness.asset.id])).files,
          isNotEmpty,
        );
      },
    );

    test(
      'native failure after readiness retains ${failedCleanup ? 'failed' : 'normal'} cleanup ownership',
      () async {
        final harness = await _Harness.create();
        addTearDown(harness.close);
        final instance = await harness.engine.start(harness.asset.id);
        if (failedCleanup) {
          harness.io.child!.remainingKillFailures = 1;
          await expectLater(
            harness.engine.stop(instance.id),
            throwsA(isA<StateError>()),
          );
        } else {
          final failed = harness.engine.changes.firstWhere(
            (state) =>
                state.instances.single.status == LlamaInstanceStatus.failed,
          );
          await harness.io.child!.exitUnexpectedly(17);
          await failed.timeout(const Duration(seconds: 5));
        }
        final observed = harness.engine.runtimeInstances.single;
        expect(observed.status, RuntimeInstanceStatus.failed);
        expect(observed.acceptingRequests, isFalse);
        expect(observed.capabilities, isEmpty);
        expect(observed.capacity, isNull);
        if (failedCleanup) {
          expect(observed.hasLiveProcess, isTrue);
          expect(harness.engine.hasLiveInstances, isTrue);
          await expectLater(
            harness.library.prepareDeletion([harness.asset.id]),
            throwsA(isA<LibraryException>()),
          );
        } else {
          expect(harness.io.child!.ended.isCompleted, isTrue);
        }
        await harness.engine.stop(instance.id);
        expect(harness.engine.hasLiveInstances, isFalse);
        expect(
          (await harness.library.prepareDeletion([harness.asset.id])).files,
          isNotEmpty,
        );
      },
    );
  }

  test('typed proofs are explicit and malformed score results do not become startup evidence', () async {
    final harness = await _Harness.create();
    addTearDown(harness.close);
    harness.io.successfulNativeTyped = true;
    harness.io.rejectScore = true;
    final instance = await harness.engine.start(harness.asset.id);
    expect(harness.io.nativeTypedRequests, 0);
    expect(instance.typedEvidence, isEmpty);
    await expectLater(
      harness.engine.decideBatch(
        instance.id,
        DecisionBatchRequest(
          state: 'state',
          questions: {
            'rank': ScoreQuestion(
              instructions: 'Rate.',
              levels: ['Low', 'High'],
            ),
          },
        ),
      ),
      throwsA(
        isA<LlamaRequestException>().having(
          (error) => error.kind,
          'kind',
          DecisionFailureKind.invalidResponse,
        ),
      ),
    );
    expect(harness.io.nativeTypedRequests, 1);
    expect(
      harness.engine.runtimeInstances.single.status,
      RuntimeInstanceStatus.ready,
    );
    expect(harness.engine.state.instances.single.typedEvidence, isEmpty);
    expect(
      (await harness.engine.generateText(
        instance.id,
        TextRequest(prompt: 'Hi'),
      )).text,
      'Hello.',
    );
    await harness.engine.stop(instance.id);
    expect(harness.io.child!.ended.isCompleted, isTrue);
    expect(harness.engine.runtimeInstances.single.capabilities, isEmpty);
  });

  test(
    'embedding is proven separately and uses the actual loaded capacity',
    () async {
      final harness = await _Harness.create(embedding: true);
      addTearDown(harness.close);
      final preview = await harness.engine.previewLaunch(harness.asset.id);
      expect(preview.arguments, contains('--embedding'));
      final instance = await harness.engine.start(harness.asset.id);
      expect(harness.io.arguments, contains('--embedding'));
      expect(instance.capabilities, {LlamaCapability.embeddings});
      expect(harness.io.textRequests, 0);
      final observed = harness.engine.runtimeInstances.single;
      expect(observed.capabilities, {RuntimeCapability.embeddings});
      expect(observed.capacity!.contextPerSlot, 262144);
      expect(observed.capacity!.slotCount, 2);
      final result = await harness.engine.generateEmbeddings(
        instance.id,
        EmbeddingRequest.fromJson({
          'model': 'public-embedding',
          'input': ['first', 'second'],
        }),
      );
      expect(result.vectors, [
        [0.6, 0.8],
        [0.6, 0.8],
      ]);
      expect(result.model, instance.id);
      expect(result.usage['prompt_tokens'], 4);
      await expectLater(
        harness.engine.generateText(instance.id, TextRequest(prompt: 'Hi')),
        throwsA(isA<LlamaRequestException>()),
      );
      await harness.engine.stop(instance.id);
      expect(harness.engine.runtimeInstances.single.capacity, isNull);
    },
  );

  test('invalid explicit embedding response remains a failure without an automatic probe', () async {
    final harness = await _Harness.create(
      embedding: true,
      invalidEmbedding: true,
    );
    addTearDown(harness.close);
    final instance = await harness.engine.start(harness.asset.id);
    expect(instance.capabilities, {LlamaCapability.embeddings});
    expect(harness.io.embeddingRequests, 0);
    await expectLater(
      harness.engine.generateEmbeddings(
        instance.id,
        EmbeddingRequest.fromJson({
          'model': 'public-embedding',
          'input': 'test',
        }),
      ),
      throwsA(
        isA<LlamaRequestException>().having(
          (error) => error.kind,
          'kind',
          DecisionFailureKind.invalidResponse,
        ),
      ),
    );
    expect(harness.io.embeddingRequests, 1);
    expect(
      harness.engine.runtimeInstances.single.status,
      RuntimeInstanceStatus.ready,
    );
    expect(harness.io.textRequests, 0);
    await harness.engine.stop(instance.id);
    expect(harness.engine.runtimeInstances.single.capabilities, isEmpty);
    expect(harness.io.child!.ended.isCompleted, isTrue);
  });
}

class _Harness {
  _Harness(this.root, this.library, this.asset, this.io, this.engine);
  final Directory root;
  final ModelLibrary library;
  final LibraryArtifact asset;
  final _NativeIO io;
  final LlamaEngine engine;

  static Future<_Harness> create({
    bool? sourceSystemone,
    bool embedding = false,
    bool invalidEmbedding = false,
  }) async {
    final root = await Directory.systemTemp.createTemp(
      'gmd-llama-capabilities-',
    );
    final library = ModelLibrary();
    final models = Directory('${root.path}/models');
    if (embedding) {
      await writeEmbeddingGguf(models);
    } else {
      await writeDecisionKev(models, ordinaryChat: true);
    }
    final asset = (await library.scan(models, verifyFiles: true)).single;
    final bytes = engineArchive(artifactTag: 'b11381');
    final archive = await File('${root.path}/engine.tgz').writeAsBytes(bytes);
    final io = _NativeIO(invalidEmbedding);
    late _Harness harness;
    final engine = LlamaEngine(
      sourceBuild: sourceSystemone == null
          ? null
          : {
              'source': 'https://github.com/example/llama.cpp',
              'requested_ref': 'feature/systemone',
              'commit': 'ffffffffffffffffffffffffffffffffffffffff',
              'supports_systemone': sourceSystemone,
            },
      library: library,
      installationDirectory: Directory('${root.path}/engines'),
      io: io,
      release: LlamaRelease(
        tag: 'b11381',
        artifactTag: 'b11381',
        expectedBuild: 11381,
        expectedBinaryVersion: '0.5.0-dev',
        commit: '836d57176',
        url: Uri.parse('https://example.invalid/fixture'),
        sha256: sha256.convert(bytes).toString(),
        sizeBytes: bytes.length,
      ),
    );
    harness = _Harness(root, library, asset, io, engine);
    await engine.install(verifiedArchive: archive);
    return harness;
  }

  Future<void> close() async {
    io.child?.remainingKillFailures = 0;
    await engine.stopManaged();
    engine.close();
    library.close();
    await root.delete(recursive: true);
  }
}

class _NativeIO implements EngineProcessIO {
  _NativeIO(this.invalidEmbedding);
  final bool invalidEmbedding;
  _NativeChild? child;
  List<String> arguments = [];
  int textRequests = 0;
  int nativeTypedRequests = 0;
  int embeddingRequests = 0;
  bool successfulNativeTyped = false;
  bool rejectScore = false;
  bool requireContentLength = false;
  bool invalidIdentity = false;
  Completer<void>? identityRequested;
  Completer<void>? identityRelease;
  final nativeTypedWire = <Map<String, Object?>>[];
  final nativeTypedPaths = <String>[];
  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    if (arguments.singleOrNull == '--version') {
      return const EngineCommandResult(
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

  @override
  Future<EngineChild> start(String executable, List<String> arguments) async {
    this.arguments = arguments;
    String arg(String name) => arguments[arguments.indexOf(name) + 1];
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      int.parse(arg('--port')),
    );
    child = _NativeChild(server);
    server.listen((request) async {
      if (request.uri.path == '/health') {
        request.response.write('{"status":"ok"}');
      } else if (request.uri.path == '/props') {
        if (identityRequested != null && !identityRequested!.isCompleted) {
          identityRequested!.complete();
        }
        await identityRelease?.future;
        request.response.write(
          jsonEncode({
            'model_alias': invalidIdentity ? 'foreign-model' : arg('--alias'),
            'model_path': arg('--model'),
            'default_generation_settings': {'n_ctx': 262144},
            'total_slots': 2,
          }),
        );
      } else if (request.uri.path == '/v1/chat/completions') {
        textRequests++;
        request.response.write(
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
      } else if (request.uri.path == '/v1/embeddings') {
        embeddingRequests++;
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body['model'], arg('--alias'));
        final raw = body['input'];
        final count = raw is List ? raw.length : 1;
        request.response.write(
          jsonEncode({
            'model': arg('--alias'),
            'object': 'list',
            'data': [
              for (var i = 0; i < count; i++)
                {
                  'index': i,
                  'object': 'embedding',
                  'embedding': invalidEmbedding ? [] : [0.6, 0.8],
                },
            ],
            'usage': {'prompt_tokens': 4, 'total_tokens': 4},
          }),
        );
      } else {
        nativeTypedRequests++;
        nativeTypedPaths.add(request.uri.path);
        if (!successfulNativeTyped) {
          request.response.statusCode = 404;
        } else {
          final bytes = await request.fold<List<int>>(
            [],
            (all, chunk) => all..addAll(chunk),
          );
          final text = utf8.decode(bytes);
          final transfer = request.headers.value(
            HttpHeaders.transferEncodingHeader,
          );
          nativeTypedWire.add({
            'text': text,
            'bytes': bytes,
            'length': request.headers.contentLength,
            'transfer': transfer,
          });
          if (requireContentLength &&
              (request.headers.contentLength != bytes.length ||
                  transfer != null)) {
            request.response.statusCode = 411;
          } else {
            final body = jsonDecode(text) as Map;
            expect(body['model'], arg('--alias'));
            final questions = body['questions'] as Map;
            request.response.write(
              jsonEncode({
                'model': arg('--alias'),
                'answers':
                    rejectScore &&
                        questions.values.any((q) => q['type'] == 'score')
                    ? {}
                    : typedAnswers(questions),
                'usage': {'input_tokens': 4, 'output_tokens': 0},
              }),
            );
          }
        }
      }
      await request.response.close();
    });
    return child!;
  }
}

class _NativeChild implements EngineChild {
  _NativeChild(this.server);
  final HttpServer server;
  int remainingKillFailures = 0;
  final ended = Completer<int>();
  @override
  int get pid => 18476;
  @override
  Future<int> get exitCode => ended.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  Future<void> exitUnexpectedly(int code) async {
    await server.close(force: true);
    if (!ended.isCompleted) ended.complete(code);
  }

  @override
  bool kill(ProcessSignal signal) {
    if (remainingKillFailures > 0) {
      remainingKillFailures--;
      throw StateError('native stop denied');
    }
    server.close(force: true).then((_) {
      if (!ended.isCompleted) ended.complete(0);
    });
    return true;
  }
}
