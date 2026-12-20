import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/engines/managed_engine_release.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';

void main() {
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
