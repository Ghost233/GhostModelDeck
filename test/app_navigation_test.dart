import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/main.dart';
import 'package:ghost_model_deck/ui/instances_page.dart';
import 'package:ghost_model_deck/ui/mcp_page.dart';
import 'package:ghost_model_deck/ui/model_connections_page.dart';
import 'package:ghost_model_deck/ui/model_routers_page.dart';
import 'package:ghost_model_deck/ui/settings_page.dart';

import 'fixtures/actual_app_environment.dart';

void main() {
  late ActualAppEnvironment environment;
  setUp(() async => environment = await ActualAppEnvironment.create());
  tearDown(() => environment.close());

  testWidgets('模型路由有独立入口和创建表单', (tester) async {
    await _runWithCleanup(tester, () async {
      await _openApp(tester);
      await tester.scrollUntilVisible(
        _navigation('模型路由'),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      await _tap(tester, _navigation('模型路由'));
      expect(find.byType(ModelRoutersPage), findsOneWidget);
      expect(find.text('还没有模型路由。'), findsOneWidget);
      await _tap(tester, find.text('创建路由'));
      expect(find.text('调用名'), findsOneWidget);
      expect(find.text('候选实例'), findsOneWidget);
      expect(find.text('当前实例'), findsOneWidget);
      await _tap(tester, find.text('取消'));
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('模型连接是独立页面并在切换页面后保持', (tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _runWithCleanup(tester, () async {
      await _openApp(tester);
      await tester.scrollUntilVisible(
        _navigation('模型连接'),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      await _tap(tester, _navigation('模型连接'));
      expect(find.byType(ModelConnectionsPage), findsOneWidget);
      expect(find.byKey(const Key('connection:overview-http')), findsOneWidget);
      expect(find.byKey(const Key('connection:overview-mcp')), findsOneWidget);
      await _tap(tester, _navigation('设置'));
      expect(find.byType(SettingsPage), findsOneWidget);
      await tester.scrollUntilVisible(
        _navigation('模型连接'),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      await _tap(tester, _navigation('模型连接'));
      expect(find.byType(ModelConnectionsPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  for (final (description, readDelay) in const [
    ('实例入口可访问并保持页面和资源归属', Duration.zero),
    ('实例导航等待真实登记文件读取后保持页面和资源归属', Duration(milliseconds: 100)),
  ]) {
    testWidgets(description, (tester) async {
      await _runWithCleanup(tester, () async {
        await _openApp(tester);
        environment.delayEngineRegistryReads(readDelay);
        await _tap(tester, _navigation('实例'));
        expect(
          environment.delayedEngineRegistryReads,
          readDelay == Duration.zero ? isZero : greaterThan(0),
        );
        expect(find.byType(InstancesPage), findsOneWidget);
        expect(find.text('创建实例').hitTestable(), findsOneWidget);
        final createButton = find.ancestor(
          of: find.text('创建实例'),
          matching: find.byWidgetPredicate((widget) => widget is TextButton),
        );
        expect(tester.widget<TextButton>(createButton).onPressed, isNotNull);
        await _tap(tester, _navigation('设置'));
        expect(find.text('创建实例').hitTestable(), findsNothing);
        await _tap(tester, _navigation('实例'));
        expect(find.byType(InstancesPage), findsOneWidget);
        expect(find.text('创建实例').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    });
  }

  testWidgets('移除测试场后仅展示侧栏入口与设置，无顶层工作区切换栏', (tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _runWithCleanup(tester, () async {
      await _openApp(tester);
      expect(find.byKey(const Key('workspace-tabs')), findsNothing);
      expect(find.byKey(const Key('playground-capability-tabs')), findsNothing);
      expect(find.text('测试场'), findsNothing);
      expect(find.text('推理测试场'), findsNothing);
      expect(find.text('LLM 基础测试'), findsNothing);
      expect(find.text('基准评测'), findsNothing);
      for (final label in [
        '发现模型',
        '模型库',
        '下载',
        '引擎管理',
        '实例',
        '模型连接',
        '运行监控',
        '委员会配置',
        '模型路由',
        'MCP',
      ]) {
        await tester.scrollUntilVisible(
          _navigation(label),
          100,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(_navigation(label).hitTestable(), findsOneWidget);
      }
      expect(find.text('设置').hitTestable(), findsOneWidget);
    });
  });
}

Finder _navigation(String label) => find.widgetWithText(ListTile, label);

Future<void> _runWithCleanup(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  Object? primaryError;
  StackTrace? primaryStack;
  try {
    await action();
  } catch (error, stack) {
    primaryError = error;
    primaryStack = stack;
  }
  try {
    await _stopApp(tester);
  } catch (error, stack) {
    if (primaryError == null) {
      Error.throwWithStackTrace(error, stack);
    }
    stderr.writeln('Navigation cleanup also failed: $error\n$stack');
  }
  if (primaryError != null) {
    Error.throwWithStackTrace(primaryError, primaryStack!);
  }
}

Future<void> _stopApp(WidgetTester tester) async {
  Object? primaryError;
  StackTrace? primaryStack;
  try {
    if (find.byType(McpPage).evaluate().isEmpty) {
      await tester.scrollUntilVisible(
        _navigation('MCP'),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      await tester.tap(_navigation('MCP'));
      await tester.pump();
    }
    final server = tester.widget<McpPage>(find.byType(McpPage)).server;
    await tester.runAsync(server.stop);
  } catch (error, stack) {
    primaryError = error;
    primaryStack = stack;
  }
  try {
    await tester.pumpWidget(const SizedBox.shrink());
  } catch (error, stack) {
    if (primaryError == null) {
      Error.throwWithStackTrace(error, stack);
    }
    stderr.writeln('Navigation widget unmount also failed: $error\n$stack');
  }
  if (primaryError != null) {
    Error.throwWithStackTrace(primaryError, primaryStack!);
  }
}

class _Network extends HttpOverrides {}

Future<void> _openApp(WidgetTester tester) async {
  await tester.runAsync(
    () => HttpOverrides.runWithHttpOverrides(() async {
      await tester.pumpWidget(const GhostModelDeckApp());
      for (var frame = 0; frame < 40; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }, _Network()),
  );
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await _settleWithRealIo(tester);
  await tester.runAsync(
    () => HttpOverrides.runWithHttpOverrides(() async {
      await tester.tap(finder);
      await tester.pump();
    }, _Network()),
  );
  await _settleWithRealIo(tester);
}

Future<void> _settleWithRealIo(WidgetTester tester) async {
  var settled = false;
  await tester.runAsync(() async {
    final elapsed = Stopwatch()..start();
    do {
      await tester.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (!tester.binding.hasScheduledFrame) {
        settled = true;
        return;
      }
    } while (elapsed.elapsed < const Duration(seconds: 5));
  });
  if (!settled) {
    throw StateError('导航在允许真实 I/O 完成后仍持续调度帧');
  }
}
