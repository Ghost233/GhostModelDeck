import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/main.dart';
import 'package:ghost_model_deck/ui/mcp_page.dart';
import 'package:ghost_model_deck/ui/llm_playground_page.dart';
import 'package:ghost_model_deck/ui/embedding_page.dart';
import 'package:ghost_model_deck/ui/jev_playground_page.dart';
import 'package:ghost_model_deck/ui/settings_page.dart';
import 'package:ghost_model_deck/ui/council_page.dart';
import 'package:ghost_model_deck/ui/instances_page.dart';
import 'package:ghost_model_deck/ui/model_connections_page.dart';
import 'package:ghost_model_deck/ui/model_routers_page.dart';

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
      await _tap(tester, find.text('测试场'));
      expect(find.byType(LlmPlaygroundPage), findsOneWidget);
      await _tap(tester, find.text('引擎'));
      expect(find.byType(ModelRoutersPage), findsOneWidget);
      await _tap(tester, find.text('创建路由'));
      expect(find.text('调用名'), findsOneWidget);
      expect(find.text('候选实例'), findsOneWidget);
      expect(find.text('当前实例'), findsOneWidget);
      await _tap(tester, find.text('取消'));
      expect(tester.takeException(), isNull);
    });
  });
  testWidgets('模型连接是独立页面并在切换工作区后保持', (tester) async {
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
      await _tap(tester, find.text('测试场'));
      await _tap(tester, find.text('引擎'));
      expect(find.byType(ModelConnectionsPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
  for (final (description, readDelay) in const [
    ('实例入口属于引擎区并在切换区域后保持', Duration.zero),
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
        await _tap(tester, find.text('测试场'));
        expect(find.text('创建实例').hitTestable(), findsNothing);
        await _tap(tester, find.text('引擎'));
        expect(find.byType(InstancesPage), findsOneWidget);
        expect(find.text('创建实例').hitTestable(), findsOneWidget);
        expect(
          find.byKey(const Key('playground-capability-tabs')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      });
    });
  }
  testWidgets('顶层区域先于侧栏，引擎六入口与共享设置可访问', (tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _runWithCleanup(tester, () async {
      await _openApp(tester);
      final tabs = find.byKey(const Key('workspace-tabs'));
      expect(tabs, findsOneWidget);
      expect(find.text('引擎'), findsOneWidget);
      expect(find.text('测试场'), findsOneWidget);
      expect(
        tester.getBottomLeft(tabs).dy,
        lessThanOrEqualTo(tester.getTopLeft(_navigation('发现模型')).dy),
      );
      for (final label in ['发现模型', '模型库', '下载', '引擎管理', '委员会配置', 'MCP']) {
        await tester.scrollUntilVisible(
          _navigation(label),
          100,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        expect(_navigation(label).hitTestable(), findsOneWidget);
      }
      expect(find.text('设置').hitTestable(), findsOneWidget);
      expect(find.text('推理测试场'), findsNothing);
      expect(find.text('LLM 基础测试'), findsNothing);
      expect(find.text('基准评测'), findsNothing);
    });
  });
  testWidgets('测试场能力Tab、基础入口、JEV完整基准及两区共享设置可访问', (tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _runWithCleanup(tester, () async {
      await _openApp(tester);
      await _tap(tester, find.text('测试场'));
      final capabilities = find.byKey(const Key('playground-capability-tabs'));
      expect(capabilities, findsOneWidget);
      expect(find.text('通用 LLM'), findsOneWidget);
      expect(find.text('JEV'), findsOneWidget);
      expect(find.text('嵌入'), findsOneWidget);
      expect(
        tester.getBottomLeft(capabilities).dy,
        lessThanOrEqualTo(tester.getTopLeft(_navigation('基础测试')).dy),
      );
      expect(find.byType(LlmPlaygroundPage), findsOneWidget);
      expect(
        tester.widget<LlmPlaygroundPage>(find.byType(LlmPlaygroundPage)).active,
        isTrue,
      );
      expect(_navigation('MCP'), findsNothing);
      expect(_navigation('模型库'), findsNothing);
      expect(find.text('基准评测'), findsNothing);
      final gateway = tester
          .widget<LlmPlaygroundPage>(find.byType(LlmPlaygroundPage))
          .gateway;
      await _tap(tester, find.text('嵌入'));
      final embedding = tester.widget<EmbeddingPage>(
        find.byType(EmbeddingPage),
      );
      expect(embedding.active, isTrue);
      expect(identical(embedding.gateway, gateway), isTrue);
      expect(_navigation('基准评测'), findsNothing);
      await _tap(tester, find.text('通用 LLM'));
      await _tap(tester, _navigation('设置'));
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(
        tester
            .widget<LlmPlaygroundPage>(
              find.byType(LlmPlaygroundPage, skipOffstage: false),
            )
            .active,
        isFalse,
      );
      await _tap(tester, find.text('JEV'));
      expect(find.byType(JevPlaygroundPage), findsOneWidget);
      expect(
        tester.widget<JevPlaygroundPage>(find.byType(JevPlaygroundPage)).active,
        isTrue,
      );
      expect(_navigation('基准评测'), findsOneWidget);
      await _tap(tester, _navigation('基准评测'));
      expect(find.textContaining('400 题 / 200 对'), findsOneWidget);
      expect(
        tester
            .widget<JevPlaygroundPage>(
              find.byType(JevPlaygroundPage, skipOffstage: false),
            )
            .active,
        isFalse,
      );
      await _tap(tester, find.text('通用 LLM'));
      expect(_navigation('基准评测'), findsNothing);
      await _tap(tester, find.text('JEV'));
      expect(find.textContaining('400 题 / 200 对'), findsOneWidget);
      await _tap(tester, _navigation('基础测试'));
      expect(find.byType(JevPlaygroundPage), findsOneWidget);
      await _tap(tester, find.text('引擎'));
      expect(_navigation('发现模型'), findsOneWidget);
      expect(
        tester
            .widget<JevPlaygroundPage>(
              find.byType(JevPlaygroundPage, skipOffstage: false),
            )
            .active,
        isFalse,
      );
      await _tap(tester, _navigation('设置'));
      expect(find.byType(SettingsPage), findsOneWidget);
    });
  });
  testWidgets('区域能力和设置切换保留编辑器Element输入并共用原生产graph', (tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await _runWithCleanup(tester, () async {
      await _openApp(tester);
      await _tap(tester, find.text('测试场'));
      final llmElement = tester.element(find.byType(LlmPlaygroundPage));
      final gateway = tester
          .widget<LlmPlaygroundPage>(find.byType(LlmPlaygroundPage))
          .gateway;
      await _tap(tester, find.byKey(const Key('llm-json-mode')));
      const llmInput =
          '{"model":"","messages":[{"role":"user","content":"kept LLM request"}],"stream":false,"max_tokens":32}';
      await tester.enterText(find.byKey(const Key('llm-json')), llmInput);
      await _tap(tester, find.text('JEV'));
      final jevElement = tester.element(find.byType(JevPlaygroundPage));
      final jev = tester.widget<JevPlaygroundPage>(
        find.byType(JevPlaygroundPage),
      );
      expect(identical(jev.gateway, gateway), isTrue);
      expect(
        tester
            .widget<LlmPlaygroundPage>(
              find.byType(LlmPlaygroundPage, skipOffstage: false),
            )
            .active,
        isFalse,
      );
      await _tap(tester, find.byKey(const Key('playground-json-mode')));
      const jevInput =
          '{"model":"","state":"kept JEV request","questions":{"q":{"type":"choice","instructions":"Pick","criteria":{"a":"A","b":"B"}}}}';
      await tester.enterText(
        find.byKey(const Key('playground-json')),
        jevInput,
      );
      await _tap(tester, _navigation('设置'));
      expect(
        tester
            .widget<JevPlaygroundPage>(
              find.byType(JevPlaygroundPage, skipOffstage: false),
            )
            .active,
        isFalse,
      );
      await _tap(tester, find.text('引擎'));
      await tester.scrollUntilVisible(
        _navigation('委员会配置'),
        100,
        scrollable: find.byType(Scrollable).first,
      );
      await _tap(tester, _navigation('委员会配置'));
      final council = tester
          .widget<CouncilPage>(find.byType(CouncilPage))
          .controller;
      expect(identical(council.models, gateway.jevModels), isTrue);
      expect(identical(council, jev.mcp.controller), isTrue);
      await _tap(tester, find.text('测试场'));
      expect(tester.element(find.byType(JevPlaygroundPage)), same(jevElement));
      expect(
        tester.widget<JevPlaygroundPage>(find.byType(JevPlaygroundPage)).active,
        isTrue,
      );
      expect(
        jsonDecode(
          tester
              .widget<TextField>(find.byKey(const Key('playground-json')))
              .controller!
              .text,
        ),
        jsonDecode(jevInput),
      );
      await _tap(tester, find.text('通用 LLM'));
      expect(tester.element(find.byType(LlmPlaygroundPage)), same(llmElement));
      expect(
        tester.widget<LlmPlaygroundPage>(find.byType(LlmPlaygroundPage)).active,
        isTrue,
      );
      expect(
        jsonDecode(
          tester
              .widget<TextField>(find.byKey(const Key('llm-json')))
              .controller!
              .text,
        ),
        jsonDecode(llmInput),
      );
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
    if (find.text('引擎').evaluate().isNotEmpty) {
      await _tap(tester, find.text('引擎'));
    }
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
  // Real file/socket callbacks must progress while the loading frames settle.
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
