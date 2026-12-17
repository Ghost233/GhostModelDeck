import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'atomic_json_file.dart';
import 'model_downloader.dart';

class DownloadPreferences extends ChangeNotifier {
  DownloadPreferences({required this.file});

  factory DownloadPreferences.user() => DownloadPreferences(
    file: File(
      '${_home()}/Library/Application Support/'
      'GhostModelDeck/download-preferences.json',
    ),
  );

  final File file;
  DownloadSource _source = DownloadSource.hf;
  DownloadSource get source => _source;
  String? _loadWarning;
  String? get loadWarning => _loadWarning;

  static String _home() {
    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) throw StateError('无法读取用户目录');
    return home;
  }

  Future<void> load() async {
    if (!await file.exists()) return;
    try {
      final data = jsonDecode(await file.readAsString());
      if (data is! Map || data['source'] is! String) {
        throw const FormatException('下载来源偏好格式无效');
      }
      _source = DownloadSource.values.byName(data['source'] as String);
      _loadWarning = null;
      notifyListeners();
    } catch (error) {
      if (error is! FormatException &&
          error is! TypeError &&
          error is! ArgumentError) {
        rethrow;
      }
      await AtomicJsonFile(file).quarantineCorrupt();
      _source = DownloadSource.hf;
      _loadWarning = '下载来源偏好文件已损坏，已备份并恢复默认设置';
      notifyListeners();
    }
  }

  Future<void> saveSource(DownloadSource source) async {
    await AtomicJsonFile(file).writeJson({'source': source.name});
    _loadWarning = null;
    _source = source;
    notifyListeners();
  }
}
