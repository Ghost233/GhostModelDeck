import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/storage/application_configuration.dart';
import 'package:ghost_model_deck/storage/download_preferences.dart';
import 'package:ghost_model_deck/storage/library_directory_settings.dart';
import 'package:ghost_model_deck/storage/model_downloader.dart';

void main() {
  test(
    'invalid profile reports an error without overwriting configuration',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'gmd-invalid-profile-',
      );
      addTearDown(() => root.delete(recursive: true));
      final marker = File('${root.path}/configuration-profile.json');
      await marker.writeAsString('{"profile":"unexpected"}');
      final settings = File('${root.path}/settings.json');
      await settings.writeAsString('saved configuration');
      await expectLater(
        ApplicationConfiguration(directory: root).prepare(),
        throwsFormatException,
      );
      expect(await settings.readAsString(), 'saved configuration');
    },
  );

  test(
    'failed initialization stays retryable and does not publish a profile',
    () async {
      final root = await Directory.systemTemp.createTemp('gmd-config-retry-');
      addTearDown(() => root.delete(recursive: true));
      final obstruction = await Directory('${root.path}/settings.json')
          .create();
      final configuration = ApplicationConfiguration(directory: root);
      await expectLater(
        configuration.prepare(),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        await File('${root.path}/configuration-profile.json').exists(),
        isFalse,
      );
      await obstruction.delete();
      await configuration.prepare();
      expect(
        await LibraryDirectorySettings(file: File('${root.path}/settings.json'))
            .load(),
        isNotEmpty,
      );
    },
  );

  test(
    'fresh configuration preserves assets and saved settings on reopen',
    () async {
      final root = await Directory.systemTemp.createTemp('gmd-configuration-');
      addTearDown(() => root.delete(recursive: true));
      final app = await Directory('${root.path}/app').create();
      final preserved = <File>[
        File('${root.path}/models/weights.gguf'),
        File('${app.path}/engines/source/checkout/model.cpp'),
        File('${app.path}/engines/llama.cpp/build/llama-server'),
        File('${app.path}/benchmark-runs/history/results.json'),
      ];
      for (final file in preserved) {
        await file.parent.create(recursive: true);
        await file.writeAsString('preserve ${file.path}');
      }
      for (final name in [
        'settings.json',
        'engines.json',
        'jev_models.json',
        'public_models.json',
        'startup-models.json',
        'launch-instances.json',
      ]) {
        await File('${app.path}/$name').writeAsString('old configuration');
      }

      await ApplicationConfiguration(directory: app).prepare();
      final settings = LibraryDirectorySettings(
        file: File('${app.path}/settings.json'),
      );
      final models = await Directory('${root.path}/selected models').create();
      await settings.save(models.path);
      final preferences = DownloadPreferences(
        file: File('${app.path}/download-preferences.json'),
      );
      addTearDown(preferences.dispose);
      await preferences.saveSource(DownloadSource.lmStudio);

      await ApplicationConfiguration(directory: app).prepare();
      expect(
        await LibraryDirectorySettings(file: settings.file).load(),
        models.path,
      );
      final reopened = DownloadPreferences(file: preferences.file);
      addTearDown(reopened.dispose);
      await reopened.load();
      expect(reopened.source, DownloadSource.lmStudio);
      for (final file in preserved) {
        expect(await file.readAsString(), 'preserve ${file.path}');
      }
      expect(
        await File('${app.path}/launch-instances.json').readAsString(),
        '{"schema":1,"instances":[]}',
      );
    },
  );

  test('missing or corrupt profile marker preserves valid current-schema configurations', () async {
    final root = await Directory.systemTemp.createTemp('gmd-preserve-cfg-');
    addTearDown(() => root.delete(recursive: true));
    final settings = File('${root.path}/settings.json');
    const customSettings =
        '{"schema":2,"downloadPath":"/custom/dl","libraryPaths":["/custom/dl","/custom/lib"]}';
    await settings.writeAsString(customSettings);
    final prefs = File('${root.path}/download-preferences.json');
    await prefs.writeAsString('{"source":"lmStudio"}');
    final instances = File('${root.path}/launch-instances.json');
    await instances.writeAsString('{"schema":1,"instances":[{"id":"keep"}]}');

    // Missing configuration-profile.json must preserve valid configs.
    await ApplicationConfiguration(directory: root).prepare();
    expect(await settings.readAsString(), customSettings);
    expect(await prefs.readAsString(), '{"source":"lmStudio"}');
    expect(
      await instances.readAsString(),
      '{"schema":1,"instances":[{"id":"keep"}]}',
    );
    expect(await File('${root.path}/engines.json').exists(), isTrue);

    // Corrupt (unparseable) marker is quarantined without overwriting valid configs.
    final marker = File('${root.path}/configuration-profile.json');
    await marker.writeAsString('{broken-json');
    await ApplicationConfiguration(directory: root).prepare();
    expect(await settings.readAsString(), customSettings);
    expect(
      root.listSync().where((e) => e.path.contains('.corrupt.')),
      isNotEmpty,
    );
  });
}
