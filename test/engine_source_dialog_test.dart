import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_labels.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/ui/engine_page.dart';
import 'package:ghost_model_deck/engines/engine_source_build.dart';
import 'package:ghost_model_deck/ui/engine_source_dialog.dart';
import 'package:ghost_model_deck/ui/download_tasks_page.dart';
import 'package:ghost_model_deck/ui/download_panel.dart';
import 'package:ghost_model_deck/storage/download_preferences.dart';
import 'package:ghost_model_deck/storage/model_downloader.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/local_model_package.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/ui/model_run_dialog.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';

import 'fixtures/council_runtime.dart';

void main() {
  test(
    'official mainline requires the exact repository and a mainline ref',
    () {
      EngineRegistration registration(String source, String? ref) =>
          EngineRegistration(
            id: 'source-test',
            name: 'llama.cpp 官方主线',
            source: EngineSource.linked,
            status: LlamaInstallationStatus.installed,
            sourceBuild: {'source': source, 'requested_ref': ref},
          );
      bool isOfficial(String source, String? ref) =>
          registration(source, ref).isOfficialLlamaMainline;
      expect(
        engineDisplayName(
          registration('https://github.com/ggml-org/llama.cpp', 'master'),
        ),
        'llama.cpp · 官方主线',
      );

      expect(
        isOfficial('https://github.com/ggml-org/llama.cpp.git/', 'master'),
        isTrue,
      );
      expect(
        isOfficial('https://github.com/ggml-org/llama-cpp', 'master'),
        isFalse,
      );
      expect(
        isOfficial('https://github.com/ggml-org/llama.cpp-git', 'master'),
        isFalse,
      );
      expect(
        isOfficial('https://github.com/ggml-org/llama.cpp', 'b12359'),
        isFalse,
      );
      expect(isOfficial('git@github.com:someone/llama.cpp.git', null), isFalse);
    },
  );

  testWidgets(
    'fresh catalog offers the official package and still supports Git builds',
    (tester) async {
      late Directory root;
      late ModelLibrary library;
      late LlamaEngine engine;
      late EngineCatalog catalog;
      final io = _BuildIO();
      await tester.runAsync(() async {
        final temp = await Directory.systemTemp.resolveSymbolicLinks();
        root = await Directory(temp).createTemp('gmd-source-entry-');
        library = ModelLibrary();
        engine = LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/engine'),
          release: mainlineLlamaRelease,
        );
        catalog = EngineCatalog(
          library: library,
          officialEngine: engine,
          useRegistry: ModelUseRegistry(library),
          registryFile: File('${root.path}/registry.json'),
          sourceBuilder: EngineSourceBuilder(
            Directory('${root.path}/source'),
            io: io,
          ),
          io: _InspectIO(),
        );
      });
      addTearDown(
        () => tester.runAsync(() async {
          await catalog.shutdown();
          catalog.close();
          engine.close();
          library.close();
          await root.delete(recursive: true);
        }),
      );
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EnginePage(
                catalog: catalog,
                pickEngineDirectory: () async => null,
              ),
            ),
          ),
        );
        await catalog.refresh();
      });
      await tester.pumpAndSettle();
      expect(find.text('从 Git 构建'), findsOneWidget);
      expect(find.text('关联引擎'), findsOneWidget);
      expect(find.text('llama.cpp · 官方发行包'), findsOneWidget);
      expect(catalog.providerFor(EngineCatalog.officialId), same(engine));
      expect(
        catalog.state.managementEntries.single.id,
        EngineCatalog.officialId,
      );
      final button = find.byKey(const Key('engine-source-open'));
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      String field(String id) =>
          tester.widget<TextFormField>(find.byKey(Key(id))).controller!.text;
      final preset = EngineCatalog.officialSourceRequest;
      await _set(tester, 'engine-source-name', preset.name);
      await _set(tester, 'engine-source-address', preset.source);
      await _set(tester, 'engine-source-ref', preset.ref!);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('engine-source-build')));
        await _until(
          () =>
              catalog.sourceBuildProgress?.phase ==
              EngineSourceBuildPhase.complete,
          tester,
        );
      });
      await tester.pumpAndSettle();
      final installed = catalog.state.managementEntries.singleWhere(
        (entry) => entry.isOfficialLlamaMainline,
      );
      expect(installed.id, startsWith('source-'));
      expect(installed.status, LlamaInstallationStatus.installed);
      expect(installed.sourceBuild, containsPair('supports_systemone', true));
      expect(
        io.commands.singleWhere((args) => args.contains('clone')),
        contains('https://github.com/ggml-org/llama.cpp'),
      );
      expect(
        io.commands.any((args) => args.contains('master^{commit}')),
        isTrue,
      );
      expect(find.text('llama.cpp · 官方发行包'), findsOneWidget);
      expect(find.text('llama.cpp · 官方主线'), findsOneWidget);
      final more = find.byKey(ValueKey('engine-more:${installed.id}'));
      await tester.ensureVisible(more);
      await tester.tap(more);
      await tester.pumpAndSettle();
      await tester.tap(find.text('从 Git 重新构建'));
      await tester.pumpAndSettle();
      expect(field('engine-source-ref'), 'master');
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(io.commands.where((args) => args.contains('clone')), hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'managed release is the default with explicit source choices preserved',
    (tester) async {
      final fixture = await _dialogFixture(tester);
      final asset = fixture.runtime.library.state.artifacts.single;
      final variant = LocalModelVariant(
        id: asset.id,
        label: 'GGUF',
        artifacts: [asset],
      );
      final package = LocalModelPackage(
        directoryPath: File(asset.files.first.path).parent.path,
        name: asset.name,
        variants: [variant],
        details: [],
      );
      await tester.runAsync(() async {
        final registered = await fixture.catalog.buildFromSource(
          EngineSourceBuildRequest(
            source: 'git@github.com:ggml-org/llama.cpp.git',
            name: '我的源码主线',
          ),
        );
        final catalog = EngineCatalog(
          library: fixture.catalog.library,
          officialEngine: fixture.runtime.engine,
          useRegistry: fixture.runtime.engine.useRegistry,
          registryFile: fixture.catalog.registryFile,
          io: _InspectIO(),
        );
        try {
          await catalog.refresh();
          expect(
            catalog.state.managementEntries.map((entry) => entry.id),
            unorderedEquals([EngineCatalog.officialId, registered.id]),
          );
          final mainline = catalog.launchEngineFor(asset)!;
          expect(mainline.id, EngineCatalog.officialId);
          expect(engineDisplayName(registered), 'llama.cpp · 官方主线 · 我的源码主线');
          Future<void> openInstance(String? initialEngineId) async {
            await tester.pumpWidget(
              MaterialApp(
                home: Scaffold(
                  body: ModelRunDialog(
                    key: ValueKey(initialEngineId ?? 'new'),
                    catalog: catalog,
                    library: fixture.runtime.library,
                    modelPackage: package,
                    variant: variant,
                    initialEngineId: initialEngineId,
                    onSaveInstance: (_, _, _, _) async =>
                        fail('unexpected save'),
                  ),
                ),
              ),
            );
            await _until(
              () =>
                  find.text('保存').evaluate().isNotEmpty &&
                  find.byType(CircularProgressIndicator).evaluate().isEmpty,
              tester,
            );
          }

          await openInstance(null);
          expect(
            find.byKey(
              const ValueKey('instance-engine:${EngineCatalog.officialId}'),
            ),
            findsOneWidget,
          );
          await openInstance(registered.id);
          expect(
            find.byKey(ValueKey('instance-engine:${registered.id}')),
            findsOneWidget,
          );
          await openInstance('missing-existing-engine');
          expect(
            find.byKey(const ValueKey('instance-engine:null')),
            findsOneWidget,
          );
          expect(find.text('已保存的引擎不可用，请选择引擎'), findsOneWidget);
          expect(
            tester
                .widget<FilledButton>(find.widgetWithText(FilledButton, '保存'))
                .onPressed,
            isNull,
          );
          expect(
            catalog
                .launchEngineFor(asset, engineId: EngineCatalog.officialId)!
                .id,
            EngineCatalog.officialId,
          );
          final safetensors = LibraryArtifact(
            id: 'safetensors-model',
            files: const [],
            format: 'Safetensors',
            kind: AssetKind.chat,
            integrity: AssetIntegrity.complete,
            engineCapability: EngineCapability.awaitingVerification,
          );
          expect(catalog.launchEngineFor(safetensors), isNull);
          await catalog.saveModelLaunchOverrides(
            registered.id,
            asset.id,
            EngineLaunchConfiguration(),
            preferEngine: true,
          );
          expect(catalog.launchEngineFor(asset)!.id, registered.id);
          expect(
            catalog
                .launchEngineFor(asset, engineId: EngineCatalog.officialId)!
                .id,
            EngineCatalog.officialId,
          );
          expect(
            catalog.launchEngineFor(asset, engineId: 'missing-existing-engine'),
            isNull,
          );
          expect(
            fixture.io.commands.where((args) => args.contains('clone')),
            hasLength(1),
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          catalog.close();
        }
      });
    },
  );

  testWidgets(
    'source dialog validates inputs and reports all missing tools before cloning',
    (tester) async {
      final fixture = await _dialogFixture(tester, missingCmake: true);
      await _open(tester, fixture.catalog);
      await tester.tap(find.byKey(const Key('engine-source-build')));
      await tester.pumpAndSettle();
      expect(find.text('请输入引擎名称'), findsOneWidget);
      expect(find.text('请输入仓库路径或地址'), findsOneWidget);
      expect(fixture.io.commands, isEmpty);
      await _set(tester, 'engine-source-cmake', '/fixture/missing-cmake');
      await tester.runAsync(() async {
        await tester.ensureVisible(
          find.byKey(const Key('engine-source-check-tools')),
        );
        await tester.tap(find.byKey(const Key('engine-source-check-tools')));
        await _until(
          () => find
              .byKey(const Key('engine-source-tools-status'))
              .evaluate()
              .isNotEmpty,
          tester,
        );
      });
      await tester.pumpAndSettle();
      expect(find.text('缺少编译工具'), findsOneWidget);
      expect(find.text('brew install ccache'), findsOneWidget);
      expect(find.textContaining('cmake 不可用'), findsOneWidget);
      expect(find.textContaining('请指定已安装的 CMake'), findsOneWidget);
      expect(
        fixture.io.commands.where((args) => args.contains('clone')),
        isEmpty,
      );
      expect(
        fixture.runtime.engine.state.instances.single.hasLiveProcess,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'successful source build registers the requested engine without restarting a live model',
    (tester) async {
      final fixture = await _dialogFixture(tester);
      final before = fixture.runtime.engine.state.instances.single;
      await _open(tester, fixture.catalog);
      await _fill(tester, source: 'https://github.com/ggml-org/llama.cpp');
      await tester.ensureVisible(
        find.byKey(const Key('engine-source-systemone')),
      );
      await tester.tap(find.byKey(const Key('engine-source-systemone')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('engine-source-build')));
        await _until(
          () =>
              !fixture.catalog.sourceBuildActive &&
              fixture.catalog.sourceBuildProgress?.phase ==
                  EngineSourceBuildPhase.complete,
          tester,
        );
      });
      await tester.pumpAndSettle();
      expect(find.byType(EngineSourceDialog), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const Key('engine-source-task')),
          matching: find.text('已完成'),
        ),
        findsOneWidget,
      );
      expect(find.text('引擎已登记'), findsOneWidget);
      final entry = fixture.catalog.state.entries.singleWhere(
        (entry) => entry.name == '本地源码',
      );
      expect(entry.sourceBuild!['supports_systemone'], isFalse);
      expect(fixture.io.executables, contains('/fixture/broken/ccache'));
      expect(
        entry.sourceBuild!['configure_arguments'],
        contains('-DGGML_CCACHE=OFF'),
      );
      expect(entry.status, LlamaInstallationStatus.installed);
      expect(fixture.catalog.providerFor(entry.id).executablePath, entry.path);
      expect(
        fixture.io.commands.firstWhere((args) => args.contains('clone')),
        contains('https://github.com/ggml-org/llama.cpp'),
      );
      expect(
        fixture.io.commands.any((args) => args.contains('dev^{commit}')),
        isTrue,
      );
      expect(fixture.io.executables, contains('/fixture/custom-cmake'));
      final after = fixture.runtime.engine.state.instances.single;
      expect(after.id, before.id);
      expect(after.generation, before.generation);
      expect(after.status, LlamaInstanceStatus.ready);
      expect(after.hasLiveProcess, isTrue);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EnginePage(
                catalog: fixture.catalog,
                pickEngineDirectory: () async => null,
              ),
            ),
          ),
        );
        await fixture.catalog.refresh();
      });
      await tester.pumpAndSettle();
      await tester.tap(find.text('引擎名'));
      await tester.pump();
      final details = find.byKey(ValueKey('engine-details:${entry.id}'));
      await tester.ensureVisible(details);
      await tester.tap(details);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('来源地址 https://github.com/ggml-org/llama.cpp'),
        findsOneWidget,
      );
      expect(find.textContaining('请求版本 dev'), findsOneWidget);
      expect(
        find.textContaining('实际提交 0123456789abcdef0123456789abcdef01234567'),
        findsOneWidget,
      );
      expect(find.textContaining('构建日志'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancel tool preflight closes its owned process and never presents late success',
    (tester) async {
      final fixture = await _dialogFixture(tester, holdPreflight: true);
      await _open(tester, fixture.catalog);
      await _set(tester, 'engine-source-cmake', '/fixture/custom-cmake');
      await tester.runAsync(() async {
        await tester.ensureVisible(
          find.byKey(const Key('engine-source-check-tools')),
        );
        await tester.tap(find.byKey(const Key('engine-source-check-tools')));
        await fixture.io.started.future.timeout(const Duration(seconds: 3));
        await tester.pump();
      });
      await tester.pump();
      expect(find.text('取消检查'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('engine-source-cancel')));
        await _until(
          () => find
              .byKey(const Key('engine-source-error'))
              .evaluate()
              .isNotEmpty,
          tester,
        );
      });
      await tester.pumpAndSettle();
      expect(fixture.io.held!.groupAlive, isFalse);
      expect(find.byKey(const Key('engine-source-tools-status')), findsNothing);
      expect(find.text('编译工具检查通过'), findsNothing);
      expect(
        fixture.io.commands.where((args) => args.contains('clone')),
        isEmpty,
      );
      expect(
        fixture.runtime.engine.state.instances.single.hasLiveProcess,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'cancelled build waits for owned compiler cleanup and retains the live model',
    (tester) async {
      final fixture = await _dialogFixture(tester, holdBuild: true);
      final before = fixture.runtime.engine.state.instances.single;
      await _open(tester, fixture.catalog);
      await _fill(tester);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('engine-source-build')));
        await fixture.io.started.future.timeout(const Duration(seconds: 3));
        await tester.pump();
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(EngineSourceDialog), findsNothing);
      expect(find.text('编译中'), findsOneWidget);
      expect(find.text('取消构建'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('取消构建'));
        await _until(
          () =>
              !fixture.catalog.sourceBuildActive &&
              fixture.catalog.sourceBuildProgress?.phase ==
                  EngineSourceBuildPhase.cancelled,
          tester,
        );
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('源码引擎构建已取消'), findsOneWidget);
      expect(find.text('已取消'), findsOneWidget);
      expect(fixture.io.held!.groupAlive, isFalse);
      expect(
        fixture.catalog.state.entries.any((entry) => entry.name == '本地源码'),
        isFalse,
      );
      expect(fixture.runtime.engine.state.instances.single.id, before.id);
      expect(
        fixture.runtime.engine.state.instances.single.hasLiveProcess,
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'failed compile presents original error and logs without registering or stopping a model',
    (tester) async {
      final fixture = await _dialogFixture(tester, failBuild: true);
      await _open(tester, fixture.catalog);
      await _fill(tester);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const Key('engine-source-build')));
        await _until(
          () =>
              !fixture.catalog.sourceBuildActive &&
              fixture.catalog.sourceBuildProgress?.phase ==
                  EngineSourceBuildPhase.failed,
          tester,
        );
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('compile failed'), findsOneWidget);
      expect(
        fixture.catalog.state.entries.any((entry) => entry.name == '本地源码'),
        isFalse,
      );
      expect(
        fixture.runtime.engine.state.instances.single.hasLiveProcess,
        isTrue,
      );
      expect(find.text('失败'), findsOneWidget);
      expect(find.text('在 Finder 中显示'), findsOneWidget);
      expect(fixture.catalog.sourceBuildLogPath, endsWith('/build.log'));
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is SelectableText &&
              widget.data == fixture.catalog.sourceBuildLogPath,
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}

Future<void> _set(WidgetTester tester, String key, String value) async {
  await tester.ensureVisible(find.byKey(Key(key)));
  await tester.pumpAndSettle();
  await tester.enterText(find.byKey(Key(key)), value);
}

Future<void> _fill(
  WidgetTester tester, {
  String source = '/fixture/source',
}) async {
  await _set(tester, 'engine-source-name', '本地源码');
  await _set(tester, 'engine-source-address', source);
  await _set(tester, 'engine-source-ref', 'dev');
  await _set(tester, 'engine-source-cmake', '/fixture/custom-cmake');
}

Future<void> _open(WidgetTester tester, EngineCatalog catalog) async {
  late ModelDownloader downloader;
  late DownloadPreferences preferences;
  await tester.runAsync(() async {
    downloader = ModelDownloader();
    preferences = DownloadPreferences(
      file: File(
        '${catalog.registryFile.parent.path}/download-preferences.json',
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Column(
              children: [
                TextButton(
                  onPressed: () => showDialog<bool>(
                    context: context,
                    barrierDismissible: false,
                    builder: (_) => EngineSourceDialog(catalog: catalog),
                  ),
                  child: const Text('open'),
                ),
                Expanded(
                  child: DownloadTasksPage(
                    engines: catalog,
                    downloads: DownloadTaskController(
                      downloader: downloader,
                      preferences: preferences,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  });
  addTearDown(
    () => tester.runAsync(() async {
      await downloader.close();
      preferences.dispose();
    }),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

Future<void> _until(bool Function() ready, WidgetTester tester) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('source dialog did not reach expected business state');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
    await tester.pump();
  }
}

Future<({CouncilRuntime runtime, EngineCatalog catalog, _BuildIO io})>
_dialogFixture(
  WidgetTester tester, {
  bool missingCmake = false,
  bool failBuild = false,
  bool holdBuild = false,
  bool holdPreflight = false,
}) async {
  late CouncilRuntime runtime;
  late EngineCatalog catalog;
  late _BuildIO io;
  await tester.runAsync(
    () => HttpOverrides.runWithHttpOverrides(() async {
      runtime = await CouncilRuntime.create(modelCount: 1);
      io = _BuildIO(
        missingCmake: missingCmake,
        failBuild: failBuild,
        holdBuild: holdBuild,
        holdPreflight: holdPreflight,
      );
      final builder = EngineSourceBuilder(
        Directory('${await runtime.root.resolveSymbolicLinks()}/source-builds'),
        io: io,
      );
      catalog = EngineCatalog(
        library: runtime.library,
        officialEngine: runtime.engine,
        useRegistry: runtime.engine.useRegistry,
        registryFile: File('${runtime.root.path}/source-engines.json'),
        sourceBuilder: builder,
        io: _InspectIO(),
      );
    }, _SourceNetwork()),
  );
  addTearDown(
    () => tester.runAsync(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await catalog.shutdown();
      catalog.close();
      await runtime.close();
    }),
  );
  return (runtime: runtime, catalog: catalog, io: io);
}

/// Restore only the fixture loopback HTTP boundary, instead of Flutter's
/// default test override that returns 400 before contacting the engine.
class _SourceNetwork extends HttpOverrides {}

class _BuildIO implements EngineSourceProcessIO {
  _BuildIO({
    this.missingCmake = false,
    this.failBuild = false,
    this.holdBuild = false,
    this.holdPreflight = false,
  });
  final bool missingCmake, failBuild, holdBuild, holdPreflight;
  final commands = <List<String>>[];
  final executables = <String>[];
  final started = Completer<void>();
  _BuildChild? held;
  @override
  Future<EngineSourceProcess> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) async {
    commands.add(List.of(arguments));
    executables.add(executable);
    if (missingCmake && executable.contains('cmake')) {
      throw const ProcessException('cmake', [], 'not installed');
    }
    if (holdPreflight &&
        executable.contains('cmake') &&
        arguments.contains('--version')) {
      held = _BuildChild('cmake version 3.31.12\n', null);
      started.complete();
      return held!;
    }
    var output = '', code = 0;
    if (executable == '/usr/bin/which' && arguments.single == 'ccache') {
      output = '/fixture/broken/ccache\n';
    } else if (executable == '/fixture/broken/ccache') {
      code = 1;
    } else if (executable == '/usr/bin/uname') {
      output = 'arm64\n';
    } else if (executable == '/usr/bin/xcrun') {
      output = '/fixture/${arguments.last}\n';
    } else if (executable == '/usr/bin/file') {
      output = 'Mach-O 64-bit executable arm64\n';
    } else if (executable == '/usr/bin/lipo') {
      output = 'arm64\n';
    } else if (executable == '/usr/bin/nm') {
      output =
          '0000000000000001 S _ggml_metallib_fixture_start\n'
          '0000000000000002 S _ggml_metallib_fixture_end\n';
    } else if (arguments.contains('--version')) {
      output = executable.endsWith('/llama-server')
          ? 'version: 0.6.0-dev (build 11457, commit 0123456789)\nbuilt for Darwin arm64\n'
          : '${executable.contains('cmake') ? 'cmake version 3.31.12' : 'fixture version'}\n';
    } else if (arguments.contains('--help')) {
      output = '--model --alias --host --port --ctx-size --batch-size --ubatch-size --parallel --n-gpu-layers --device\n';
    } else if (arguments.contains('clone')) {
      final checkout = await Directory(arguments.last).create(recursive: true);
      await File('${checkout.path}/CMakeLists.txt').writeAsString('fixture');
    } else if (arguments.contains('rev-parse')) {
      output = '0123456789abcdef0123456789abcdef01234567\n';
    } else if (arguments.contains('--build')) {
      if (holdBuild) {
        held = _BuildChild('', null);
        started.complete();
        return held!;
      }
      if (failBuild) {
        code = 7;
        output = 'compile failed\n';
      } else {
        final build = arguments[arguments.indexOf('--build') + 1];
        final bin = await Directory('$build/bin').create(recursive: true);
        await File('$build/CMakeCache.txt').writeAsString(
          'GGML_METAL:BOOL=ON\nGGML_METAL_EMBED_LIBRARY:BOOL=ON\n',
        );
        final executable = await File('${bin.path}/llama-server')
            .writeAsString('only external IO fixture');
        final chmod = await Process.run('/bin/chmod', ['+x', executable.path]);
        if (chmod.exitCode != 0) throw StateError('fixture chmod failed');
        await File('${bin.path}/libllama.dylib')
            .writeAsString('fixture dependency');
      }
    }
    return _BuildChild(output, code);
  }
}

class _BuildChild implements EngineSourceProcess {
  _BuildChild(String output, int? code)
    : stdout = Stream.value(utf8.encode(output)) {
    if (code != null) _exit.complete(code);
  }
  final _exit = Completer<int>();
  @override
  int get pid => 900101;
  @override
  Future<int> get exited => _exit.future;
  @override
  final Stream<List<int>> stdout;
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  bool get groupAlive => !_exit.isCompleted;
  @override
  bool killGroup(ProcessSignal signal) {
    if (!_exit.isCompleted) _exit.complete(143);
    return true;
  }
}

class _InspectIO implements EngineProcessIO {
  @override
  Future<EngineChild> start(String executable, List<String> arguments) async =>
      throw StateError('source dialog must never start a model');
  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    if (executable == '/usr/bin/file') {
      return const EngineCommandResult(0, 'Mach-O 64-bit executable arm64', '');
    }
    if (arguments.contains('--version')) {
      return const EngineCommandResult(
        0,
        'version: 0.6.0-dev (build 11457, commit 0123456789)\nbuilt for Darwin arm64',
        '',
      );
    }
    if (arguments.contains('--help')) {
      return const EngineCommandResult(
        0,
        '--model --alias --host --port --ctx-size --batch-size --ubatch-size --parallel --n-gpu-layers --device',
        '',
      );
    }
    throw StateError('unexpected source inspection command');
  }
}
