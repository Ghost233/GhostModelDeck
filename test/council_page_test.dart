import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/ui/app_theme.dart';
import 'package:ghost_model_deck/ui/council_page.dart';
import 'package:ghost_model_deck/gateway/council.dart';
import 'package:ghost_model_deck/gateway/jev_models.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';

import 'fixtures/council_runtime.dart';
import 'fixtures/playground_runtime.dart';

void main() {
  testWidgets(
    'saved committee uses instance choices and turns red only for a missing reference',
    (tester) async {
      final owners = (await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(() async {
          final runtime = await CouncilRuntime.create(
            modelCount: 1,
            sourceSystemone: true,
          );
          final store = LaunchInstances(
            catalog: runtime.catalog,
            file: File('${runtime.root.path}/instances.json'),
          );
          final controller = CouncilController(
            catalog: runtime.catalog,
            launchInstances: store,
          );
          return (runtime: runtime, store: store, controller: controller);
        }, _NetworkBoundary()),
      ))!;
      final runtime = owners.runtime;
      final store = owners.store;
      final controller = owners.controller;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        final closed = await tester.runAsync(() async {
          await controller.close();
          await store.close();
          await runtime.close();
          return true;
        });
        expect(closed, isTrue);
      });
      await tester.runAsync(() async {
        await store.save(
          name: 'Saved First',
          artifactId: runtime.library.state.artifacts.single.id,
          engineId: EngineCatalog.officialId,
          configuration: EngineLaunchConfiguration(),
        );
        await controller.models.save(
          JevModelDefinition.council(
            name: 'committee',
            seats: controller.models.availableBindings,
            timeout: const Duration(seconds: 2),
          ),
        );
      });
      final theme = buildJevTheme(Brightness.light);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: CouncilPage(controller: controller, onOpenLibrary: () {}),
          ),
        ),
      );
      await tester.pump();
      final title = find.text('committee · 委员会');
      expect(
        tester.widget<Text>(title).style?.color,
        isNot(theme.colorScheme.error),
      );
      expect(find.textContaining('已保存'), findsWidgets);
      await tester.tap(find.text('创建委员会'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Saved First'), findsWidgets);
      expect(find.byKey(const Key('jev-model-source')), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      final roots = runtime.library.state.rootPaths.map(Directory.new).toList();
      await tester.runAsync(
        () => HttpOverrides.runWithHttpOverrides(() async {
          await store.start(store.definitions.single.id);
          final invalidated = controller.models.changes.firstWhere(
            (_) =>
                controller.models.configuredModels.single.missingReason != null,
          );
          await runtime.library.scanDirectories([]);
          expect(
            controller.models.configuredModels.single.missingReason,
            contains('模型缺失'),
          );
          await invalidated.timeout(const Duration(seconds: 2));
          await tester.pump();
          await tester.pump();
        }, _NetworkBoundary()),
      );
      expect(controller.models.configuredModels.single.available, isTrue);
      expect(tester.widget<Text>(title).style?.color, theme.colorScheme.error);
      expect(find.textContaining('模型缺失'), findsWidgets);
      await tester.runAsync(() async {
        await runtime.library.scanDirectories(roots);
        await store.stop(store.definitions.single.id);
      });
      await tester.runAsync(() async {
        final invalidated = controller.models.changes.firstWhere(
          (_) =>
              controller.models.configuredModels.single.missingReason != null,
        );
        await store.delete(store.definitions.single.id);
        await invalidated.timeout(const Duration(seconds: 5));
      });
      expect(
        controller.models.configuredModels.single.missingReason,
        contains('实例配置已删除'),
      );
      await tester.pump();
      await tester.pump();
      expect(tester.widget<Text>(title).style?.color, theme.colorScheme.error);
      expect(find.textContaining('实例配置已删除'), findsWidgets);
      expect(controller.models.definitions.single.bindings, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('委员会配置只保留创建编辑删除，配置操作不发起内部咨询', (tester) async {
    final fixture = (await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(
        PlaygroundRuntime.create,
        _NetworkBoundary(),
      ),
    ))!;
    fixture.runtime.io.requests.clear();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(fixture.close);
    });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CouncilPage(controller: fixture.council, onOpenLibrary: () {}),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('委员会配置'), findsOneWidget);
    expect(find.text('咨询'), findsNothing);
    expect(find.byKey(const Key('council-context')), findsNothing);
    expect(find.byKey(const Key('council-primitive')), findsNothing);
    expect(find.byKey(const Key('jev-standard-output')), findsNothing);
    await tester.tap(find.text('创建模型'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('jev-model-name')),
      'new-council',
    );
    final bindings = find.byType(CheckboxListTile);
    await tester.ensureVisible(bindings.first);
    await tester.tap(bindings.first);
    await tester.pump();
    await tester.runAsync(
      () => HttpOverrides.runWithHttpOverrides(() async {
        await tester.tap(find.text('保存'));
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }, _NetworkBoundary()),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('edit-model-new-council')), findsOneWidget);
    await tester.tap(find.byKey(const Key('edit-model-new-council')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('jev-model-name')),
      'renamed-council',
    );
    await tester.runAsync(() async {
      await tester.tap(find.text('保存'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('edit-model-renamed-council')), findsOneWidget);
    expect(find.byKey(const Key('edit-model-new-council')), findsNothing);
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('delete-model-renamed-council')));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pump();
    expect(find.byKey(const Key('edit-model-renamed-council')), findsNothing);
    expect(fixture.runtime.io.requests, isEmpty);
  });
}

class _NetworkBoundary extends HttpOverrides {}
