import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/ui/instances_page.dart';

import 'splash_engine_test.dart' show SplashRuntimeFixture, SplashTestProcessIO;

class _TokenizerIO extends SplashTestProcessIO {
  _TokenizerIO(super.root) : super(mutate: false);
  late Future<EngineCommandResult> Function(List<String>) tokenizerCommand;
  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) {
    if (arguments.any(
      (arg) =>
          arg.contains('snapshot_download') ||
          arg.contains('# Ghost Model Deck Splash preparation'),
    )) {
      return tokenizerCommand(arguments);
    }
    return super.run(executable, arguments, timeout: timeout);
  }
}

class _NetworkBoundary extends HttpOverrides {}

void main() {
  testWidgets('Splash tokenizer download retries only the failed instance', (
    tester,
  ) async {
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        final fixture = await SplashRuntimeFixture.create();
        final io = _TokenizerIO(fixture.source);
        final cpp = LlamaEngine(
          library: fixture.library,
          installationDirectory: fixture.source,
        );
        final catalog = EngineCatalog(
          library: fixture.library,
          officialEngine: cpp,
          useRegistry: ModelUseRegistry(fixture.library),
          registryFile: File('${fixture.root.path}/engines.json'),
          splashIO: io,
        );
        final store = LaunchInstances(
          catalog: catalog,
          file: File('${fixture.root.path}/instances.json'),
        );
        try {
          final entry = await catalog.link(fixture.source.path);
          final saved = await store.save(
            name: 'Agentic387',
            artifactId: fixture.asset.id,
            engineId: entry.id,
            configuration: EngineLaunchConfiguration(
              family: EngineFamily.splash,
            ),
          );
          const revision = 'c93e56b88723044caa5fb44d752795e41f7a0cc8';
          const hint =
              "it holds only a tiktoken tokenizer, which Splash does not load, and its tokenizer is Qwen/Qwen4-35B-A3B's tokenizer-compat/: no snapshot; run 'hf download Qwen/Qwen4-35B-A3B --revision $revision --include \"tokenizer-compat/*\"'";
          var downloads = 0;
          var prepares = 0;
          final pending = Completer<EngineCommandResult>();
          io.tokenizerCommand = (args) async {
            if (args.last == revision) {
              expect(args[args.length - 2], 'Qwen/Qwen4-35B-A3B');
              expect(args[3], contains('tokenizer-compat/*'));
              downloads++;
              if (downloads == 1) return pending.future;
              return const EngineCommandResult(0, '', '');
            }
            prepares++;
            return EngineCommandResult(1, '', switch (prepares) {
              1 => '$hint; other',
              2 => 'cannot prepare ${'x' * 400}: $hint',
              _ => 'next independent failure',
            });
          };
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(body: InstancesPage(instances: store)),
            ),
          );
          await tester.pumpAndSettle();
          Future<void> until(bool Function() ready) async {
            for (var i = 0; i < 200 && !ready(); i++) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
              await tester.pump();
            }
            expect(ready(), isTrue, reason: store.startErrorFor(saved.id));
          }

          final repair = find.textContaining('下载兼容分词器并重试');
          await tester.ensureVisible(find.text('运行'));
          await tester.pump();
          await tester.tap(find.text('运行'));
          await until(() => find.text('完整错误文件').evaluate().isNotEmpty);
          expect(repair, findsNothing);
          await tester.ensureVisible(find.text('运行'));
          await tester.pump();
          await tester.tap(find.text('运行'));
          await until(() => repair.evaluate().isNotEmpty);
          expect(find.textContaining('Splash 缺少兼容分词器'), findsOneWidget);
          expect(downloads, 0);
          await tester.tap(repair);
          await tester.tap(repair);
          await tester.pump();
          expect(downloads, 1);
          expect(find.textContaining('正在从 Hugging Face'), findsOneWidget);
          pending.complete(const EngineCommandResult(1, '', 'offline'));
          await until(() => repair.evaluate().isNotEmpty);
          expect(prepares, 2);
          await tester.tap(repair);
          await until(
            () => find
                .textContaining('next independent failure')
                .evaluate()
                .isNotEmpty,
          );
          expect(downloads, 2);
          expect(prepares, 3);
          expect(repair, findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await store.close();
          await catalog.shutdown();
          catalog.close();
          cpp.close();
          await fixture.close();
        }
      }, _NetworkBoundary()),
    );
  });
}
