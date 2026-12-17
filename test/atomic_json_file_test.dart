import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/storage/atomic_json_file.dart';

void main() {
  test('concurrent writes serialize cleanly and leave no temp files', () async {
    final root = await Directory.systemTemp.createTemp('gmd-atomic-json-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/config.json');
    final atomic = AtomicJsonFile(file);

    await Future.wait([
      for (var i = 0; i < 16; i++)
        atomic.writeJson({'index': i, 'payload': 'item-$i'}),
    ]);

    final decoded = jsonDecode(await file.readAsString()) as Map;
    expect(decoded['index'], isA<int>());
    final leftovers = root
        .listSync(followLinks: false)
        .where((e) => e.path.contains('.tmp.'));
    expect(leftovers, isEmpty);
  });

  test(
    'quarantineCorrupt moves corrupt file aside and returns backup',
    () async {
      final root = await Directory.systemTemp.createTemp('gmd-quarantine-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/prefs.json');
      await file.writeAsString('{corrupt');
      final atomic = AtomicJsonFile(file);

      final backup = await atomic.quarantineCorrupt();
      expect(backup, isNotNull);
      expect(await backup!.exists(), isTrue);
      expect(await file.exists(), isFalse);
      expect(await atomic.quarantineCorrupt(), isNull);
    },
  );
}
