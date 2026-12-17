import 'dart:io';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/ui/app_theme.dart';
import 'package:ghost_model_deck/storage/download_preferences.dart';
import 'package:ghost_model_deck/ui/settings_page.dart';

void main() {
  testWidgets(
    'download directory can be unlinked without changing destination',
    (tester) async {
      final preferences = DownloadPreferences(
        file: File('/unused-download-preferences.json'),
      );
      addTearDown(preferences.dispose);
      List<String>? savedRoots;
      var destinationChanged = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsPage(
              preferences: preferences,
              libraryPath: '/tmp/downloads',
              libraryPaths: const ['/tmp/downloads', '/tmp/other'],
              onLibraryPathChanged: (value) async {
                destinationChanged = true;
                return value;
              },
              onLibraryPathsChanged: (value) async {
                savedRoots = value;
              },
              pickLibraryDirectory: () async => null,
            ),
          ),
        ),
      );
      final row = find.ancestor(
        of: find.text('/tmp/downloads').last,
        matching: find.byType(ListTile),
      );
      final unlink = find.descendant(
        of: row,
        matching: find.byTooltip('解除目录关联'),
      );
      await tester.ensureVisible(unlink);
      await tester.tap(unlink);
      await tester.pumpAndSettle();
      expect(savedRoots, ['/tmp/other']);
      expect(destinationChanged, isFalse);
      expect(find.text('/tmp/downloads'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the complete shared library path wraps at minimum desktop size and remains available on hover',
    (tester) async {
      const path =
          '/Users/model-owner/Library/Application Support/shared-with-LM-Studio/models/a-very-long-model-library-directory/another-long-component/full-location';
      tester.view.physicalSize = const Size(900, 560);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final preferences = DownloadPreferences(
        file: File('/unused-download-preferences.json'),
      );
      addTearDown(preferences.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildJevTheme(Brightness.light),
          home: Scaffold(
            body: SettingsPage(
              preferences: preferences,
              libraryPath: path,
              onLibraryPathChanged: (value) async => value,
              pickLibraryDirectory: () async => null,
            ),
          ),
        ),
      );
      final RenderParagraph pathText = tester.renderObject(find.text(path));
      expect(pathText.didExceedMaxLines, isFalse);
      expect(
        pathText
            .getBoxesForSelection(
              TextSelection(baseOffset: 0, extentOffset: path.length),
            )
            .length,
        greaterThan(2),
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.text(path)));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(
        find.text(path),
        findsNWidgets(2),
        reason: 'Hover keeps the complete path available alongside the wrapping row',
      );
      expect(tester.takeException(), isNull);
      await mouse.removePointer();
    },
  );

  testWidgets('two-pane shell switches between 常规 and 软件更新', (tester) async {
    tester.view.physicalSize = const Size(900, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final preferences = DownloadPreferences(
      file: File('/unused-download-preferences.json'),
    );
    addTearDown(preferences.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildJevTheme(Brightness.light),
        home: Scaffold(
          body: SettingsPage(
            preferences: preferences,
            libraryPath: '/tmp/library',
            onLibraryPathChanged: (value) async => value,
            pickLibraryDirectory: () async => null,
          ),
        ),
      ),
    );
    // 默认落在「常规」面板，原有设置内容保持可见。
    expect(find.text('默认下载来源'), findsOneWidget);
    expect(find.text('选择目录'), findsOneWidget);
    expect(find.byKey(const ValueKey('update-current-version')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('settings-nav-update')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('update-current-version')),
      findsOneWidget,
    );
    expect(find.text('默认下载来源'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('settings-nav-general')));
    await tester.pumpAndSettle();
    expect(find.text('默认下载来源'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'shows visible notice when download directory is not in library paths',
    (tester) async {
      final preferences = DownloadPreferences(
        file: File('/unused-download-preferences.json'),
      );
      addTearDown(preferences.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SettingsPage(
              preferences: preferences,
              libraryPath: '/tmp/downloads',
              libraryPaths: const ['/tmp/other'],
              onLibraryPathChanged: (value) async => value,
              onLibraryPathsChanged: (_) async {},
              pickLibraryDirectory: () async => null,
            ),
          ),
        ),
      );
      expect(find.text('当前下载保存目录未加入读取关联，新下载完成后不会自动出现在模型库中。'), findsOneWidget);
    },
  );
}
