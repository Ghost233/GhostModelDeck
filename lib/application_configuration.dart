import 'dart:convert';
import 'dart:io';

import 'atomic_json_file.dart';
import 'library_directory_settings.dart';

/// Initializes the current application configuration without importing old data.
/// Model files, engine installations and historical results are never traversed.
class ApplicationConfiguration {
  ApplicationConfiguration({required this.directory});

  final Directory directory;
  Future<void>? _preparing;
  static const _profile = 'saved-instances-v1';

  Future<void> prepare() => _preparing ??= _prepare().whenComplete(() {
    _preparing = null;
  });

  Future<void> _prepare() async {
    final marker = File('${directory.path}/configuration-profile.json');
    if (await FileSystemEntity.type(marker.path, followLinks: false) ==
        FileSystemEntityType.file) {
      Object? value;
      var parsed = false;
      try {
        value = jsonDecode(await marker.readAsString());
        parsed = true;
      } on FormatException {
        await AtomicJsonFile(marker).quarantineCorrupt();
      }
      if (parsed) {
        if (value is! Map || value['profile'] != _profile) {
          throw const FormatException('应用配置版本无效');
        }
        return;
      }
    }
    final downloadPath = await LibraryDirectorySettings.defaultDirectory();
    final initial = <String, Map<String, Object?>>{
      'settings.json': {
        'schema': 2,
        'downloadPath': downloadPath,
        'libraryPaths': [downloadPath],
      },
      'download-preferences.json': {'source': 'hf'},
      'engines.json': {'schema': 1, 'linked': <Object?>[]},
      'jev_models.json': {'schema': 1, 'models': <Object?>[]},
      'public_models.json': {
        'schema': 2,
        'enabled': <Object?>[],
        'publicIds': <String, String>{},
      },
      'startup-models.json': {'schema': 1, 'entries': <Object?>[]},
      'launch-instances.json': {'schema': 1, 'instances': <Object?>[]},
    };
    await directory.create(recursive: true);
    for (final entry in initial.entries) {
      final target = File('${directory.path}/${entry.key}');
      final entityType = await FileSystemEntity.type(
        target.path,
        followLinks: false,
      );
      if (entityType == FileSystemEntityType.notFound) {
        await _write(entry.key, entry.value);
      } else if (entityType == FileSystemEntityType.file) {
        if (await _matchesCurrentSchema(entry.key, target)) {
          continue;
        }
        await AtomicJsonFile(target).quarantineCorrupt(suffix: 'legacy');
        await _write(entry.key, entry.value);
      } else {
        await _write(entry.key, entry.value);
      }
    }
    // Publish the marker last: failed initialization remains visibly retryable.
    await _write('configuration-profile.json', {'profile': _profile});
  }

  Future<bool> _matchesCurrentSchema(String name, File target) async {
    try {
      final decoded = jsonDecode(await target.readAsString());
      if (decoded is! Map) return false;
      return switch (name) {
        'settings.json' =>
          decoded['schema'] == 2 &&
              decoded['downloadPath'] is String &&
              decoded['libraryPaths'] is List,
        'download-preferences.json' => decoded['source'] is String,
        'engines.json' =>
          decoded['schema'] is int &&
              (decoded['schema'] as int) >= 1 &&
              (decoded['schema'] as int) <= 5 &&
              decoded['linked'] is List,
        'jev_models.json' =>
          decoded['schema'] == 1 && decoded['models'] is List,
        'public_models.json' =>
          decoded['schema'] == 2 &&
              decoded['enabled'] is List &&
              decoded['publicIds'] is Map,
        'startup-models.json' =>
          decoded['schema'] == 1 && decoded['entries'] is List,
        'launch-instances.json' =>
          decoded['schema'] == 1 && decoded['instances'] is List,
        _ => false,
      };
    } catch (_) {
      return false;
    }
  }

  Future<void> _write(String name, Map<String, Object?> value) =>
      AtomicJsonFile(File('${directory.path}/$name')).writeJson(value);
}
