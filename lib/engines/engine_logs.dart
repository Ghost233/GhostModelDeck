import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

part 'engine_log_files.dart';

abstract interface class EngineLogSource {
  EngineLogBuffer get engineLogs;
}

class EngineLogEntry {
  EngineLogEntry(
    this.engine,
    this.instance,
    this.channel,
    this.message, {
    this.pid,
  }) : sequence = _nextSequence++,
       time = DateTime.now();

  static int _nextSequence = 0;
  final int? pid;
  final int sequence;
  final DateTime time;
  final String engine;
  final String instance;
  final String channel;
  final String message;
  late final int byteSize =
      utf8.encode(header).length + utf8.encode(message).length;
  String get header {
    String pad(int value, [int width = 2]) =>
        value.toString().padLeft(width, '0');
    final stamp =
        '${pad(time.hour)}:${pad(time.minute)}:${pad(time.second)}.${pad(time.millisecond, 3)}';
    return '$stamp [$engine] [$instance] $channel\n';
  }
}

// Size matches the copyable UTF-8 text, including separators between entries.
mixin _LogWindow {
  static const lines = 50000;
  static const bytes = 50 * 1024 * 1024;
  int get limit;
  int get byteLimit;
  final _entries = ListQueue<EngineLogEntry>();
  int _byteSize = 0;
  int get byteSize => _byteSize;
  bool _retain(EngineLogEntry entry) {
    if (entry.byteSize > byteLimit) return false;
    _byteSize += entry.byteSize + (_entries.isEmpty ? 0 : 1);
    _entries.addLast(entry);
    while (_entries.length > limit || _byteSize > byteLimit) {
      _byteSize -= _entries.removeFirst().byteSize + 1;
    }
    return true;
  }
}

/// Each engine retains recent native output even while its page is hidden.
/// Native output remains verbatim. Diagnostic callbacks own their own filtering.
class EngineLogBuffer with _LogWindow {
  EngineLogFiles? files;
  EngineLogBuffer({
    this.files,
    this.limit = _LogWindow.lines,
    this.byteLimit = _LogWindow.bytes,
  }) : assert(limit > 0),
       assert(byteLimit > 0);
  @override
  final int limit;
  @override
  final int byteLimit;
  final _changes = StreamController<EngineLogEntry>.broadcast();
  List<EngineLogEntry> get entries => List.unmodifiable(_entries);
  Stream<EngineLogEntry> get changes => _changes.stream;

  void capture(
    Stream<List<int>> stream, {
    required String engine,
    required String instance,
    required String channel,
    int? pid,
    void Function(List<int>)? onBytes,
    void Function(String)? onLine,
  }) {
    void emit(String line) {
      if (_changes.isClosed || line.isEmpty) return;
      final entry = EngineLogEntry(engine, instance, channel, line, pid: pid);
      files?.add(entry);
      if (_retain(entry)) _changes.add(entry);
      onLine?.call(line);
    }

    final decoder = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(_LogLines(emit));
    // The process owns these streams until EOF. Keep draining after the buffer
    // closes so pipe backpressure cannot obstruct process shutdown.
    stream.listen(
      (bytes) {
        onBytes?.call(bytes);
        decoder.add(bytes);
      },
      onDone: decoder.close,
      onError: (Object error) => emit('日志读取失败：$error'),
    );
  }

  Future<void> close() => _changes.close();
}

/// Bound partial lines as well as retained entries. Discard an oversized line
/// whole instead of reporting fragments as separate records.
class _LogLines extends StringConversionSinkBase {
  _LogLines(this.emit);
  final void Function(String) emit;
  static const maxLength = 16384;
  String _pending = '';
  bool _discarding = false;

  @override
  void addSlice(String chunk, int start, int end, bool isLast) {
    add(chunk.substring(start, end));
    if (isLast) close();
  }

  @override
  void add(String chunk) {
    var start = 0;
    for (var i = 0; i <= chunk.length; i++) {
      if (i < chunk.length &&
          chunk.codeUnitAt(i) != 10 &&
          chunk.codeUnitAt(i) != 13) {
        continue;
      }
      if (!_discarding) {
        if (_pending.length + i - start > maxLength) {
          _pending = '';
          _discarding = true;
        } else {
          _pending += chunk.substring(start, i);
        }
      }
      if (i < chunk.length) {
        _flush();
        start = i + 1;
      }
    }
  }

  void _flush() {
    emit(_discarding ? '[日志行过长，已省略]' : _pending);
    _pending = '';
    _discarding = false;
  }

  @override
  void close() => _flush();
}

/// A bounded merged view, retaining observed output from removed providers too.
class EngineLogFeed with _LogWindow {
  EngineLogFeed({
    this.notifyInterval = const Duration(milliseconds: 50),
    this.limit = _LogWindow.lines,
    this.byteLimit = _LogWindow.bytes,
  }) : assert(limit > 0),
       assert(byteLimit > 0);
  final Duration notifyInterval;
  @override
  final int limit;
  @override
  final int byteLimit;
  final _subscriptions =
      <EngineLogBuffer, StreamSubscription<EngineLogEntry>>{};
  final _changes = StreamController<void>.broadcast();
  List<EngineLogEntry>? _snapshot;
  Timer? _notifyTimer;
  Stream<void> get changes => _changes.stream;
  List<EngineLogEntry> get entries => _snapshot ??= List.unmodifiable(_entries);

  void attach(Iterable<EngineLogSource> sources) {
    final buffers = sources.map((source) => source.engineLogs).toSet();
    for (final buffer in _subscriptions.keys.toList()) {
      if (!buffers.contains(buffer)) {
        unawaited(_subscriptions.remove(buffer)!.cancel());
      }
    }
    final additions = <EngineLogEntry>[];
    for (final buffer in buffers) {
      if (_subscriptions.containsKey(buffer)) continue;
      additions.addAll(buffer.entries);
      _subscriptions[buffer] = buffer.changes.listen(_append);
    }
    _merge(additions);
  }

  void _append(EngineLogEntry entry) {
    if (_changes.isClosed) return;
    if (_entries.isEmpty || entry.sequence > _entries.last.sequence) {
      if (!_retain(entry)) return;
      _snapshot = null;
      _scheduleNotify();
      return;
    }
    if (entry.sequence == _entries.last.sequence) return;
    _merge([entry], immediate: false);
  }

  void _merge(Iterable<EngineLogEntry> additions, {bool immediate = true}) {
    if (_changes.isClosed || additions.isEmpty) return;
    final bySequence = {for (final entry in _entries) entry.sequence: entry};
    for (final entry in additions) {
      bySequence[entry.sequence] = entry;
    }
    final sorted = bySequence.values.toList()
      ..sort((a, b) => a.sequence.compareTo(b.sequence));
    _entries.clear();
    _byteSize = 0;
    sorted.forEach(_retain);
    _snapshot = null;
    if (immediate) {
      _emitNow();
    } else {
      _scheduleNotify();
    }
  }

  void _scheduleNotify() {
    if (notifyInterval <= Duration.zero) {
      _emitNow();
      return;
    }
    if (_notifyTimer != null || _changes.isClosed) return;
    _notifyTimer = Timer(notifyInterval, _emitNow);
  }

  void _emitNow() {
    _notifyTimer?.cancel();
    _notifyTimer = null;
    if (!_changes.isClosed) _changes.add(null);
  }

  Future<void> close() async {
    _notifyTimer?.cancel();
    _notifyTimer = null;
    for (final subscription in _subscriptions.values) {
      await subscription.cancel();
    }
    await _changes.close();
  }
}
