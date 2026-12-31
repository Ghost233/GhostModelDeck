import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/ane_cache.dart';
import 'package:ghost_model_deck/engines/ane_progress.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/ui/ane_cache_dialog.dart';
import 'package:ghost_model_deck/ui/instances_page.dart';
import 'package:ghost_model_deck/ui/library_page.dart';

import 'fixtures/decision_gguf.dart';

class _ScriptedChild implements EngineChild {
  _ScriptedChild({
    required this.pid,
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    required this.onKill,
  });

  @override
  final int pid;
  @override
  final Future<int> exitCode;
  @override
  final Stream<List<int>> stdout;
  @override
  final Stream<List<int>> stderr;
  final bool Function(ProcessSignal signal) onKill;

  @override
  bool kill(ProcessSignal signal) => onKill(signal);
}

class _RecordedInvocation {
  _RecordedInvocation(this.executable, this.arguments);
  final String executable;
  final List<String> arguments;
}

class _FakeAneIO implements EngineProcessIO {
  _FakeAneIO({this.handler});

  final String versionOutput = 'ghost-ane-embed 0.2.0';
  final String helpOutput =
      '--coreai-cache status|prepare|rebuild|clear --model --ctx-size';
  final Future<EngineChild> Function(
    int pid,
    String executable,
    List<String> arguments,
  )?
  handler;

  final calls = <_RecordedInvocation>[];
  final killedSignals = <ProcessSignal>[];
  int _nextPid = 1000;

  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    calls.add(_RecordedInvocation(executable, List.of(arguments)));
    if (executable == '/usr/bin/file') {
      return const EngineCommandResult(0, 'Mach-O 64-bit executable arm64', '');
    }
    if (arguments.length == 1 && arguments.single == '--version') {
      return EngineCommandResult(0, versionOutput, '');
    }
    if (arguments.length == 1 && arguments.single == '--help') {
      return EngineCommandResult(0, helpOutput, '');
    }
    return const EngineCommandResult(1, '', 'unexpected run call');
  }

  @override
  Future<EngineChild> start(String executable, List<String> arguments) async {
    calls.add(_RecordedInvocation(executable, List.of(arguments)));
    final pid = _nextPid++;
    if (handler != null) {
      return handler!(pid, executable, arguments);
    }
    return instantChild(
      pid: pid,
      exitCode: 0,
      stdout: jsonEncode({
        'supported': true,
        'buckets': [
          {
            'tokens': 64,
            'state': 'cached',
            'bytes': 4096,
            'compiled_at': '2026-12-30T10:00:00Z',
            'compile_ms': 1200,
          },
          {'tokens': 8192, 'state': 'missing'},
        ],
      }),
      onKill: (signal) {
        killedSignals.add(signal);
        return true;
      },
    );
  }
}

EngineChild instantChild({
  int pid = 1,
  int exitCode = 0,
  String stdout = '',
  String stderr = '',
  bool Function(ProcessSignal signal)? onKill,
}) => _ScriptedChild(
  pid: pid,
  exitCode: Future.value(exitCode),
  stdout: Stream.value(utf8.encode(stdout)),
  stderr: Stream.value(utf8.encode(stderr)),
  onKill: onKill ?? (_) => true,
);

Future<
  ({
    Directory root,
    File modelFile,
    File fakeBin,
    ModelLibrary library,
    LibraryArtifact asset,
    ModelUseRegistry useRegistry,
    EngineCatalog catalog,
    LaunchInstances instances,
    EngineRegistration registration,
  })
>
_createHarness(_FakeAneIO io) async {
  final root = await Directory.systemTemp.createTemp('gmd-ane-cache-test-');
  final modelsDir = Directory('${root.path}/models');
  final modelFile = await writeEmbeddingGguf(modelsDir);
  final library = ModelLibrary();
  final asset = (await library.scan(modelsDir, verifyFiles: true)).single;
  final binDir = await Directory('${root.path}/bin').create(recursive: true);
  final fakeBin = await File('${binDir.path}/ghost-ane-embed')
      .writeAsString('#!/bin/sh\nexit 0\n');
  await Process.run('/bin/chmod', ['+x', fakeBin.path]);
  final useRegistry = ModelUseRegistry(library);
  final official = LlamaEngine(
    library: library,
    installationDirectory: Directory('${root.path}/official-llama'),
    io: io,
    useRegistry: useRegistry,
  );
  final catalog = EngineCatalog(
    library: library,
    officialEngine: official,
    useRegistry: useRegistry,
    registryFile: File('${root.path}/engines.json'),
    io: io,
  );
  // Verify directory linking resolves ghost-ane-embed inside the directory.
  final registration = await catalog.link(binDir.path);
  final instances = LaunchInstances(
    catalog: catalog,
    file: File('${root.path}/instances.json'),
  );
  await instances.load();
  return (
    root: root,
    modelFile: modelFile,
    fakeBin: fakeBin,
    library: library,
    asset: asset,
    useRegistry: useRegistry,
    catalog: catalog,
    instances: instances,
    registration: registration,
  );
}

Future<void> _settleAsync(WidgetTester tester, {int frames = 30}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 16));
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _PreparingRuntime extends Fake implements EngineRuntime {
  @override
  List<RuntimeInstance> runtimeInstances = [];
}

void main() {
  testWidgets('实例页显示长时间设备编译并在就绪后移除进度', (tester) async {
    tester.view.physicalSize = const Size(1060, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final h = (await tester.runAsync(() => _createHarness(_FakeAneIO())))!;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await h.instances.close();
        h.catalog.close();
        h.library.close();
        await h.root.delete(recursive: true);
      });
    });
    final saved = (await tester.runAsync(
      () => h.instances.save(
        name: 'EmbeddingGemma 2 · ANE',
        artifactId: h.asset.id,
        engineId: h.registration.id,
        configuration: EngineLaunchConfiguration(
          family: EngineFamily.ghostAneEmbed,
          argumentText: '--ctx-size 8192',
        ),
      ),
    ))!;
    final runtime = _PreparingRuntime();
    const phase = 'Core AI 设备编译 · 第 7/7 档 · 8192 tokens';
    final progress = AneProgress(8192)
      ..observe(
        'ghost-ane-embed: coreai prepare: specializing bucket=8192 bytes=299264616',
        DateTime.now(),
      );
    runtime.runtimeInstances = [
      RuntimeInstance(
        id: 'ane',
        artifactId: h.asset.id,
        launchInstanceId: saved.id,
        status: RuntimeInstanceStatus.initializing,
        generation: 1,
        activeRequests: 0,
        acceptingRequests: false,
        hasLiveProcess: true,
        capabilities: const {},
        startupProgress: phase,
        aneProgress: progress,
        preparationStartedAt: DateTime.now().subtract(
          const Duration(minutes: 37, seconds: 12),
        ),
      ),
    ];
    Future<void> show() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: const EdgeInsets.all(20),
              child: InstancesPage(instances: h.instances, runtimes: [runtime]),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
    }

    await show();
    expect(find.text(phase), findsOneWidget);
    expect(find.textContaining('已等待 37 分'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      isNull,
    );
    expect(find.text('本地缓存待核实'), findsOneWidget);
    progress.cacheBytes = 4248288848;
    for (final n in progress.buckets) {
      progress.weights[n] = 120000;
    }
    final now = DateTime.now();
    progress.activity.update({1: 1}, now.subtract(const Duration(seconds: 2)));
    progress.activity.update({1: 2}, now);
    await tester.pump(const Duration(milliseconds: 50));
    await show();
    expect(find.text('本地缓存 3.96 GiB'), findsOneWidget);
    expect(find.textContaining('预计还需'), findsOneWidget);
    expect(find.textContaining('CPU 50.0%'), findsOneWidget);
    runtime.runtimeInstances = [];
    await show();
    expect(find.text(phase), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });
  group('ane_cache protocol and parsing', () {
    test('builds valid CLI arguments and rejects invalid inputs', () {
      expect(
        buildAneCacheArguments(
          action: AneCacheAction.status,
          modelPath: '/models/embed.gguf',
        ),
        [
          '--coreai-cache',
          'status',
          '--model',
          '/models/embed.gguf',
          '--ctx-size',
          '8192',
        ],
      );
      expect(
        () => buildAneCacheArguments(
          action: AneCacheAction.prepare,
          modelPath: 'relative/embed.gguf',
        ),
        throwsA(isA<AneCacheException>()),
      );
      expect(
        () => buildAneCacheArguments(
          action: AneCacheAction.prepare,
          modelPath: '/models/wemm',
        ),
        throwsA(isA<AneCacheException>()),
      );
      expect(
        () => buildAneCacheArguments(
          action: AneCacheAction.clear,
          modelPath: '/models/embed.gguf',
          ctxSize: 0,
        ),
        throwsA(isA<AneCacheException>()),
      );
    });

    test(
      'parses last-line JSON, preserves unknown fields and partial bytes',
      () {
        final snapshot = parseAneCacheOutput(
          'log noise line\n'
          '{"supported":true,"buckets":['
          '{"tokens":8192,"state":"mystery","bytes":-5,"compile_ms":-1,"compiled_at":"not-rfc3339"},'
          '{"tokens":64,"state":"cached","bytes":2048,"compiled_at":"2026-12-30T10:00:00Z","compile_ms":1200.4},'
          '{"tokens":512,"state":"invalid"}'
          ']}\n   \n',
          ctxSize: 8192,
          action: AneCacheAction.status,
        );
        expect(snapshot.supported, isTrue);
        expect(snapshot.buckets.map((b) => b.tokens), [64, 512, 8192]);
        expect(snapshot.buckets[0].state, AneCacheBucketState.cached);
        expect(snapshot.buckets[0].bytes, 2048);
        expect(snapshot.buckets[0].compiledAt, isNotNull);
        expect(snapshot.buckets[0].compileMs, 1200);
        expect(snapshot.buckets[1].state, AneCacheBucketState.invalid);
        expect(snapshot.buckets[1].bytes, isNull);
        expect(snapshot.buckets[2].state, AneCacheBucketState.unknown);
        expect(snapshot.buckets[2].bytes, isNull);
        expect(snapshot.buckets[2].compileMs, isNull);
        expect(snapshot.buckets[2].compiledAt, isNull);
        expect(snapshot.verifiedBytes, 2048);
        expect(snapshot.hasPartialBytes, isTrue);
        expect(snapshot.hasCompleteBytes, isFalse);
        expect(snapshot.unknownByteBucketCount, 2);
      },
    );

    test('returns null verifiedBytes when all bucket bytes are omitted', () {
      final snapshot = parseAneCacheOutput(
        jsonEncode({
          'supported': true,
          'buckets': [
            {'tokens': 64, 'state': 'cached'},
            {'tokens': 8192, 'state': 'missing'},
          ],
        }),
        ctxSize: 8192,
      );
      expect(snapshot.verifiedBytes, isNull);
      expect(snapshot.hasPartialBytes, isFalse);
      expect(snapshot.hasCompleteBytes, isFalse);
    });

    test('handles supported:false, malformed JSON, and duplicate tokens', () {
      final unsupported = parseAneCacheOutput(
        '{"supported":false}',
        ctxSize: 8192,
      );
      expect(unsupported.supported, isFalse);
      expect(unsupported.buckets, isEmpty);
      expect(
        () => parseAneCacheOutput('not json', ctxSize: 8192),
        throwsA(isA<AneCacheException>()),
      );
      expect(
        () => parseAneCacheOutput(
          '{"supported":true,"buckets":[{"tokens":64,"state":"cached"},{"tokens":64,"state":"missing"}]}',
          ctxSize: 8192,
        ),
        throwsA(isA<AneCacheException>()),
      );
      expect(
        () => parseAneCacheOutput('{"supported":true}', ctxSize: 8192),
        throwsA(isA<AneCacheException>()),
      );
    });

    test('distinguishes legacy unsupported CLI from runtime failure', () {
      expect(
        isUnsupportedAneCacheFailure('', 'unknown option: --coreai-cache'),
        isTrue,
      );
      expect(isUnsupportedAneCacheFailure('{"supported":false}', ''), isTrue);
      expect(
        isUnsupportedAneCacheFailure(
          '',
          'coreai-cache: invalid argument: ctx-size',
        ),
        isFalse,
      );
      expect(
        isUnsupportedAneCacheFailure('', 'model not supported by backend'),
        isFalse,
      );
    });

    test(
      'redacts stderr progress, supports cancellation and timeout',
      () async {
        final lines = <String>[];
        final io = _FakeAneIO(
          handler: (pid, executable, args) async {
            return instantChild(
              pid: pid,
              stdout: '{"supported":true,"buckets":[]}',
              stderr: '\x1B[32mAuthorization: Bearer secret-token-123\x1B[0m\nprogress 1/2\n',
            );
          },
        );
        await runAneCacheCommand(
          io: io,
          executablePath: '/bin/ghost-ane-embed',
          action: AneCacheAction.prepare,
          modelPath: '/models/a.gguf',
          onProgressLine: lines.add,
        );
        expect(lines.length, 2);
        expect(lines.first, isNot(contains('secret-token-123')));
        expect(lines.first, isNot(contains('\x1B')));
        expect(lines.last, 'progress 1/2');
        expect(
          redactAneCacheLine('Bearer bare-secret-999'),
          'Bearer [redacted]',
        );
        expect(redactAneCacheLine('api_key=sk-123456'), 'api_key=[redacted]');
        expect(defaultTimeoutForAneCacheAction(AneCacheAction.prepare), isNull);
        expect(defaultTimeoutForAneCacheAction(AneCacheAction.rebuild), isNull);
        expect(
          defaultTimeoutForAneCacheAction(AneCacheAction.status),
          isNotNull,
        );
        expect(
          defaultTimeoutForAneCacheAction(AneCacheAction.clear),
          isNotNull,
        );
        final missingConverterIO = _FakeAneIO(
          handler: (pid, executable, args) async => instantChild(
            pid: pid,
            exitCode: 1,
            stderr: 'error: missing converter for gemma-embedding2',
          ),
        );
        await expectLater(
          runAneCacheCommand(
            io: missingConverterIO,
            executablePath: '/bin/ghost-ane-embed',
            action: AneCacheAction.prepare,
            modelPath: '/models/a.gguf',
          ),
          throwsA(
            isA<AneCacheException>().having(
              (e) => e.message,
              'message',
              contains('缺少转换器'),
            ),
          ),
        );

        // Cancellation terminates child cleanly.
        final exitCompleter = Completer<int>();
        final stdoutController = StreamController<List<int>>();
        final stderrController = StreamController<List<int>>();
        final cancelToken = AneCacheCancellationToken();
        late final _FakeAneIO cancelIO;
        cancelIO = _FakeAneIO(
          handler: (pid, executable, args) async => _ScriptedChild(
            pid: pid,
            exitCode: exitCompleter.future,
            stdout: stdoutController.stream,
            stderr: stderrController.stream,
            onKill: (signal) {
              cancelIO.killedSignals.add(signal);
              if (!exitCompleter.isCompleted) exitCompleter.complete(-15);
              unawaited(stdoutController.close());
              unawaited(stderrController.close());
              return true;
            },
          ),
        );
        final pending = runAneCacheCommand(
          io: cancelIO,
          executablePath: '/bin/ghost-ane-embed',
          action: AneCacheAction.rebuild,
          modelPath: '/models/a.gguf',
          cancellation: cancelToken,
        );
        await Future<void>.delayed(const Duration(milliseconds: 10));
        cancelToken.cancel();
        await expectLater(pending, throwsA(isA<AneCacheCommandCancelled>()));
        expect(cancelIO.killedSignals, contains(ProcessSignal.sigterm));

        // Timeout terminates child and reports AneCacheException.
        final timeoutExit = Completer<int>();
        final timeoutOut = StreamController<List<int>>();
        final timeoutErr = StreamController<List<int>>();
        late final _FakeAneIO timeoutIO;
        timeoutIO = _FakeAneIO(
          handler: (pid, executable, args) async => _ScriptedChild(
            pid: pid,
            exitCode: timeoutExit.future,
            stdout: timeoutOut.stream,
            stderr: timeoutErr.stream,
            onKill: (signal) {
              timeoutIO.killedSignals.add(signal);
              if (!timeoutExit.isCompleted) timeoutExit.complete(-15);
              unawaited(timeoutOut.close());
              unawaited(timeoutErr.close());
              return true;
            },
          ),
        );
        await expectLater(
          runAneCacheCommand(
            io: timeoutIO,
            executablePath: '/bin/ghost-ane-embed',
            action: AneCacheAction.status,
            modelPath: '/models/a.gguf',
            timeout: const Duration(milliseconds: 40),
          ),
          throwsA(isA<AneCacheException>()),
        );
        expect(timeoutIO.killedSignals, contains(ProcessSignal.sigterm));
      },
    );
  });

  group('AneCacheController guards and uninstall business path', () {
    test('blocks mutating actions while running and allows status', () async {
      var running = true;
      final io = _FakeAneIO();
      final controller = AneCacheController(
        engine: AneCacheEngineOption(
          id: 'ane-1',
          name: 'GhostAneEmbed',
          executablePath: '/bin/ghost-ane-embed',
          io: io,
        ),
        modelPath: '/models/embed.gguf',
        hasLiveInstances: () => running,
        referencingInstanceCount: () => 2,
      );
      try {
        final status = await controller.runAction(AneCacheAction.status);
        expect(status?.supported, isTrue);
        expect(io.calls, hasLength(1));

        for (final action in [
          AneCacheAction.prepare,
          AneCacheAction.rebuild,
          AneCacheAction.clear,
        ]) {
          await expectLater(
            controller.runAction(action),
            throwsA(isA<AneCacheException>()),
          );
        }
        expect(io.calls, hasLength(1));

        running = false;
        await expectLater(
          controller.runAction(AneCacheAction.clear, onlyIfUnreferenced: true),
          throwsA(isA<AneCacheException>()),
        );
        expect(io.calls, hasLength(1));
      } finally {
        controller.dispose();
      }
    });

    test(
      'uninstall helper enforces explicit opt-in, references, and order',
      () async {
        final events = <String>[];
        final io = _FakeAneIO(
          handler: (pid, executable, args) async {
            if (args.contains('clear')) {
              final modelIdx = args.indexOf('--model') + 1;
              final exists = await File(args[modelIdx]).exists();
              events.add('clear:exists=$exists');
            }
            return instantChild(
              pid: pid,
              stdout: '{"supported":true,"buckets":[]}',
            );
          },
        );
        final h = await _createHarness(io);
        try {
          // clearCache=false never invokes CLI clear.
          final skipped = await clearUnreferencedAneCacheForDeletion(
            catalog: h.catalog,
            artifactIds: [h.asset.id],
            clearCache: false,
            instances: h.instances,
          );
          expect(skipped.attempted, isFalse);
          expect(events, isEmpty);

          // Missing instances list skips clearing safely.
          final noRefsInfo = await clearUnreferencedAneCacheForDeletion(
            catalog: h.catalog,
            artifactIds: [h.asset.id],
            clearCache: true,
            instances: null,
          );
          expect(noRefsInfo.clearedPaths, isEmpty);
          expect(noRefsInfo.warnings, isNotEmpty);
          expect(events, isEmpty);

          // Referenced saved instance skips clearing.
          final saved = await h.instances.save(
            name: 'Embed 1',
            artifactId: h.asset.id,
            engineId: h.registration.id,
            configuration: EngineLaunchConfiguration(
              family: EngineFamily.ghostAneEmbed,
            ),
          );
          final referenced = await clearUnreferencedAneCacheForDeletion(
            catalog: h.catalog,
            artifactIds: [h.asset.id],
            clearCache: true,
            instances: h.instances,
          );
          expect(referenced.clearedPaths, isEmpty);
          expect(referenced.skippedPaths, hasLength(1));
          expect(referenced.warnings.single, contains('已保存实例引用'));
          expect(events, isEmpty);

          // Live file usage refuses clearing before deleting GGUF.
          await h.instances.delete(saved.id);
          // Unreferenced & stopped: clear runs BEFORE model deletion.
          final plan = await h.library.prepareDeletion([h.asset.id]);
          final result = await deleteModelsWithOptionalAneCache(
            library: h.library,
            plan: plan,
            confirmed: true,
            artifactIds: [h.asset.id],
            catalog: h.catalog,
            instances: h.instances,
            clearCoreAiCache: true,
          );
          expect(result.deletion, DeletionResult.deleted);
          expect(result.cache.clearedPaths, hasLength(1));
          expect(events, ['clear:exists=true']);
          expect(await h.modelFile.exists(), isFalse);
        } finally {
          h.library.close();
          await h.root.delete(recursive: true);
        }
      },
    );
  });

  group('AneCacheDialog and GMD UI integration', () {
    testWidgets(
      'opening dialog only queries status, confirms rebuild/clear, and disables mutations while running',
      (tester) async {
        await tester.runAsync(() async {
          var running = false;
          final io = _FakeAneIO(
            handler: (pid, executable, args) async => instantChild(
              pid: pid,
              stderr: 'Bearer top-secret-xyz\nstep done\n',
              stdout: jsonEncode({
                'supported': true,
                'buckets': [
                  {
                    'tokens': 64,
                    'state': 'cached',
                    'bytes': 4096,
                    'compiled_at': '2026-12-30T10:00:00Z',
                    'compile_ms': 1200,
                  },
                  {'tokens': 8192, 'state': 'missing'},
                ],
              }),
            ),
          );
          final engine = AneCacheEngineOption(
            id: 'ane-1',
            name: 'GhostAneEmbed',
            version: 'ghost-ane-embed 0.2.0',
            executablePath: '/bin/ghost-ane-embed',
            io: io,
          );
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: AneCacheDialog(
                  modelName: 'EmbeddingGemma',
                  artifactId: 'art-1',
                  modelPath: '/models/embed.gguf',
                  engineOptions: [engine],
                  initialEngine: engine,
                  hasLiveInstances: () => running,
                ),
              ),
            ),
          );
          await _settleAsync(tester);
          expect(io.calls.map((c) => c.arguments[1]), ['status']);
          expect(
            find.byKey(const Key('ane-cache-summary')),
            findsOneWidget,
            reason: find
                .byType(Text)
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .join(' | '),
          );
          expect(find.textContaining('4.0 KiB（已核实；另 1 档未知）'), findsOneWidget);
          expect(find.text('1.2 秒'), findsOneWidget);
          expect(find.byTooltip('1200 ms'), findsOneWidget);
          expect(find.textContaining('Bearer [redacted]'), findsOneWidget);
          expect(find.textContaining('step done'), findsOneWidget);
          expect(find.textContaining('top-secret-xyz'), findsNothing);

          // Rebuild requires confirmation; cancel leaves call log unchanged.
          await tester.tap(find.byKey(const Key('ane-cache-rebuild')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('取消'));
          await tester.pumpAndSettle();
          expect(io.calls, hasLength(1));

          // Confirming clear invokes clear.
          await tester.tap(find.byKey(const Key('ane-cache-clear')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('确认清理'));
          await _settleAsync(tester);
          expect(io.calls.map((c) => c.arguments[1]), ['status', 'clear']);

          // When model starts running, mutating buttons disable while refresh stays enabled.
          running = true;
          await tester.tap(find.byKey(const Key('ane-cache-refresh')));
          await _settleAsync(tester);
          expect(
            find.byKey(const Key('ane-cache-running-warning')),
            findsOneWidget,
          );
          expect(
            tester
                .widget<TextButton>(find.byKey(const Key('ane-cache-prepare')))
                .onPressed,
            isNull,
          );
          expect(
            tester
                .widget<TextButton>(find.byKey(const Key('ane-cache-rebuild')))
                .onPressed,
            isNull,
          );
          expect(
            tester
                .widget<TextButton>(find.byKey(const Key('ane-cache-clear')))
                .onPressed,
            isNull,
          );
          expect(
            tester
                .widget<TextButton>(find.byKey(const Key('ane-cache-refresh')))
                .onPressed,
            isNotNull,
          );
        });
      },
    );

    testWidgets(
      'shows legacy compatibility banner for unsupported old engine',
      (tester) async {
        await tester.runAsync(() async {
          final io = _FakeAneIO(
            handler: (pid, executable, args) async => instantChild(
              pid: pid,
              exitCode: 2,
              stderr: 'unknown option: --coreai-cache',
            ),
          );
          final engine = AneCacheEngineOption(
            id: 'ane-old',
            name: 'GhostAneEmbed',
            version: 'ghost-ane-embed 0.1.0',
            executablePath: '/bin/ghost-ane-embed',
            io: io,
          );
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: AneCacheDialog(
                  modelName: 'EmbeddingGemma',
                  artifactId: 'art-1',
                  modelPath: '/models/embed.gguf',
                  engineOptions: [engine],
                  initialEngine: engine,
                ),
              ),
            ),
          );
          await _settleAsync(tester);
          expect(
            find.byKey(const Key('ane-cache-unsupported')),
            findsOneWidget,
            reason: find
                .byType(Text)
                .evaluate()
                .map((e) => (e.widget as Text).data)
                .join(' | '),
          );
          expect(find.textContaining('已有启动与日志诊断不受影响'), findsOneWidget);
          expect(
            tester
                .widget<TextButton>(find.byKey(const Key('ane-cache-prepare')))
                .onPressed,
            isNull,
          );
        });
      },
    );

    testWidgets(
      'LibraryPage and InstancesPage expose Core AI cache and opt-in uninstall guard',
      (tester) async {
        tester.view.physicalSize = const Size(1500, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        await tester.runAsync(() async {
          final io = _FakeAneIO();
          final h = await _createHarness(io);
          try {
            final saved = await h.instances.save(
              name: 'ANE Embed Instance',
              artifactId: h.asset.id,
              engineId: h.registration.id,
              configuration: EngineLaunchConfiguration(
                family: EngineFamily.ghostAneEmbed,
                argumentText: '--ctx-size 4096',
              ),
            );
            // InstancesPage shows Core AI cache and seeds --ctx-size from instance.
            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(body: InstancesPage(instances: h.instances)),
              ),
            );
            await _settleAsync(tester);
            await tester.tap(find.byKey(ValueKey('instance-more:${saved.id}')));
            await tester.pumpAndSettle();
            expect(find.text('Core AI 缓存'), findsOneWidget);
            await tester.tap(find.text('Core AI 缓存').last);
            await _settleAsync(tester);
            expect(
              tester
                  .widget<TextField>(
                    find.byKey(const Key('ane-cache-ctx-input')),
                  )
                  .controller!
                  .text,
              '4096',
            );
            expect(
              io.calls.last.arguments,
              containsAll(['--coreai-cache', 'status', '--ctx-size', '4096']),
            );
            await tester.tap(find.text('关闭').last);
            await tester.pumpAndSettle();

            // LibraryPage shows Core AI cache menu and disables clear-cache checkbox while referenced.
            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(
                  body: LibraryPage(
                    library: h.library,
                    libraryPath: '${h.root.path}/models',
                    engines: h.catalog,
                    instances: h.instances,
                    onCreateInstance: (_) {},
                  ),
                ),
              ),
            );
            await _settleAsync(tester);
            final more = find.byKey(ValueKey('model-more:${h.asset.id}'));
            await tester.ensureVisible(more);
            await tester.tap(more);
            await tester.pumpAndSettle();
            expect(find.text('Core AI 缓存'), findsOneWidget);
            await tester.tap(find.text('删除模型').last);
            await _settleAsync(tester);
            final checkbox = find.byKey(const Key('delete-clear-ane-cache'));
            expect(checkbox, findsOneWidget);
            expect(tester.widget<CheckboxListTile>(checkbox).value, isFalse);
            expect(tester.widget<CheckboxListTile>(checkbox).onChanged, isNull);
            expect(find.textContaining('已保存实例引用'), findsOneWidget);
            await tester.tap(find.text('取消').last);
            await tester.pumpAndSettle();
            expect(await h.modelFile.exists(), isTrue);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            h.library.close();
            await h.root.delete(recursive: true);
          }
        });
      },
    );
  });
}
