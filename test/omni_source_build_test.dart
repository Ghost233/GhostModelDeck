import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_labels.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/engine_source_build.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/engines/omni_engine.dart';
import 'package:ghost_model_deck/engines/omni_engine_models.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/ui/engine_page.dart';
import 'package:ghost_model_deck/ui/engine_source_dialog.dart';

import 'fixtures/decision_gguf.dart';

void main() {
  test('EngineSourceBuildRequest validates targets and carries family', () {
    final defaults = EngineSourceBuildRequest(
      source: '/fixture/llama',
      name: 'llama',
    );
    expect(defaults.target, 'llama-server');
    expect(defaults.family, EngineFamily.llamaCpp);

    final omni = EngineSourceBuildRequest(
      source: 'https://github.com/OpenBMB/llama.cpp-omni',
      name: 'llama.cpp-omni · 官方主线',
      ref: 'main',
      target: OmniDefaults.binaryName,
      family: EngineFamily.llamaCppOmni,
    );
    expect(omni.target, 'llama-omni-server');
    expect(omni.family, EngineFamily.llamaCppOmni);
    expect(omni.supportsSystemone, isTrue);

    for (final invalid in [
      '',
      '   ',
      '-oops',
      'bin/llama-omni-server',
      'bin\\llama-omni-server',
      'bad\u0000name',
    ]) {
      expect(
        () => EngineSourceBuildRequest(
          source: '/fixture/llama',
          name: 'llama',
          target: invalid,
        ),
        throwsFormatException,
        reason: 'target=$invalid',
      );
    }
  });

  test('official Omni mainline matches OpenBMB main refs and labels', () {
    EngineRegistration registration(
      String source,
      Object? ref, {
      String? name,
    }) => EngineRegistration(
      id: 'omni-source',
      name: name ?? EngineCatalog.omniSourceRequest.name,
      source: EngineSource.linked,
      status: LlamaInstallationStatus.installed,
      family: EngineFamily.llamaCppOmni,
      sourceBuild: {'source': source, 'requested_ref': ?ref},
    );

    for (final source in [
      'https://github.com/OpenBMB/llama.cpp-omni',
      'https://github.com/OpenBMB/llama.cpp-omni.git',
      'git@github.com:OpenBMB/llama.cpp-omni',
      'git@github.com:OpenBMB/llama.cpp-omni.git',
    ]) {
      for (final ref in [
        null,
        'main',
        'refs/heads/main',
        'origin/main',
        'refs/remotes/origin/main',
        'HEAD',
        'origin/HEAD',
      ]) {
        final entry = registration(source, ref);
        expect(entry.isOfficialOmniMainline, isTrue, reason: '$source @ $ref');
        expect(entry.isOfficialLlamaMainline, isFalse);
      }
    }
    expect(
      registration(
        'https://github.com/OpenBMB/llama.cpp-omni',
        'dev',
      ).isOfficialOmniMainline,
      isFalse,
    );
    expect(
      registration(
        'https://github.com/OpenBMB/llama-cpp-omni',
        'main',
      ).isOfficialOmniMainline,
      isFalse,
    );
    expect(
      registration(
        'https://github.com/ggml-org/llama.cpp',
        'main',
      ).isOfficialOmniMainline,
      isFalse,
    );
    const noSource = EngineRegistration(
      id: 'omni-linked',
      name: 'omni',
      source: EngineSource.linked,
      status: LlamaInstallationStatus.installed,
      family: EngineFamily.llamaCppOmni,
    );
    expect(noSource.isOfficialOmniMainline, isFalse);

    final official = registration(
      'https://github.com/OpenBMB/llama.cpp-omni',
      'main',
    );
    expect(engineDisplayName(official), 'llama.cpp-omni · 官方主线');
    expect(
      engineDisplayName(
        registration(
          'https://github.com/OpenBMB/llama.cpp-omni',
          'main',
          name: '我的 Omni',
        ),
      ),
      'llama.cpp-omni · 官方主线 · 我的 Omni',
    );
    expect(
      engineDisplayName(
        registration('https://github.com/OpenBMB/llama.cpp-omni', 'dev'),
      ),
      'llama.cpp-omni',
    );
    expect(engineSourceLabel(official), 'OpenBMB/llama.cpp-omni');
  });

  test(
    'Omni source build persists independently and is selected only explicitly',
    () async {
      final root = await _temp('gmd-omni-source-');
      addTearDown(() => root.delete(recursive: true));
      final library = ModelLibrary();
      addTearDown(library.close);
      final model = await writeDecisionKev(
        Directory('${root.path}/models'),
        ordinaryChat: true,
      );
      expect(await model.exists(), isTrue);
      final artifacts = await library.scanPath('${root.path}/models');
      final gguf = artifacts.single;
      expect(gguf.format, 'GGUF');

      final processes = _BuildProcessIO();
      final inspect = _InspectIO(processes);
      final registry = File('${root.path}/registry.json');
      EngineCatalog open(EngineSourceBuilder? builder) => EngineCatalog(
        library: library,
        officialEngine: LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/legacy'),
          io: inspect,
        ),
        useRegistry: ModelUseRegistry(library),
        registryFile: registry,
        io: inspect,
        sourceBuilder: builder,
      );

      final owner = open(
        EngineSourceBuilder(
          Directory('${root.path}/sources'),
          io: processes,
          cmakePath: '/fixture/cmake',
        ),
      );
      addTearDown(owner.close);

      final omni = await owner.buildFromSource(EngineCatalog.omniSourceRequest);
      expect(omni.family, EngineFamily.llamaCppOmni);
      expect(omni.isOfficialOmniMainline, isTrue);
      expect(omni.isOfficialLlamaMainline, isFalse);
      expect(omni.sourceBuild!['target'], 'llama-omni-server');
      expect(
        omni.sourceBuild!['configure_arguments'],
        containsAll([
          '-DCMAKE_C_COMPILER_LAUNCHER=/fixture/tools/ccache',
          '-DCMAKE_CXX_COMPILER_LAUNCHER=/fixture/tools/ccache',
        ]),
      );
      expect(omni.sourceBuild!['family'], 'llamaCppOmni');
      expect(omni.sourceBuild!['executable'], omni.path);
      expect(omni.path, endsWith('/build/bin/llama-omni-server'));
      expect(engineDisplayName(omni), 'llama.cpp-omni · 官方主线');
      expect(engineSourceLabel(omni), 'OpenBMB/llama.cpp-omni');
      expect(owner.runtimeFor(omni.id), isA<OmniEngine>());
      expect(owner.runtimes, contains(owner.runtimeFor(omni.id)));
      final buildCommand = processes.commands.singleWhere(
        (arguments) => arguments.contains('--target'),
      );
      expect(
        buildCommand[buildCommand.indexOf('--target') + 1],
        'llama-omni-server',
      );
      expect(
        EngineCatalog.supportsModel(EngineFamily.llamaCppOmni, gguf),
        isTrue,
      );

      // Only the Omni engine is installed: ordinary GGUF selection must not
      // auto-fallback to it, while an explicit engineId still selects it.
      expect(owner.launchEngineFor(gguf), isNull);
      expect(owner.launchEngineFor(gguf, engineId: omni.id)!.id, omni.id);

      final llama = await owner.buildFromSource(
        EngineSourceBuildRequest(
          source: '/fixture/llama-source',
          name: 'llama source',
        ),
      );
      expect(llama.family, EngineFamily.llamaCpp);
      expect(llama.isOfficialOmniMainline, isFalse);
      expect(llama.sourceBuild!['target'], 'llama-server');
      expect(llama.path, endsWith('/build/bin/llama-server'));
      expect(engineDisplayName(llama), 'llama.cpp');
      expect(owner.runtimeFor(llama.id), isA<LlamaEngine>());
      expect(owner.runtimeFor(llama.id), isNot(isA<OmniEngine>()));
      expect(owner.launchEngineFor(gguf)!.id, llama.id);
      expect(owner.launchEngineFor(gguf, engineId: omni.id)!.id, omni.id);

      final saved = jsonDecode(await registry.readAsString()) as Map;
      final rows = (saved['linked'] as List).cast<Map>();
      final omniRow = rows.singleWhere((row) => row['id'] == omni.id);
      final llamaRow = rows.singleWhere((row) => row['id'] == llama.id);
      expect(omniRow['family'], 'llamaCppOmni');
      expect(omniRow['fingerprints'], isA<Map>());
      expect(omniRow['sourceBuild'], isA<Map>());
      expect(omniRow['sourceBuild']['target'], 'llama-omni-server');
      expect(omniRow['sourceBuild']['executable'], omniRow['path']);
      expect(llamaRow['family'], isNull);
      expect(llamaRow.containsKey('family'), isFalse);

      final reopened = open(null);
      addTearDown(reopened.close);
      await reopened.refresh();
      final restoredOmni = reopened.state.entries.singleWhere(
        (entry) => entry.id == omni.id,
      );
      final restoredLlama = reopened.state.entries.singleWhere(
        (entry) => entry.id == llama.id,
      );
      expect(restoredOmni.family, EngineFamily.llamaCppOmni);
      expect(restoredOmni.isOfficialOmniMainline, isTrue);
      expect(restoredOmni.sourceBuild, omni.sourceBuild);
      expect(restoredOmni.status, LlamaInstallationStatus.installed);
      expect(restoredLlama.family, EngineFamily.llamaCpp);
      expect(restoredLlama.sourceBuild, llama.sourceBuild);
      expect(reopened.runtimeFor(restoredOmni.id), isA<OmniEngine>());
      expect(reopened.runtimeFor(restoredLlama.id), isA<LlamaEngine>());
      expect(reopened.launchEngineFor(gguf)!.id, llama.id);
      expect(
        reopened.launchEngineFor(gguf, engineId: restoredOmni.id)!.id,
        restoredOmni.id,
      );

      await reopened.saveModelLaunchOverrides(
        restoredOmni.id,
        gguf.id,
        EngineLaunchConfiguration(family: EngineFamily.llamaCppOmni),
        preferEngine: true,
      );
      expect(reopened.preferredEngineFor(gguf.id), restoredOmni.id);
      expect(reopened.launchEngineFor(gguf)!.id, restoredOmni.id);

      await owner.shutdown();
      await reopened.shutdown();
    },
  );

  test('invalid Omni source registrations are rejected on load', () async {
    final root = await _temp('gmd-omni-invalid-registry-');
    addTearDown(() => root.delete(recursive: true));
    final library = ModelLibrary();
    addTearDown(library.close);
    final processes = _BuildProcessIO();
    final inspect = _InspectIO(processes);
    final path = '${root.path}/bin/llama-omni-server';

    Future<void> expectRejected(Map<String, Object?> sourceBuild) async {
      final registry = File('${root.path}/registry.json');
      await registry.writeAsString(
        jsonEncode({
          'schema': 1,
          'linked': [
            {
              'id': 'omni-loaded',
              'name': 'llama.cpp-omni · 官方主线',
              'family': 'llamaCppOmni',
              'path': path,
              'version': 'omni version',
              'fingerprints': <String, String>{},
              'sourceBuild': sourceBuild,
            },
          ],
        }),
      );
      final catalog = EngineCatalog(
        library: library,
        officialEngine: LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/legacy'),
          io: inspect,
        ),
        useRegistry: ModelUseRegistry(library),
        registryFile: registry,
        io: inspect,
      );
      try {
        await expectLater(
          catalog.refresh(),
          throwsA(isA<LlamaEngineException>()),
        );
      } finally {
        catalog.close();
      }
    }

    final valid = <String, Object?>{
      'source': 'https://github.com/OpenBMB/llama.cpp-omni',
      'requested_ref': 'main',
      'commit': '0123456789abcdef0123456789abcdef01234567',
      'executable': path,
      'target': 'llama-omni-server',
      'supports_systemone': false,
    };

    await expectRejected({
      ...valid,
      'commit': '0123456789abcdef0123456789abcdef0123456',
    });
    await expectRejected({...valid, 'executable': '$path.other'});
    await expectRejected({...valid, 'target': '--oops'});
    await expectRejected({...valid, 'target': 'bin/llama-omni-server'});
    await expectRejected({...valid, 'target': 7});
  });

  testWidgets('Omni source preset shows family and target and submits both', (
    tester,
  ) async {
    late Directory root;
    late ModelLibrary library;
    late LlamaEngine official;
    late _CapturingCatalog catalog;
    await tester.runAsync(() async {
      root = await _temp('gmd-omni-dialog-');
      library = ModelLibrary();
      official = LlamaEngine(
        library: library,
        installationDirectory: Directory('${root.path}/legacy'),
      );
      catalog = _CapturingCatalog(
        library: library,
        sourceBuilder: EngineSourceBuilder(Directory('${root.path}/sources')),
        officialEngine: official,
        useRegistry: ModelUseRegistry(library),
        registryFile: File('${root.path}/registry.json'),
      );
    });
    addTearDown(
      () => tester.runAsync(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        catalog.close();
        official.close();
        library.close();
        await root.delete(recursive: true);
      }),
    );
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
    await tester.pumpAndSettle();
    expect(find.text('构建 Omni 主线'), findsNothing);
    expect(find.text('从 Git 构建'), findsOneWidget);
    expect(find.text('llama.cpp-omni · 官方主线'), findsOneWidget);
    expect(find.text('OpenBMB/llama.cpp-omni'), findsOneWidget);
    expect(catalog.state.entries.any((e) => e.isOfficialOmniMainline), isFalse);
    final search = find.byKey(const Key('engines-search'));
    await tester.enterText(search, 'OpenBMB');
    await tester.pumpAndSettle();
    expect(find.text('未安装'), findsOneWidget);
    final install = find.byKey(const Key('engine-omni-install'));
    expect(
      find.descendant(of: install, matching: find.text('安装')),
      findsOneWidget,
    );
    await tester.ensureVisible(install);
    await tester.tap(install);
    await tester.pumpAndSettle();
    expect(find.byType(EngineSourceDialog), findsOneWidget);
    expect(find.text('引擎家族：llama.cpp-omni'), findsOneWidget);
    expect(find.text('构建目标：llama-omni-server'), findsOneWidget);
    expect(find.byKey(const Key('engine-source-systemone')), findsNothing);
    expect(find.byKey(const ValueKey('omni-vision-download')), findsOneWidget);
    expect(find.byKey(const ValueKey('omni-audio-download')), findsOneWidget);
    expect(find.text('构建并补齐组件'), findsOneWidget);
    String field(String id) =>
        tester.widget<TextFormField>(find.byKey(Key(id))).controller!.text;
    final preset = EngineCatalog.omniSourceRequest;
    expect(field('engine-source-name'), preset.name);
    expect(field('engine-source-address'), preset.source);
    expect(field('engine-source-ref'), 'main');
    expect(field('engine-source-cmake'), 'cmake');

    await tester.tap(find.byKey(const Key('engine-source-build')));
    await tester.pumpAndSettle();
    expect(catalog.captured, isNotNull);
    expect(catalog.captured!.target, 'llama-omni-server');
    expect(catalog.captured!.family, EngineFamily.llamaCppOmni);
    expect(catalog.captured!.supportsSystemone, isFalse);
    expect(catalog.captured!.source, preset.source);
    expect(catalog.captured!.name, preset.name);
    expect(catalog.captured!.ref, 'main');
    expect(find.byType(EngineSourceDialog), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'engine page exposes Omni build entry and official Omni rebuild menu',
    (tester) async {
      late Directory root;
      late ModelLibrary library;
      late LlamaEngine official;
      late EngineCatalog catalog;
      const omniId = 'omni-official-source';
      await tester.runAsync(() async {
        root = await _temp('gmd-omni-page-');
        final bin = Directory('${root.path}/omni/bin');
        await bin.create(recursive: true);
        final binary = File('${bin.path}/llama-omni-server');
        await binary.writeAsString('#!/bin/sh\necho fixture\n');
        final chmod = await Process.run('/bin/chmod', ['755', binary.path]);
        if (chmod.exitCode != 0) throw StateError('fixture chmod failed');
        await File('${bin.path}/libllama.dylib').writeAsString('dependency');
        final registry = File('${root.path}/registry.json');
        await registry.writeAsString(
          jsonEncode({
            'schema': 1,
            'linked': [
              {
                'id': omniId,
                'name': 'llama.cpp-omni · 官方主线',
                'family': 'llamaCppOmni',
                'path': binary.path,
                'version': 'omni fixture',
                'fingerprints': <String, String>{},
                'sourceBuild': {
                  'source': 'https://github.com/OpenBMB/llama.cpp-omni',
                  'requested_ref': 'main',
                  'commit': '0123456789abcdef0123456789abcdef01234567',
                  'executable': binary.path,
                  'target': 'llama-omni-server',
                  'family': 'llamaCppOmni',
                  'supports_systemone': false,
                  'log_path': '${root.path}/build.log',
                },
              },
            ],
          }),
        );
        library = ModelLibrary();
        final processes = _BuildProcessIO();
        final inspect = _InspectIO(processes);
        official = LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/legacy'),
          io: inspect,
        );
        catalog = EngineCatalog(
          library: library,
          officialEngine: official,
          useRegistry: ModelUseRegistry(library),
          registryFile: registry,
          io: inspect,
          sourceBuilder: EngineSourceBuilder(
            Directory('${root.path}/sources'),
            io: processes,
            cmakePath: '/fixture/cmake',
          ),
        );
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
      addTearDown(
        () => tester.runAsync(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await catalog.shutdown();
          catalog.close();
          official.close();
          library.close();
          await root.delete(recursive: true);
        }),
      );
      await tester.pumpAndSettle();
      expect(find.text('构建 Omni 主线'), findsNothing);
      expect(find.byKey(const Key('engine-omni-install')), findsNothing);
      expect(find.text('llama.cpp-omni · 官方主线'), findsOneWidget);

      final more = find.byKey(const ValueKey('engine-more:$omniId'));
      await tester.ensureVisible(more);
      await tester.tap(more);
      await tester.pumpAndSettle();
      expect(find.text('从 Git 重新构建'), findsOneWidget);
      await tester.tap(find.text('从 Git 重新构建'));
      await tester.pumpAndSettle();
      expect(find.byType(EngineSourceDialog), findsOneWidget);
      expect(find.text('构建目标：llama-omni-server'), findsOneWidget);
      expect(find.text('引擎家族：llama.cpp-omni'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      final components = find.text('管理组件');
      await tester.ensureVisible(components);
      await tester.tap(components);
      await tester.pumpAndSettle();
      expect(find.byType(EngineSourceDialog), findsOneWidget);
      expect(find.text('构建目标：llama-omni-server'), findsOneWidget);
      expect(find.text('引擎家族：llama.cpp-omni'), findsOneWidget);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );
}

class _CapturingCatalog extends EngineCatalog {
  _CapturingCatalog({
    required super.library,
    required super.officialEngine,
    required super.useRegistry,
    required super.registryFile,
    super.sourceBuilder,
  });

  @override
  Future<void> refresh() async {}

  EngineSourceBuildRequest? captured;

  @override
  Future<EngineRegistration> buildFromSource(
    EngineSourceBuildRequest request, {
    DecisionCancellation? cancellation,
  }) async {
    captured = request;
    return EngineRegistration(
      id: 'captured-omni',
      name: request.name,
      source: EngineSource.linked,
      status: LlamaInstallationStatus.installed,
      family: request.family,
      sourceBuild: const {},
    );
  }
}

class _BuildProcessIO implements EngineSourceProcessIO {
  final commands = <List<String>>[];

  @override
  Future<EngineSourceProcess> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) async {
    commands.add(List.of(arguments));
    var output = '';
    var exit = 0;
    if (executable == '/usr/bin/which' && arguments.single == 'ccache') {
      output = '/fixture/tools/ccache\n';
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
          '0000000100010000 S _ggml_metallib_start\n'
          '0000000100010040 S _ggml_metallib_end\n';
    } else if (arguments.contains('--help')) {
      output =
          '--model --alias --host --port --ctx-size --batch-size '
          '--ubatch-size --parallel --n-gpu-layers --device\n';
    } else if (arguments.contains('--version')) {
      output = executable.contains('cmake')
          ? 'cmake version 3.31.12\n'
          : executable.endsWith('/${OmniDefaults.binaryName}')
          ? 'version: omni-fixture\n'
          : 'version: 0.7.0-dev (build 12345, commit 0123456789) built for Darwin arm64\n';
    } else if (arguments.contains('clone')) {
      final checkout = Directory(arguments.last);
      await checkout.create(recursive: true);
      await File('${checkout.path}/CMakeLists.txt').writeAsString('fixture');
    } else if (arguments.contains('rev-parse')) {
      output = '0123456789abcdef0123456789abcdef01234567\n';
    } else if (arguments.contains('--build')) {
      String after(String flag) => arguments[arguments.indexOf(flag) + 1];
      final build = after('--build');
      final target = after('--target');
      final bin = await Directory('$build/bin').create(recursive: true);
      final binary = await File('${bin.path}/$target')
          .writeAsString('#!/bin/sh\necho fixture\n');
      final chmod = await Process.run('/bin/chmod', ['755', binary.path]);
      if (chmod.exitCode != 0) throw StateError('fixture chmod failed');
      await File('${bin.path}/libllama.dylib').writeAsString('dependency');
      await File(
        '$build/CMakeCache.txt',
      ).writeAsString('GGML_METAL:BOOL=ON\nGGML_METAL_EMBED_LIBRARY:BOOL=ON\n');
    }
    return _BuildChild(output, exit);
  }
}

class _BuildChild implements EngineSourceProcess {
  _BuildChild(String output, int? code)
    : stdout = Stream.value(output.codeUnits) {
    if (code != null) ended.complete(code);
  }

  final ended = Completer<int>();
  @override
  int get pid => 100001;
  @override
  final Stream<List<int>> stdout;
  @override
  Stream<List<int>> get stderr => const Stream.empty();
  @override
  Future<int> get exited => ended.future;
  @override
  bool get groupAlive => !ended.isCompleted;
  @override
  bool killGroup(ProcessSignal signal) {
    if (!ended.isCompleted) ended.complete(143);
    return true;
  }
}

class _InspectIO implements EngineProcessIO {
  _InspectIO(this.processes);
  final _BuildProcessIO processes;

  @override
  Future<EngineChild> start(String executable, List<String> arguments) =>
      throw UnsupportedError('no model launch');

  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    final process = await processes.start(
      executable,
      arguments,
      workingDirectory: Directory.current.path,
    );
    final stdout = await process.stdout.transform(utf8.decoder).join();
    final stderr = await process.stderr.transform(utf8.decoder).join();
    return EngineCommandResult(await process.exited, stdout, stderr);
  }
}

Future<Directory> _temp(String prefix) async {
  final root = await Directory.systemTemp.createTemp(prefix);
  return Directory(await root.resolveSymbolicLinks());
}
