part of 'engine_logs.dart';

/// A single writer shared by all providers, independent of the monitor widget.
class EngineLogFiles {
  EngineLogFiles(
    this.directory, {
    this.lineLimit = _LogWindow.lines,
    this.byteLimit = _LogWindow.bytes,
  }) : assert(lineLimit > 0),
       assert(byteLimit > 0);
  static const fileCount = 5;
  final Directory directory;
  final int lineLimit;
  final int byteLimit;
  final _pending = ListQueue<EngineLogEntry>();
  int _pendingBytes = 0;
  Future<void>? _writing;
  int _lines = 0, _bytes = 0;
  bool _ready = false;
  bool _closed = false;
  bool _warned = false;

  File _file(int index) =>
      File('${directory.path}/engine${index == 0 ? '' : '.$index'}.log');

  void add(EngineLogEntry entry) {
    if (_closed) return;
    // Never block native stdout/stderr on a slow or unavailable disk.
    final size = entry.byteSize + 1;
    if (size > byteLimit) {
      _warn('单条日志超过文件上限');
      return;
    }
    while (_pending.isNotEmpty &&
        (_pending.length >= _LogWindow.lines * fileCount ||
            _pendingBytes + size > _LogWindow.bytes * 2)) {
      _pendingBytes -= _pending.removeFirst().byteSize + 1;
      _warn('写入积压，已丢弃最早的待写日志');
    }
    _pending.addLast(entry);
    _pendingBytes += size;
    _writing ??= Future<void>(_drain);
  }

  void _warn(String reason) {
    if (!_warned) stderr.writeln('引擎日志：$reason');
    _warned = true;
  }

  Future<void> _drain() async {
    try {
      while (_pending.isNotEmpty) {
        if (!_ready) await _prepare();
        final batch = BytesBuilder(copy: false);
        while (_pending.isNotEmpty && batch.length < 256 * 1024) {
          final e = _pending.first;
          final size = e.byteSize + 1;
          if (_lines >= lineLimit || _bytes + size > byteLimit) {
            if (batch.isNotEmpty) break;
            await _rotate();
            continue;
          }
          _pending.removeFirst();
          _pendingBytes -= size;
          // The panel renders the header above the message. Files use a space
          // in its place, so one captured line occupies one physical record.
          final header = e.header.trimRight().replaceAll(
            RegExp(r'[\r\n]'),
            ' ',
          );
          batch.add(utf8.encode('$header ${e.message}\n'));
          _lines++;
          _bytes += size;
        }
        await _file(0).writeAsBytes(batch.takeBytes(), mode: FileMode.append);
        _warned = false;
      }
    } on Exception catch (error) {
      _ready = false;
      _pending.clear();
      _pendingBytes = 0;
      _warn(
        '写入失败，面板仍可查看日志（${error is FileSystemException ? error.osError?.errorCode ?? error.message : error.runtimeType}）',
      );
    } finally {
      _writing = null;
    }
  }

  Future<void> _restrict(String path, String mode) async {
    final result = await Process.run('/bin/chmod', [mode, path]);
    if (result.exitCode != 0) throw FileSystemException('无法设置日志权限', path);
  }

  Future<void> _prepare() async {
    await directory.create(recursive: true);
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException('日志目录不可用');
    }
    await _restrict(directory.path, '700');
    for (var i = 0; i < fileCount; i++) {
      final type = await FileSystemEntity.type(
        _file(i).path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw FileSystemException('日志路径不是普通文件');
      }
    }
    final active = _file(0);
    if (!await active.exists()) await active.create(exclusive: true);
    await _restrict(active.path, '600');
    _bytes = await active.length();
    _lines = 0;
    if (_bytes > 0 && _bytes < byteLimit) {
      var last = 0;
      await for (final chunk in active.openRead()) {
        for (final byte in chunk) {
          if (byte == 10) _lines++;
        }
        last = chunk.last;
      }
      // Rotate a partial last record after a crash.
      if (last != 10) _lines = lineLimit;
    }
    _ready = true;
  }

  Future<void> _rotate() async {
    for (int i = fileCount - 1; i > 0; i--) {
      final older = _file(i - 1);
      if (await older.exists()) await older.rename(_file(i).path);
    }
    await _file(0).create(exclusive: true);
    await _restrict(_file(0).path, '600');
    _bytes = 0;
    _lines = 0;
  }

  Future<void> flush() async {
    await _writing;
  }

  Future<void> close() async {
    _closed = true;
    await flush();
  }
}
