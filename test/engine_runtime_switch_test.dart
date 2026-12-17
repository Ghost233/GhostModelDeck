import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/ui/engine_runtime_switch.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';

import 'fixtures/council_runtime.dart';

void main() {
  testWidgets(
    'master switch observes business changes and never hides configuration children',
    (tester) async {
      final runtime = (await tester.runAsync(
        () => CouncilRuntime.create(modelCount: 0),
      ))!;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                EngineRuntimeSwitch(catalog: runtime.catalog),
                const Text('配置管理'),
              ],
            ),
          ),
        ),
      );
      try {
        await tester.runAsync(() async {
          await tester.tap(find.byKey(const Key('engine-master-switch')));
        });
        await tester.pumpAndSettle();
        expect(runtime.catalog.runtimeEnabled, isFalse);
        expect(find.text('配置管理'), findsOneWidget);
        expect(
          tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isFalse,
        );
        await tester.runAsync(() => runtime.catalog.setRuntimeEnabled(true));
        await tester.pumpAndSettle();
        expect(
          tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
          isTrue,
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        var closed = false;
        await tester.runAsync(() async {
          await runtime.close();
          closed = true;
        });
        expect(closed, isTrue);
      }
    },
  );

  testWidgets(
    'switch disables during transition and retries startup when onRuntimeOpened fails',
    (tester) async {
      var attempts = 0;
      Completer<void>? gate;
      final setup = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('gmd-switch-t9-');
        final library = ModelLibrary();
        final useRegistry = ModelUseRegistry(library);
        final official = LlamaEngine(
          library: library,
          useRegistry: useRegistry,
          installationDirectory: Directory('${root.path}/llama'),
        );
        final catalog = EngineCatalog(
          library: library,
          officialEngine: official,
          useRegistry: useRegistry,
          registryFile: File('${root.path}/engines.json'),
          onRuntimeOpened: () async {
            attempts++;
            if (attempts == 1) throw StateError('boom');
            await gate?.future;
          },
        );
        return (
          root: root,
          library: library,
          official: official,
          catalog: catalog,
        );
      }))!;

      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: EngineRuntimeSwitch(catalog: setup.catalog)),
          ),
        );
        await tester.runAsync(() async {
          try {
            await setup.catalog.setRuntimeEnabled(false);
            await setup.catalog.setRuntimeEnabled(true);
          } catch (_) {}
        });
        await tester.pumpAndSettle();

        expect(find.text('重试启动'), findsOneWidget);
        gate = Completer<void>();
        await tester.runAsync(() async {
          await tester.tap(find.text('重试启动'));
        });
        await tester.pump();
        expect(
          tester.widget<SwitchListTile>(find.byType(SwitchListTile)).onChanged,
          isNull,
        );
        gate.complete();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pumpAndSettle();
        expect(attempts, 2);
        expect(find.text('重试启动'), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(() async {
          await setup.catalog.shutdown();
          setup.catalog.close();
          setup.official.close();
          setup.library.close();
          await setup.root.delete(recursive: true);
        });
      }
    },
  );
}
