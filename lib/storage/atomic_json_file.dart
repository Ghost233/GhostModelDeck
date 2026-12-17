import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// Serializes JSON/text persistence for a single file path using a unique
/// sibling temporary file, `flush: true`, and atomic `rename`.
class AtomicJsonFile {
  const AtomicJsonFile(this.file);

  final File file;
  static final _queues = <String, Future<void>>{};
  static final _random = Random.secure();

  String get _queueKey {
    final abs = file.absolute.path;
    return abs.length > 1 && abs.endsWith('/')
        ? abs.substring(0, abs.length - 1)
        : abs;
  }

  static String _hex(int bytes) => List.generate(
    bytes,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<T> synchronized<T>(Future<T> Function() action) {
    final key = _queueKey;
    final previous = _queues[key] ?? Future<void>.value();
    final current = previous.then((_) => action());
    late final Future<void> sentinel;
    sentinel = current.then<void>((_) {}, onError: (Object _) {}).whenComplete(
      () {
        if (identical(_queues[key], sentinel)) {
          _queues.remove(key);
        }
      },
    );
    _queues[key] = sentinel;
    return current;
  }

  Future<void> writeString(String content) => synchronized(() async {
    await file.parent.create(recursive: true);
    final name = file.uri.pathSegments.lastWhere(
      (s) => s.isNotEmpty,
      orElse: () => 'file',
    );
    final temp = File(
      '${file.parent.path}/.$name.tmp.${DateTime.now().microsecondsSinceEpoch}.${_hex(8)}',
    );
    try {
      await temp.writeAsString(content, flush: true);
      await temp.rename(file.path);
    } catch (_) {
      try {
        if (await FileSystemEntity.type(temp.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await temp.delete();
        }
      } catch (_) {}
      rethrow;
    }
  });

  Future<void> writeJson(Object? value) => writeString(jsonEncode(value));

  Future<File?> quarantineCorrupt({
    String suffix = 'corrupt',
  }) => synchronized(() async {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type != FileSystemEntityType.file) return null;
    final backup = File(
      '${file.path}.$suffix.${DateTime.now().microsecondsSinceEpoch}.${_hex(4)}.bak',
    );
    await file.rename(backup.path);
    return backup;
  });
}
