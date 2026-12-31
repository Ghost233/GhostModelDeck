import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/ui/download_panel.dart';
import 'package:ghost_model_deck/storage/download_preferences.dart';
import 'package:ghost_model_deck/ui/download_tasks_page.dart';
import 'package:ghost_model_deck/ui/engine_page.dart';
import 'package:ghost_model_deck/storage/model_downloader.dart';
import 'package:ghost_model_deck/engines/engine_labels.dart';
import 'package:ghost_model_deck/engines/engine_source_build.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';

void main() {
  testWidgets(
    'source form closes and Downloads owns progress and cancellation',
    (tester) async {
      await tester.runAsync(() async {
        final root = await _temp('gmd-source-task-ui-');
        final library = ModelLibrary();
        final processes = _FixtureIO(holdBuild: true);
        final builder = EngineSourceBuilder(
          Directory('${root.path}/sources'),
          io: processes,
          cmakePath: '/fixture/cmake',
        );
        final inspect = _CatalogInspectIO(processes);
        final owner = EngineCatalog(
          library: library,
          officialEngine: LlamaEngine(
            library: library,
            installationDirectory: Directory('${root.path}/legacy'),
            io: inspect,
          ),
          useRegistry: ModelUseRegistry(library),
          registryFile: File('${root.path}/engines.json'),
          sourceBuilder: builder,
          io: inspect,
        );
        final downloader = ModelDownloader();
        final preferences = DownloadPreferences(
          file: File('${root.path}/download-preferences.json'),
        );
        var downloadsShown = false;
        try {
          await owner.refresh().timeout(const Duration(seconds: 5));
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: StatefulBuilder(
                  builder: (context, change) {
                    return downloadsShown
                        ? DownloadTasksPage(
                            engines: owner,
                            downloads: DownloadTaskController(
                              downloader: downloader,
                              preferences: preferences,
                            ),
                          )
                        : EnginePage(
                            catalog: owner,
                            pickEngineDirectory: () async => null,
                            onDownloadStarted: () =>
                                change(() => downloadsShown = true),
                          );
                  },
                ),
              ),
            ),
          );
          for (var frame = 0; frame < 10; frame++) {
            await tester.pump(const Duration(milliseconds: 16));
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
          await tester.pumpAndSettle();
          await tester.tap(find.byKey(const Key('engine-source-open')));
          await tester.pumpAndSettle();
          await tester.enterText(
            find.byKey(const Key('engine-source-name')),
            'background engine',
          );
          await tester.enterText(
            find.byKey(const Key('engine-source-address')),
            '/fixture/source',
          );
          await tester.enterText(
            find.byKey(const Key('engine-source-cmake')),
            '/fixture/cmake',
          );
          await tester.tap(find.byKey(const Key('engine-source-build')));
          await processes.buildStarted.future.timeout(
            const Duration(seconds: 5),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byType(AlertDialog), findsNothing);
          expect(find.text('下载'), findsOneWidget);
          expect(find.text('编译中'), findsOneWidget);
          expect(find.text('/fixture/source'), findsOneWidget);
          {
            final cancelled = owner.changes.firstWhere(
              (_) =>
                  !owner.sourceBuildActive &&
                  owner.sourceBuildProgress?.phase ==
                      EngineSourceBuildPhase.cancelled,
            );
            await tester.tap(find.text('取消构建'));
            await cancelled.timeout(const Duration(seconds: 5));
          }
          await tester.pumpAndSettle();
          expect(find.text('已取消'), findsOneWidget);
          expect(find.text('重试构建'), findsOneWidget);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await owner.shutdown();
          await downloader.close();
          owner.close();
          preferences.dispose();
          library.close();
          await root.delete(recursive: true);
        }
      });
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
  test('source compilation leaves other engine settings available', () async {
    final root = await _temp('gmd-source-task-settings-');
    final library = ModelLibrary();
    final processes = _FixtureIO(holdBuild: true);
    final builder = EngineSourceBuilder(
      Directory('${root.path}/sources'),
      io: processes,
      cmakePath: '/fixture/cmake',
    );
    final inspect = _CatalogInspectIO(processes);
    final owner = EngineCatalog(
      library: library,
      officialEngine: LlamaEngine(
        library: library,
        installationDirectory: Directory('${root.path}/legacy'),
        io: inspect,
      ),
      useRegistry: ModelUseRegistry(library),
      registryFile: File('${root.path}/engines.json'),
      sourceBuilder: builder,
      io: inspect,
    );
    final operation = owner.buildFromSource(
      EngineSourceBuildRequest(
        source: '/fixture/source',
        name: 'background engine',
      ),
    );
    final result = operation.then<Object?>(
      (value) => value,
      onError: (Object error) => error,
    );
    try {
      await processes.buildStarted.future.timeout(const Duration(seconds: 5));
      expect(owner.state.busy, isFalse);
      expect(owner.sourceBuildProgress!.phase, EngineSourceBuildPhase.building);
      expect(
        identical(
          operation,
          owner.buildFromSource(
            EngineSourceBuildRequest(
              source: '/fixture/source',
              name: 'background engine',
            ),
          ),
        ),
        isTrue,
      );
      await expectLater(
        owner.buildFromSource(
          EngineSourceBuildRequest(
            source: '/fixture/another',
            name: 'different engine',
          ),
        ),
        throwsA(isA<EngineSourceBuildException>()),
      );
      await owner
          .saveLaunchDefaults(
            EngineCatalog.officialId,
            EngineLaunchConfiguration(argumentText: '--ctx-size 65536'),
          )
          .timeout(const Duration(seconds: 1));
      expect(
        owner.launchDefaultsFor(EngineCatalog.officialId).argumentText,
        '--ctx-size 65536',
      );
    } finally {
      builder.cancelBuild();
      await result;
      await owner.shutdown();
      owner.close();
      library.close();
      await root.delete(recursive: true);
    }
  });
  for (final injected in [false, true]) {
    test(
      injected
          ? 'builder closes its work without closing caller-owned native process IO'
          : 'builder releases its default native process IO launcher on close',
      () async {
        final root = await _temp('gmd-source-io-owner-');
        addTearDown(() => root.delete(recursive: true));
        final retained = await File('${root.path}/retained.txt')
            .writeAsString('caller data');
        final external = injected ? NativeEngineSourceProcessIO() : null;
        if (external != null) {
          addTearDown(external.close);
        }
        final builder = EngineSourceBuilder(root, io: external);
        addTearDown(builder.close);
        await IOOverrides.runZoned(() async {
          final toolchain = await builder.preflight();
          expect(toolchain.available, isTrue);
          final launchers = await root
              .list()
              .where(
                (entry) =>
                    entry is Directory &&
                    entry.path.contains('/.source-process-'),
              )
              .toList();
          expect(launchers, hasLength(1));
          await builder.close();
          expect(await launchers.single.exists(), injected);
          if (injected) {
            final process = await external!.start(
              '/usr/bin/true',
              [],
              workingDirectory: root.path,
            );
            await Future.wait([
              process.stdout.drain<void>(),
              process.stderr.drain<void>(),
            ]);
            expect(await process.exited, 0);
          }
          expect(await retained.readAsString(), 'caller data');
        }, getSystemTempDirectory: () => root);
      },
    );
  }
  test(
    'source input rejects option injection and credential-bearing addresses',
    () {
      for (final source in [
        '--upload-pack=bad',
        'https://token@github.com/a/b',
        'https://github.com/a/b?token=secret',
      ]) {
        expect(
          () => EngineSourceBuildRequest(source: source, name: 'engine'),
          throwsFormatException,
        );
      }
      expect(
        () => EngineSourceBuildRequest(
          source: '/tmp/repo',
          name: 'engine',
          ref: '--detach',
        ),
        throwsFormatException,
      );
      expect(
        EngineSourceBuildRequest(
          source: 'https://github.com/ggml-org/llama.cpp',
          name: 'engine',
        ).ref,
        isNull,
      );
    },
  );

  test(
    'missing tool preflight lists dependencies without cloning or installing',
    () async {
      final root = await _temp('gmd-source-missing-');
      addTearDown(() => root.delete(recursive: true));
      final io = _FixtureIO(missingCmake: true);
      final builder = EngineSourceBuilder(
        root,
        io: io,
        cmakePath: '/fixture/missing-cmake',
      );
      addTearDown(builder.close);
      final tools = await builder.preflight();
      expect(tools.available, isFalse);
      expect(tools.missing.join(' '), contains('CMake'));
      await expectLater(
        builder.build(
          EngineSourceBuildRequest(source: '/fixture/source', name: 'source'),
          DecisionCancellation(),
        ),
        throwsA(isA<EngineSourceBuildException>()),
      );
      expect(
        io.commands.where((command) => command.arguments.contains('clone')),
        isEmpty,
      );
    },
  );

  test(
    'successful build deletes only the clone and retains runtime and receipt',
    () async {
      final root = await _temp('gmd-source-build-');
      addTearDown(() => root.delete(recursive: true));
      final peer = await Directory('${root.path}/llama-source-peer').create();
      final retained = await File('${peer.path}/retained.txt')
          .writeAsString('keep');
      final io = _FixtureIO(
        afterBuild: (job) {
          Link('${job.path}/source/peer').createSync(peer.path);
          Link('${job.path}/build/bin/libllama.0.dylib')
              .createSync('libllama.dylib');
        },
        beforeInspection: (job) {
          expect(Directory('${job.path}/source').existsSync(), isFalse);
          expect(Directory('${job.path}/.source-cleanup').existsSync(), isTrue);
        },
      );
      final builder = EngineSourceBuilder(
        root,
        io: io,
        cmakePath: '/fixture/cmake',
      );
      addTearDown(builder.close);
      final result = await builder.build(
        EngineSourceBuildRequest(
          source: '/fixture/source',
          name: 'source',
          ref: 'main',
        ),
        DecisionCancellation(),
      );
      expect(result.commit, '0123456789abcdef0123456789abcdef01234567');
      expect(result.executablePath, endsWith('/build/bin/llama-server'));
      expect(
        await File('${result.buildDirectory.path}/bin/libllama.dylib')
            .readAsString(),
        'dependency',
      );
      expect(await result.checkoutDirectory.exists(), isFalse);
      final job = result.checkoutDirectory.parent;
      expect(await Directory('${job.path}/.source-cleanup').exists(), isFalse);
      expect(await retained.readAsString(), 'keep');
      final run = await Process.run(result.executablePath, ['--version']);
      expect(run.exitCode, 0, reason: '${run.stderr}');
      expect(run.stdout, contains('fixture runtime'));
      expect(result.provenance['requested_ref'], 'main');
      expect(result.provenance['source'], '/fixture/source');
      expect(
        result.provenance['configure_arguments'],
        contains('-DGGML_METAL_EMBED_LIBRARY=ON'),
      );
      expect(
        result.provenance['configure_arguments'],
        contains('-DGGML_CCACHE=OFF'),
      );
      expect(result.provenance['runtime_sha256'], contains('libllama.dylib'));
      expect(result.provenance['runtime_sha256'], contains('libllama.0.dylib'));
      expect(result.provenance['binary_sha256'], matches(r'^[a-f0-9]{64}$'));
      expect(
        jsonDecode(await File('${job.path}/build-receipt.json').readAsString()),
        result.provenance,
      );
      expect(
        io.commands.firstWhere((c) => c.arguments.contains('clone')).arguments,
        contains('--no-hardlinks'),
      );
      expect(
        io.commands.any(
          (c) =>
              c.arguments.contains('--detach') &&
              c.arguments.contains(result.commit),
        ),
        isTrue,
      );
      expect(
        await File(result.logPath).readAsString(),
        contains('Darwin arm64'),
      );
    },
  );

  for (final replacement in ['root', 'job', 'source', 'staged source']) {
    test('refuses cleanup when the $replacement path is replaced', () async {
      final root = await _temp('gmd-source-replace-');
      addTearDown(() => root.delete(recursive: true));
      final managed = Directory('${root.path}/managed');
      final external = await Directory('${root.path}/external').create();
      final sentinel = await File('${external.path}/keep')
          .writeAsString('keep');
      Directory? moved;
      void replace(Directory target) {
        moved = target.renameSync('${target.path}-original');
        if (replacement == 'source') {
          target.createSync();
          File('${target.path}/keep').writeAsStringSync('replacement');
        } else {
          Link(target.path).createSync(external.path);
        }
      }

      final builder = EngineSourceBuilder(
        managed,
        io: _FixtureIO(
          beforeInspection: replacement == 'staged source'
              ? (job) => replace(Directory('${job.path}/.source-cleanup'))
              : null,
        ),
        cmakePath: '/fixture/cmake',
      );
      addTearDown(builder.close);
      var replaced = false;
      await expectLater(
        builder.build(
          EngineSourceBuildRequest(
            source: '/fixture/source',
            name: 'replacement',
          ),
          DecisionCancellation(),
          onProgress: (progress) {
            if (replaced ||
                progress.phase != EngineSourceBuildPhase.inspecting ||
                replacement == 'staged source') {
              return;
            }
            replaced = true;
            final job = managed.listSync().whereType<Directory>().single;
            replace(switch (replacement) {
              'root' => managed,
              'job' => job,
              _ => Directory('${job.path}/source'),
            });
          },
        ),
        throwsA(isA<EngineSourceBuildException>()),
      );
      expect(await moved!.exists(), isTrue);
      expect(await sentinel.readAsString(), 'keep');
      expect(await external.list().map((entry) => entry.path).toList(), [
        sentinel.path,
      ]);
      if (replacement == 'source') {
        final target = moved!.parent;
        expect(
          await File('${target.path}/source/keep').readAsString(),
          'replacement',
        );
      }
    });
  }

  for (final dependency in ['libbroken.dylib', 'default.metallib']) {
    test('restores the clone when $dependency refers to source', () async {
      final root = await _temp('gmd-source-dependency-link-');
      addTearDown(() => root.delete(recursive: true));
      final builder = EngineSourceBuilder(
        root,
        io: _FixtureIO(
          afterBuild: (job) {
            File('${job.path}/source/$dependency')
                .writeAsStringSync('dependency');
            Link('${job.path}/build/bin/$dependency')
                .createSync('../../source/$dependency');
          },
        ),
        cmakePath: '/fixture/cmake',
      );
      addTearDown(builder.close);
      await expectLater(
        builder.build(
          EngineSourceBuildRequest(source: '/fixture/source', name: 'broken'),
          DecisionCancellation(),
        ),
        throwsA(
          isA<EngineSourceBuildException>().having(
            (error) => error.message,
            'message',
            contains(dependency),
          ),
        ),
      );
      final job = root.listSync().whereType<Directory>().single;
      expect(await File('${job.path}/source/$dependency').exists(), isTrue);
      expect(await File('${job.path}/build-receipt.json').exists(), isFalse);
      expect(await File('${job.path}/failure.json').exists(), isTrue);
    });
  }

  for (final standalone in [false, true]) {
    test('non-embedded Metal requires a retained default.metallib ($standalone)', () async {
      final root = await _temp('gmd-source-metal-');
      addTearDown(() => root.delete(recursive: true));
      final builder = EngineSourceBuilder(
        root,
        io: _FixtureIO(
          afterBuild: (job) {
            File('${job.path}/build/CMakeCache.txt').writeAsStringSync(
              'GGML_METAL:BOOL=ON\nGGML_METAL_EMBED_LIBRARY:UNINITIALIZED=ON\n',
            );
            if (standalone) {
              File('${job.path}/build/bin/default.metallib')
                  .writeAsStringSync('MTLBfixture');
            }
          },
        ),
        cmakePath: '/fixture/cmake',
      );
      addTearDown(builder.close);
      final pending = builder.build(
        EngineSourceBuildRequest(source: '/fixture/source', name: 'metal'),
        DecisionCancellation(),
      );
      if (standalone) {
        final result = await pending;
        expect(
          result.provenance['runtime_sha256'],
          contains('default.metallib'),
        );
        expect(await result.checkoutDirectory.exists(), isFalse);
      } else {
        await expectLater(
          pending,
          throwsA(
            isA<EngineSourceBuildException>().having(
              (error) => error.message,
              'message',
              contains('Metal'),
            ),
          ),
        );
        final job = root.listSync().whereType<Directory>().single;
        expect(await Directory('${job.path}/source').exists(), isTrue);
      }
    });
  }

  for (final invalid in {
    'missing symbols': '',
    'zero-length data':
        '0000000100010000 S _ggml_metallib_start\n'
        '0000000100010000 S _ggml_metallib_end\n',
    'code symbols':
        '0000000100010000 T _ggml_metallib_start\n'
        '0000000100010040 T _ggml_metallib_end\n',
  }.entries) {
    test(
      'CMake flags alone do not authorize cleanup (${invalid.key})',
      () async {
        final root = await _temp('gmd-source-metal-unproved-');
        addTearDown(() => root.delete(recursive: true));
        final builder = EngineSourceBuilder(
          root,
          io: _FixtureIO(readNmSymbols: (_) => invalid.value),
          cmakePath: '/fixture/cmake',
        );
        addTearDown(builder.close);
        await expectLater(
          builder.build(
            EngineSourceBuildRequest(
              source: '/fixture/source',
              name: 'no Metal',
            ),
            DecisionCancellation(),
          ),
          throwsA(
            isA<EngineSourceBuildException>().having(
              (error) => error.message,
              'message',
              contains('内嵌非空 Metal 库'),
            ),
          ),
        );
        final job = root.listSync().whereType<Directory>().single;
        expect(
          await File('${job.path}/source/CMakeLists.txt').exists(),
          isTrue,
        );
        expect(await File('${job.path}/build-receipt.json').exists(), isFalse);
      },
    );
  }

  for (final dynamicLibrary in [false, true]) {
    test(
      'native nm proves Metal data in the retained Mach-O ($dynamicLibrary)',
      () async {
        final root = await _temp('gmd-source-metal-symbols-');
        addTearDown(() => root.delete(recursive: true));
        final prefix = dynamicLibrary
            ? '_ggml_metallib_kernel_add'
            : '_ggml_metallib';
        final code = File('${root.path}/fixture.c');
        await code.writeAsString(
          '__asm__(".section __DATA,__ggml_metallib\\n"\n'
          '        ".globl ${prefix}_start\\n${prefix}_start:\\n"\n'
          '        ".space 64\\n"\n'
          '        ".globl ${prefix}_end\\n${prefix}_end:\\n");\n'
          'int main(void) { return 0; }\n',
        );
        final artifact = File('${root.path}/fixture-artifact');
        final compilation = await Process.run('/usr/bin/xcrun', [
          'clang',
          '-arch',
          'arm64',
          if (dynamicLibrary) '-dynamiclib',
          code.path,
          '-o',
          artifact.path,
        ]);
        expect(compilation.exitCode, 0, reason: '${compilation.stderr}');
        final builder = EngineSourceBuilder(
          Directory('${root.path}/managed'),
          io: _FixtureIO(
            afterBuild: (job) {
              final name = dynamicLibrary ? 'libllama.dylib' : 'llama-server';
              artifact.copySync('${job.path}/build/bin/$name');
            },
            readNmSymbols: (arguments) {
              final name = arguments.last.split('/').last;
              if (dynamicLibrary
                  ? name != 'libllama.dylib'
                  : name != 'llama-server') {
                return '';
              }
              final result = Process.runSync('/usr/bin/nm', arguments);
              expect(result.exitCode, 0, reason: '${result.stderr}');
              return result.stdout as String;
            },
          ),
          cmakePath: '/fixture/cmake',
        );
        addTearDown(builder.close);
        final result = await builder.build(
          EngineSourceBuildRequest(
            source: '/fixture/source',
            name: 'embedded Metal',
          ),
          DecisionCancellation(),
        );
        expect(await result.checkoutDirectory.exists(), isFalse);
        expect(await File(result.executablePath).exists(), isTrue);
      },
    );
  }

  test('reports deletion failure after recording the verified build', () async {
    final root = await _temp('gmd-source-delete-error-');
    Directory? staged;
    addTearDown(() async {
      if (staged != null) {
        await Process.run('/bin/chmod', ['700', staged!.path]);
      }
      await root.delete(recursive: true);
    });
    final builder = EngineSourceBuilder(
      root,
      io: _FixtureIO(
        beforeInspection: (job) {
          staged = Directory('${job.path}/.source-cleanup');
          final chmod = Process.runSync('/bin/chmod', ['500', staged!.path]);
          expect(chmod.exitCode, 0, reason: '${chmod.stderr}');
        },
      ),
      cmakePath: '/fixture/cmake',
    );
    addTearDown(builder.close);
    final phases = <EngineSourceBuildPhase>{};
    await expectLater(
      builder.build(
        EngineSourceBuildRequest(
          source: '/fixture/source',
          name: 'cleanup failure',
        ),
        DecisionCancellation(),
        onProgress: (progress) => phases.add(progress.phase),
      ),
      throwsA(
        isA<EngineSourceBuildException>().having(
          (error) => error.message,
          'message',
          contains('源码清理失败'),
        ),
      ),
    );
    expect(phases, contains(EngineSourceBuildPhase.failed));
    expect(phases, isNot(contains(EngineSourceBuildPhase.complete)));
    final job = staged!.parent;
    expect(await staged!.exists(), isTrue);
    expect(await File('${job.path}/build-receipt.json').exists(), isTrue);
    expect(
      await File('${job.path}/build.log').readAsString(),
      contains('Darwin arm64'),
    );
    expect(
      await File('${job.path}/failure.json').readAsString(),
      contains('源码清理失败'),
    );
  });

  test(
    'stderr-only version and help remain available to real source inspection',
    () async {
      final root = await _temp('gmd-source-stderr-');
      addTearDown(() => root.delete(recursive: true));
      final builder = EngineSourceBuilder(
        root,
        io: _FixtureIO(stderrInspection: true),
        cmakePath: '/fixture/cmake',
      );
      addTearDown(builder.close);
      final result = await builder.build(
        EngineSourceBuildRequest(
          source: '/fixture/source',
          name: 'stderr fork',
        ),
        DecisionCancellation(),
      );
      expect(result.installation.version, contains('version: 0.7.0-dev'));
      expect(result.installation.version, contains('Darwin arm64'));
      expect(result.installation.helpOutput, contains('--model'));
      expect(result.installation.helpOutput, contains('--device'));
      final inspected = (result.provenance['commands'] as List).where(
        (row) => (row as Map)['executable'] == result.executablePath,
      );
      expect(
        inspected.map((row) => (row as Map)['exit_code']),
        everyElement(0),
      );
      expect(
        await File(result.logPath).readAsString(),
        contains('Darwin arm64'),
      );
    },
  );

  test(
    'failed compile remains a failed build with original exit and log',
    () async {
      final root = await _temp('gmd-source-failed-');
      addTearDown(() => root.delete(recursive: true));
      final builder = EngineSourceBuilder(
        root,
        io: _FixtureIO(failBuild: true),
        cmakePath: '/fixture/cmake',
      );
      addTearDown(builder.close);
      await expectLater(
        builder.build(
          EngineSourceBuildRequest(source: '/fixture/source', name: 'source'),
          DecisionCancellation(),
        ),
        throwsA(
          predicate(
            (Object e) =>
                e is EngineSourceBuildException &&
                e.exitCode == 7 &&
                e.toString().contains('compile failed'),
          ),
        ),
      );
      final job = root.listSync().whereType<Directory>().single;
      expect(await Directory('${job.path}/source').exists(), isTrue);
      expect(
        await File('${job.path}/build.log').readAsString(),
        contains('compile failed'),
      );
      expect(await File('${job.path}/build-receipt.json').exists(), isFalse);
    },
  );

  for (final cancel in [false, true]) {
    test(
      'preserves the clone when runtime probing fails or is cancelled ($cancel)',
      () async {
        final root = await _temp('gmd-source-probe-error-');
        addTearDown(() => root.delete(recursive: true));
        final token = DecisionCancellation();
        final builder = EngineSourceBuilder(
          root,
          io: _FixtureIO(
            failInspection: !cancel,
            beforeInspection: cancel ? (_) => token.cancel() : null,
          ),
          cmakePath: '/fixture/cmake',
        );
        addTearDown(builder.close);
        final phases = <EngineSourceBuildPhase>{};
        await expectLater(
          builder.build(
            EngineSourceBuildRequest(source: '/fixture/source', name: 'probe'),
            token,
            onProgress: (progress) => phases.add(progress.phase),
          ),
          throwsA(
            cancel
                ? isA<EngineSourceBuildCancelled>()
                : isA<EngineSourceBuildException>().having(
                    (e) => e.exitCode,
                    'exit code',
                    11,
                  ),
          ),
        );
        expect(
          phases,
          contains(
            cancel
                ? EngineSourceBuildPhase.cancelled
                : EngineSourceBuildPhase.failed,
          ),
        );
        expect(phases, isNot(contains(EngineSourceBuildPhase.complete)));
        final job = root.listSync().whereType<Directory>().single;
        expect(await Directory('${job.path}/source').exists(), isTrue);
        expect(await File('${job.path}/build-receipt.json').exists(), isFalse);
        expect(await File('${job.path}/failure.json').exists(), isTrue);
      },
    );
  }

  test(
    'failed diagnostic persistence preserves original compile failure',
    () async {
      final root = await _temp('gmd-source-record-');
      addTearDown(() => root.delete(recursive: true));
      final builder = EngineSourceBuilder(
        root,
        io: _FixtureIO(failBuild: true, failRecord: true),
        cmakePath: '/fixture/cmake',
      );
      addTearDown(builder.close);
      await expectLater(
        builder.build(
          EngineSourceBuildRequest(source: '/fixture/source', name: 'source'),
          DecisionCancellation(),
        ),
        throwsA(
          predicate(
            (Object e) =>
                e is EngineSourceBuildException &&
                e.exitCode == 7 &&
                e.toString().contains('compile failed') &&
                e.toString().contains('失败记录写入失败'),
          ),
        ),
      );
    },
  );

  test('catalog registers only verified source builds and restores their provenance', () async {
    final root = await _temp('gmd-source-catalog-');
    addTearDown(() => root.delete(recursive: true));
    final library = ModelLibrary();
    addTearDown(library.close);
    final processes = _FixtureIO();
    final inspect = _CatalogInspectIO(processes);
    final registry = File('${root.path}/registry.json');
    EngineCatalog catalog(EngineSourceBuilder? builder) => EngineCatalog(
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
    final owner = catalog(
      EngineSourceBuilder(
        Directory('${root.path}/sources'),
        io: processes,
        cmakePath: '/fixture/cmake',
      ),
    );
    addTearDown(owner.close);
    final entry = await owner.buildFromSource(
      EngineSourceBuildRequest(
        source: '/fixture/source',
        name: 'dynamic fork',
        ref: 'main',
        supportsSystemone: false,
      ),
    );
    expect(entry.name, 'dynamic fork');
    expect(entry.status, LlamaInstallationStatus.installed);
    expect(engineDisplayName(entry), 'llama.cpp');
    expect(engineSourceLabel(entry), '/fixture/source');
    expect(
      entry.sourceBuild!['commit'],
      '0123456789abcdef0123456789abcdef01234567',
    );
    expect(owner.runtimes, contains(owner.runtimeFor(entry.id)));
    expect(entry.sourceBuild!['supports_systemone'], isFalse);
    expect(owner.providerFor(entry.id).declaresSystemone, isFalse);
    final reopened = catalog(null);
    addTearDown(reopened.close);
    await reopened.refresh();
    final restored = reopened.state.entries.singleWhere(
      (e) => e.id == entry.id,
    );
    expect(restored.sourceBuild, entry.sourceBuild);
    expect(reopened.providerFor(restored.id).declaresSystemone, isFalse);
    expect(
      (reopened.runtimeFor(restored.id) as LlamaEngine).sourceBuild,
      entry.sourceBuild,
    );
    expect(restored.path, entry.path);
    await owner.shutdown();
    await reopened.shutdown();
  });

  test(
    'cancel during registry persistence rolls back only the new registration',
    () async {
      final root = await _temp('gmd-source-persist-cancel-');
      addTearDown(() => root.delete(recursive: true));
      final library = ModelLibrary();
      addTearDown(library.close);
      final processes = _FixtureIO();
      final inspect = _CatalogInspectIO(processes);
      final token = DecisionCancellation();
      var armed = false;
      final actual = File('${root.path}/registry.json');
      final registry = _RegistryFile(actual, () {
        if (armed) token.cancel();
      });
      final owner = EngineCatalog(
        library: library,
        officialEngine: LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/legacy'),
          io: inspect,
        ),
        useRegistry: ModelUseRegistry(library),
        registryFile: registry,
        io: inspect,
        sourceBuilder: EngineSourceBuilder(
          Directory('${root.path}/sources'),
          io: processes,
          cmakePath: '/fixture/cmake',
        ),
      );
      addTearDown(owner.close);
      final kept = await owner.buildFromSource(
        EngineSourceBuildRequest(source: '/fixture/source', name: 'keep'),
      );
      armed = true;
      await expectLater(
        owner.buildFromSource(
          EngineSourceBuildRequest(
            source: '/fixture/source',
            name: 'cancelled',
          ),
          cancellation: token,
        ),
        throwsA(isA<EngineSourceBuildCancelled>()),
      );
      expect(
        owner.state.entries
            .where((e) => e.sourceBuild != null)
            .map((e) => e.id),
        [kept.id],
      );
      final rows =
          (jsonDecode(await actual.readAsString()) as Map)['linked'] as List;
      expect(rows.map((row) => (row as Map)['id']), [kept.id]);
      await owner.shutdown();
    },
  );

  test(
    'failed source compilation never adds a selectable catalog registration',
    () async {
      final root = await _temp('gmd-source-catalog-fail-');
      addTearDown(() => root.delete(recursive: true));
      final library = ModelLibrary();
      addTearDown(library.close);
      final processes = _FixtureIO(failBuild: true);
      final inspect = _CatalogInspectIO(processes);
      final registry = File('${root.path}/registry.json');
      final owner = EngineCatalog(
        library: library,
        officialEngine: LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/legacy'),
          io: inspect,
        ),
        useRegistry: ModelUseRegistry(library),
        registryFile: registry,
        io: inspect,
        sourceBuilder: EngineSourceBuilder(
          Directory('${root.path}/sources'),
          io: processes,
          cmakePath: '/fixture/cmake',
        ),
      );
      addTearDown(owner.close);
      final before = owner.state.entries.map((e) => e.id).toList();
      await expectLater(
        owner.buildFromSource(
          EngineSourceBuildRequest(source: '/fixture/source', name: 'failed'),
        ),
        throwsA(isA<EngineSourceBuildException>()),
      );
      expect(owner.state.entries.map((e) => e.id), before);
      expect(await registry.exists(), isFalse);
      await owner.shutdown();
    },
  );

  test('nondefault branch resolves origin tracking ref without modifying local repository', () async {
    final root = await _temp('gmd-source-branch-');
    addTearDown(() => root.delete(recursive: true));
    final source = await Directory('${root.path}/original').create();
    Future<String> git(List<String> args) async {
      final result = await Process.run('/usr/bin/git', [
        '-C',
        source.path,
        ...args,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return (result.stdout as String).trim();
    }

    await git(['init', '-b', 'main']);
    await File('${source.path}/CMakeLists.txt')
        .writeAsString('committed fixture');
    await File('${source.path}/.gitignore').writeAsString('ignored.txt\n');
    await git(['add', 'CMakeLists.txt', '.gitignore']);
    await git([
      '-c',
      'user.name=source-fixture',
      '-c',
      'user.email=fixture@invalid.test',
      '-c',
      'core.hooksPath=/dev/null',
      'commit',
      '-m',
      'main',
    ]);
    await git(['checkout', '-b', 'dev']);
    await File('${source.path}/dev.txt').writeAsString('dev commit');
    await git(['add', 'dev.txt']);
    await git([
      '-c',
      'user.name=source-fixture',
      '-c',
      'user.email=fixture@invalid.test',
      '-c',
      'core.hooksPath=/dev/null',
      'commit',
      '-m',
      'dev',
    ]);
    final dev = await git(['rev-parse', 'HEAD']);
    await git(['checkout', 'main']);
    await File('${source.path}/uncommitted.txt').writeAsString('keep');
    final before = await git(['status', '--porcelain']);
    final native = NativeEngineSourceProcessIO(toolsDirectory: root);
    addTearDown(native.close);
    String? addedPath;
    final builder = EngineSourceBuilder(
      Directory('${root.path}/managed'),
      cmakePath: '/fixture/cmake',
      io: _RealGitIO(
        native,
        _FixtureIO(
          afterBuild: (job) {
            final clone = Directory('${job.path}/source');
            expect(File('${clone.path}/uncommitted.txt').existsSync(), isFalse);
            expect(
              File('${clone.path}/dev.txt').existsSync(),
              job.parent.listSync().whereType<Directory>().length == 1,
            );
            File('${clone.path}/.DS_Store')
                .writeAsStringSync('Finder metadata');
            if (addedPath case final path?) {
              File('${clone.path}/$path').writeAsStringSync('user edit');
            }
          },
        ),
      ),
    );
    addTearDown(builder.close);
    final result = await builder.build(
      EngineSourceBuildRequest(
        source: source.path,
        name: 'dev fork',
        ref: 'dev',
      ),
      DecisionCancellation(),
    );
    expect(result.commit, dev);
    expect(await result.checkoutDirectory.exists(), isFalse);
    expect(await git(['branch', '--show-current']), 'main');
    expect(await git(['status', '--porcelain']), before);
    final oldConfig = await File('${source.path}/.git/config').readAsString();
    final next = await builder.build(
      EngineSourceBuildRequest(
        source: result.provenance['source']! as String,
        name: 'next HEAD',
      ),
      DecisionCancellation(),
    );
    expect(next.commit, await git(['rev-parse', 'HEAD']));
    expect(next.provenance['object_cache'], isNull);
    expect(next.checkoutDirectory.path, isNot(result.checkoutDirectory.path));
    expect(await next.checkoutDirectory.exists(), isFalse);
    expect(await File(result.executablePath).exists(), isTrue);
    final managed = result.checkoutDirectory.parent.parent;
    for (final path in ['CMakeLists.txt', 'added.txt', 'ignored.txt']) {
      final existing = managed.listSync().map((entry) => entry.path).toSet();
      addedPath = path;
      await expectLater(
        builder.build(
          EngineSourceBuildRequest(source: source.path, name: 'keep user edit'),
          DecisionCancellation(),
        ),
        throwsA(
          isA<EngineSourceBuildException>().having(
            (error) => error.message,
            'message',
            contains('新增或修改'),
          ),
        ),
      );
      final job = managed.listSync().singleWhere(
        (entry) => !existing.contains(entry.path),
      );
      expect(
        await File('${job.path}/source/$path').readAsString(),
        'user edit',
      );
    }
    expect(await File('${source.path}/.git/config').readAsString(), oldConfig);
    expect(await git(['status', '--porcelain']), before);
  });

  test('native process returns actual exit7 and cancellation kills owned descendants only', () async {
    final root = await _temp('gmd-source-native-');
    addTearDown(() => root.delete(recursive: true));
    final code = File('${root.path}/process.c');
    await code.writeAsString(r"""
#include <unistd.h>
#include <stdio.h>
#include <string.h>
int main(int argc,char **argv) {
  if(argc>1 && !strcmp(argv[1],"exit7")) return 7;
  pid_t child=fork();
  if(child==0) { sleep(60); return 0; }
  printf("%d\n", child); fflush(stdout);
  sleep(60); return 0;
}
""");
    final binary = '${root.path}/process';
    final compile = await Process.run('/usr/bin/xcrun', [
      'clang',
      code.path,
      '-o',
      binary,
    ]);
    expect(compile.exitCode, 0, reason: '${compile.stderr}');
    final io = NativeEngineSourceProcessIO();
    final exited = await io.start(binary, [
      'exit7',
    ], workingDirectory: root.path);
    final stderr = exited.stderr.drain<void>();
    final stdout = exited.stdout.drain<void>();
    expect(await exited.exited, 7);
    await Future.wait([stderr, stdout]);
    expect(exited.groupAlive, isFalse);
    final peer = await Process.start('/bin/sleep', ['60']);
    final held = await io.start(binary, [], workingDirectory: root.path);
    final first = await held.stdout
        .transform(const SystemEncoding().decoder)
        .transform(const LineSplitter())
        .first;
    final descendant = int.parse(first.trim());
    final errors = held.stderr.drain<void>();
    try {
      expect(held.killGroup(ProcessSignal.sigterm), isTrue);
      await held.exited.timeout(const Duration(seconds: 5));
      await errors;
      final watch = Stopwatch()..start();
      while (held.groupAlive && watch.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(held.groupAlive, isFalse);
      expect(Process.killPid(descendant, ProcessSignal.sigcont), isFalse);
      expect(peer.kill(ProcessSignal.sigcont), isTrue);
    } finally {
      if (held.groupAlive) held.killGroup(ProcessSignal.sigkill);
      peer.kill(ProcessSignal.sigterm);
      await peer.exitCode;
    }
  });

  test('cancel and close terminate only owned build process groups', () async {
    final root = await _temp('gmd-source-cancel-');
    addTearDown(() => root.delete(recursive: true));
    final io = _FixtureIO(holdBuild: true);
    final builder = EngineSourceBuilder(
      root,
      io: io,
      cmakePath: '/fixture/cmake',
    );
    final cancellation = DecisionCancellation();
    final pending = builder.build(
      EngineSourceBuildRequest(source: '/fixture/source', name: 'source'),
      cancellation,
    );
    final cancelled = expectLater(
      pending,
      throwsA(isA<EngineSourceBuildCancelled>()),
    );
    await io.buildStarted.future;
    await builder.close();
    await cancelled;
    expect(io.held!.killed, isTrue);
    expect(io.held!.groupAlive, isFalse);
    final job = root.listSync().whereType<Directory>().single;
    expect(await Directory('${job.path}/source').exists(), isTrue);
    expect(await File('${job.path}/build-receipt.json').exists(), isFalse);
  });

  test('failed build deletes build directory while preserving source and failure.json, and removeManagedBuildDirectory cleans job', () async {
    final root = await _temp('gmd-source-cleanup-');
    addTearDown(() => root.delete(recursive: true));
    final builder = EngineSourceBuilder(
      root,
      io: _FixtureIO(failBuild: true),
      cmakePath: '/fixture/cmake',
    );
    addTearDown(builder.close);
    await expectLater(
      builder.build(
        EngineSourceBuildRequest(source: '/fixture/source', name: 'broken'),
        DecisionCancellation(),
      ),
      throwsA(isA<EngineSourceBuildException>()),
    );
    final job = root.listSync().whereType<Directory>().single;
    expect(await Directory('${job.path}/source').exists(), isTrue);
    expect(await File('${job.path}/failure.json').exists(), isTrue);
    expect(await Directory('${job.path}/build').exists(), isFalse);

    // removeManagedBuildDirectory removes a verified managed llama-source-* job.
    await builder.removeManagedBuildDirectory({
      'build_directory': '${job.path}/build',
    });
    expect(await job.exists(), isFalse);
  });

  test(
    'EngineCatalog removal deletes managed llama-source directory',
    () async {
      final root = await _temp('gmd-source-remove-');
      addTearDown(() => root.delete(recursive: true));
      final library = ModelLibrary();
      addTearDown(library.close);
      final processes = _FixtureIO();
      final inspect = _CatalogInspectIO(processes);
      final registry = File('${root.path}/registry.json');
      final sourcesDir = Directory('${root.path}/sources');
      final owner = EngineCatalog(
        library: library,
        officialEngine: LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/legacy'),
          io: inspect,
        ),
        useRegistry: ModelUseRegistry(library),
        registryFile: registry,
        io: inspect,
        sourceBuilder: EngineSourceBuilder(
          sourcesDir,
          io: processes,
          cmakePath: '/fixture/cmake',
        ),
      );
      addTearDown(owner.close);
      final entry = await owner.buildFromSource(
        EngineSourceBuildRequest(source: '/fixture/source', name: 'built'),
      );
      final jobDir = Directory(entry.sourceBuild!['build_directory']! as String)
          .parent;
      expect(await jobDir.exists(), isTrue);
      final plan = await owner.prepareRemoval(entry.id);
      await owner.remove(plan, confirmed: true);
      expect(await jobDir.exists(), isFalse);
      await owner.shutdown();
    },
  );
}

class _Command {
  const _Command(this.executable, this.arguments);
  final String executable;
  final List<String> arguments;
}

class _FixtureIO implements EngineSourceProcessIO {
  _FixtureIO({
    this.missingCmake = false,
    this.failBuild = false,
    this.holdBuild = false,
    this.failRecord = false,
    this.stderrInspection = false,
    this.failInspection = false,
    this.afterBuild,
    this.beforeInspection,
    this.readNmSymbols,
  });
  final bool missingCmake;
  final bool failBuild;
  final bool holdBuild;
  final bool failRecord;
  final bool stderrInspection;
  final bool failInspection;
  final void Function(Directory job)? afterBuild;
  final void Function(Directory job)? beforeInspection;
  final String Function(List<String> arguments)? readNmSymbols;
  final commands = <_Command>[];
  final buildStarted = Completer<void>();
  _Child? held;
  @override
  Future<EngineSourceProcess> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) async {
    commands.add(_Command(executable, List.of(arguments)));
    if (executable == '/usr/bin/which' && arguments.single == 'ccache') {
      return _Child('', 1);
    }
    if (executable == '/fixture/missing-cmake') {
      throw const ProcessException('cmake', [], 'not installed');
    }
    var output = '';
    var exit = 0;
    if (executable == '/usr/bin/uname') {
      output = 'arm64\n';
    } else if (executable == '/usr/bin/xcrun') {
      output = '/fixture/${arguments.last}\n';
    } else if (executable == '/usr/bin/file') {
      beforeInspection?.call(File(arguments.last).parent.parent.parent);
      output = 'Mach-O 64-bit executable arm64\n';
    } else if (executable == '/usr/bin/lipo') {
      output = 'arm64\n';
    } else if (executable == '/usr/bin/nm') {
      output =
          readNmSymbols?.call(arguments) ??
          '0000000100010000 S _ggml_metallib_start\n'
              '0000000100010040 S _ggml_metallib_end\n';
    } else if (arguments.contains('--help')) {
      if (failInspection) return _Child('runtime probe failed\n', 11);
      output = '--model --alias --host --port --ctx-size --batch-size --ubatch-size --parallel --n-gpu-layers --device\n';
    } else if (arguments.contains('--version')) {
      output =
          '${executable.contains('cmake')
              ? 'cmake version 3.31.12'
              : executable.endsWith('llama-server')
              ? 'version: 0.7.0-dev (build 12345, commit 012345678) built for Darwin arm64'
              : 'version: fixture'}\n';
    } else if (arguments.contains('clone')) {
      final checkout = Directory(arguments.last);
      await checkout.create(recursive: true);
      await File('${checkout.path}/CMakeLists.txt').writeAsString('fixture');
    } else if (arguments.contains('rev-parse')) {
      output = '0123456789abcdef0123456789abcdef01234567\n';
    } else if (arguments.contains('--build')) {
      if (holdBuild) {
        held = _Child('', null);
        buildStarted.complete();
        return held!;
      }
      if (failBuild) {
        exit = 7;
        output = 'compile failed\n';
        if (failRecord) {
          await Directory(
            '${Directory(arguments[arguments.indexOf('--build') + 1]).parent.path}/failure.json',
          ).create();
        }
      } else {
        final bin = await Directory(
          '${arguments[arguments.indexOf('--build') + 1]}/bin',
        ).create(recursive: true);
        final server = await File('${bin.path}/llama-server').writeAsString(
          '#!/bin/sh\n'
          r'cd "$(dirname "$0")" && test -f libllama.dylib && echo fixture runtime'
          '\n',
        );
        await Process.run('/bin/chmod', ['755', server.path]);
        await File('${bin.path}/libllama.dylib').writeAsString('dependency');
        await File('${bin.parent.path}/CMakeCache.txt').writeAsString(
          'GGML_METAL:BOOL=ON\nGGML_METAL_EMBED_LIBRARY:BOOL=ON\n',
        );
        afterBuild?.call(bin.parent.parent);
      }
    }
    if (stderrInspection &&
        executable.endsWith('llama-server') &&
        (arguments.contains('--version') || arguments.contains('--help'))) {
      return _Child('', exit, errorOutput: output);
    }
    return _Child(output, exit);
  }
}

class _Child implements EngineSourceProcess {
  _Child(String output, int? code, {String errorOutput = ''})
    : stdout = Stream.value(output.codeUnits),
      stderr = Stream.value(errorOutput.codeUnits) {
    if (code != null) ended.complete(code);
  }
  final ended = Completer<int>();
  bool killed = false;
  @override
  int get pid => 100001;
  @override
  final Stream<List<int>> stdout;
  @override
  final Stream<List<int>> stderr;
  @override
  Future<int> get exited => ended.future;
  @override
  bool get groupAlive => !ended.isCompleted;
  @override
  bool killGroup(ProcessSignal signal) {
    killed = true;
    if (!ended.isCompleted) ended.complete(143);
    return true;
  }
}

Future<Directory> _temp(String prefix) async {
  final root = await Directory.systemTemp.createTemp(prefix);
  return Directory(await root.resolveSymbolicLinks());
}

class _CatalogInspectIO implements EngineProcessIO {
  const _CatalogInspectIO(this.processes);
  final _FixtureIO processes;
  @override
  Future<EngineChild> start(String executable, List<String> args) =>
      throw UnsupportedError('no model launch');
  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> args, {
    required Duration timeout,
  }) async {
    final process = await processes.start(
      executable,
      args,
      workingDirectory: Directory.current.path,
    );
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();
    return EngineCommandResult(
      await process.exited,
      await stdout,
      await stderr,
    );
  }
}

// Inject a real filesystem operation boundary, not catalog/business state.
class _RegistryFile implements File {
  const _RegistryFile(this.file, this.onParentCreated);
  final File file;
  final void Function() onParentCreated;
  @override
  String get path => file.path;
  @override
  Uri get uri => file.uri;
  @override
  File get absolute => this;
  @override
  Directory get parent => _RegistryDirectory(file.parent, onParentCreated);
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) =>
      file.readAsString(encoding: encoding);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RegistryDirectory implements Directory {
  const _RegistryDirectory(this.directory, this.afterCreate);
  final Directory directory;
  final void Function() afterCreate;
  @override
  String get path => directory.path;
  @override
  Future<Directory> create({bool recursive = false}) async {
    final result = await directory.create(recursive: recursive);
    afterCreate();
    return result;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _RealGitIO implements EngineSourceProcessIO {
  const _RealGitIO(this.native, this.fixture);
  final NativeEngineSourceProcessIO native;
  final _FixtureIO fixture;
  @override
  Future<EngineSourceProcess> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) => executable == '/usr/bin/git'
      ? native.start(executable, arguments, workingDirectory: workingDirectory)
      : fixture.start(
          executable,
          arguments,
          workingDirectory: workingDirectory,
        );
}
