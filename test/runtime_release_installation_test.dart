import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/engines/managed_engine_release.dart';
import 'package:ghost_model_deck/engines/omlx_engine.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';

void main() {
  test(
    'a pending oMLX transfer leaves registration and progress independent',
    () async {
      final tmp = await Directory.systemTemp.createTemp('peer-install-');
      final root = Directory(await tmp.resolveSymbolicLinks());
      final library = ModelLibrary();
      final releases = _RuntimeClient();
      final io = _PausedDownload();
      final omlx = OmlxEngine(
        installationDirectory: Directory('${root.path}/omlx'),
        io: io,
      );
      final catalog = EngineCatalog(
        library: library,
        useRegistry: ModelUseRegistry(library),
        io: _EngineIO(),
        registryFile: File('${root.path}/engines.json'),
        officialEngine: LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/llama'),
        ),
        omlxEngine: omlx,
        releaseClient: releases,
      );
      final install = expectLater(
        omlx.install(),
        throwsA(isA<OmlxException>()),
      );
      try {
        final report = await io.started.future.timeout(
          const Duration(seconds: 5),
        );
        await Future<void>.delayed(Duration.zero);
        var broadcasts = 0;
        final sub = catalog.changes.listen((_) => broadcasts++);
        final tick = catalog.downloadChanges.first;
        report(4096);
        await tick.timeout(const Duration(seconds: 2));
        await Future<void>.delayed(Duration.zero);
        expect(catalog.installationTasks[EngineCatalog.omlxId]!.received, 4096);
        expect(broadcasts, 0);
        await sub.cancel();
        const channel = RuntimeReleaseChannel.ghostAneEmbed;
        final archive = await _fixture(root, releases, '0.1.0');
        await catalog
            .installManaged(channel.id, verifiedArchive: archive)
            .timeout(const Duration(seconds: 5));
        expect(
          catalog.installationTasks[channel.id]!.phase,
          EngineInstallPhase.complete,
        );
        expect(omlx.installationProgress!.active, isTrue);
      } finally {
        omlx.cancelInstallation();
        await install;
        await catalog.shutdown();
        catalog.close();
        library.close();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'managed updates retain stable configuration and reject bad checksums',
    () async {
      final temporary = await Directory.systemTemp.createTemp(
        'managed-ane-release-',
      );
      final root = Directory(await temporary.resolveSymbolicLinks());
      addTearDown(() => root.delete(recursive: true));
      final library = ModelLibrary();
      final useRegistry = ModelUseRegistry(library);
      final releases = _RuntimeClient();
      final io = _EngineIO();
      EngineCatalog create() => EngineCatalog(
        library: library,
        useRegistry: useRegistry,
        io: io,
        registryFile: File('${root.path}/engines.json'),
        officialEngine: LlamaEngine(
          library: library,
          installationDirectory: Directory('${root.path}/llama'),
          io: io,
        ),
        releaseClient: releases,
      );
      const channel = RuntimeReleaseChannel.ghostAneEmbed;
      var catalog = create();
      addTearDown(() async {
        await catalog.shutdown();
        catalog.close();
      });
      final first = await _fixture(root, releases, '0.1.0');
      await catalog.installManaged(channel.id, verifiedArchive: first);
      await catalog.saveLaunchDefaults(
        channel.id,
        EngineLaunchConfiguration(
          family: channel.family,
          formValues: const {'--ctx-size': '2048'},
        ),
      );
      final oldPath = catalog.providerFor(channel.id).executablePath;
      final second = await _fixture(root, releases, '0.1.1');
      final candidate = await catalog.checkManagedUpdate(channel.id);
      expect(candidate?.version, '0.1.1');
      await expectLater(
        catalog.updateManaged(
          channel.id,
          candidate: candidate,
          verifiedArchive: first,
        ),
        throwsFormatException,
      );
      expect(catalog.providerFor(channel.id).executablePath, oldPath);
      await catalog.updateManaged(
        channel.id,
        candidate: candidate,
        verifiedArchive: second,
      );
      expect(catalog.providerFor(channel.id).executablePath, isNot(oldPath));
      await catalog.shutdown();
      catalog.close();
      catalog = create();
      await catalog.refresh();
      expect(catalog.launchDefaultsFor(channel.id).contextLength, 2048);
      final current = catalog.state.entries.singleWhere(
        (entry) => entry.id == channel.id,
      );
      expect(current.version, 'v0.1.1');
      expect(current.status, LlamaInstallationStatus.installed);
      expect(current.source, EngineSource.managed);
      expect(await catalog.checkManagedUpdate(channel.id), isNull);
    },
  );
}

class _PausedDownload extends NativeOmlxProcessIO {
  final started = Completer<void Function(int)>();
  @override
  Future<void> downloadWithProgress(
    Uri url,
    File destination, {
    required DecisionCancellation cancellation,
    required void Function(int bytes) onProgress,
  }) async {
    started.complete(onProgress);
    await cancellation.whenCancelled;
    throw const OmlxException('cancelled');
  }
}

class _RuntimeClient extends ManagedEngineReleaseClient {
  late ManagedEngineRelease offered;
  @override
  Future<ManagedEngineRelease> latestRuntime(
    RuntimeReleaseChannel channel,
  ) async {
    if (!channel.accepts(offered)) throw StateError('wrong source');
    return offered;
  }
}

class _EngineIO extends NativeEngineProcessIO {
  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> args, {
    required Duration timeout,
  }) async {
    if (executable == '/usr/bin/file') {
      return const EngineCommandResult(0, 'Mach-O arm64', '');
    }
    if (executable == '/usr/bin/lipo') {
      return const EngineCommandResult(0, 'arm64', '');
    }
    if (args.single == '--version') {
      return EngineCommandResult(0, await File(executable).readAsString(), '');
    }
    return const EngineCommandResult(0, '--ctx-size <n>', '');
  }
}

Future<File> _fixture(
  Directory root,
  _RuntimeClient releases,
  String version,
) async {
  const channel = RuntimeReleaseChannel.ghostAneEmbed;
  final tag = 'v$version';
  final file = await File('${root.path}/$tag')
      .writeAsString('ghost-ane-embed $version');
  releases.offered = ManagedEngineRelease(
    family: channel.family,
    tag: tag,
    url: Uri.https(
      'github.com',
      '/${channel.repository}/releases/download/$tag/${channel.assetName(tag)}',
    ),
    sha256: (await sha256.bind(file.openRead()).first).toString(),
    sizeBytes: await file.length(),
  );
  return file;
}
