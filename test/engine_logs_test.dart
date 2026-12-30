import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_logs.dart';

class _Source implements EngineLogSource {
  @override
  final engineLogs = EngineLogBuffer(limit: 3);
}

Future<void> _emit(
  EngineLogBuffer buffer,
  String engine,
  String message,
) async {
  buffer.capture(
    Stream.value(utf8.encode(message)),
    engine: engine,
    instance: 'model-$engine',
    channel: 'stderr',
  );
  await Future<void>.delayed(Duration.zero);
}

void main() {
  test('首次写入突发 50001 行会滚动，不能按面板容量提前丢弃', () async {
    final dir = await Directory.systemTemp.createTemp('gmd-log-burst-');
    addTearDown(() => dir.delete(recursive: true));
    final files = EngineLogFiles(dir);
    final buffer = EngineLogBuffer(files: files);
    addTearDown(buffer.close);
    await _emit(buffer, 'A', List.generate(50001, (i) => 'line-$i').join('\n'));
    await files.close();
    expect(buffer.entries.length, 50000);
    expect(buffer.entries.first.message, 'line-1');
    final previous = await File('${dir.path}/engine.1.log').readAsLines();
    expect(previous.length, 50000);
    expect(previous.first, endsWith('line-0'));
    expect(previous.last, endsWith('line-49999'));
    expect(await File('${dir.path}/engine.log').readAsLines(), [
      endsWith('line-50000'),
    ]);
  });
  test('重启续写，两个引擎共用五个文件并按行数滚动', () async {
    final dir = await Directory.systemTemp.createTemp('gmd-engine-logs-');
    addTearDown(() => dir.delete(recursive: true));
    final first = EngineLogFiles(dir, lineLimit: 2);
    final a = EngineLogBuffer(files: first);
    addTearDown(a.close);
    await _emit(a, 'A', 'first');
    await first.close();
    final next = EngineLogFiles(dir, lineLimit: 2);
    a.files = next;
    final b = EngineLogBuffer(files: next);
    addTearDown(b.close);
    await _emit(b, 'B', 'second');
    await next.flush();
    final active = File('${dir.path}/engine.log');
    expect(await active.readAsLines(), [endsWith('first'), endsWith('second')]);
    await _emit(a, 'A', List.generate(11, (i) => '事件$i').join('\n'));
    await _emit(b, 'B', '原文示例：测试令牌');
    await next.close();
    expect(await dir.list().length, 5);
    for (int i = 0; i < 5; i++) {
      final f = i == 0 ? active : File('${dir.path}/engine.$i.log');
      final rows = await f.readAsLines();
      expect(rows.length, 2);
      expect(rows.first, endsWith('事件${10 - i * 2}'));
      expect((await f.stat()).mode & 63, 0);
    }
    expect(
      (await active.readAsLines()).last,
      endsWith('[B] [model-B] stderr 原文示例：测试令牌'),
    );
  });
  test('文件恰好达到字节限制后在下一条之前滚动', () async {
    final dir = await Directory.systemTemp.createTemp('gmd-log-bytes-');
    addTearDown(() => dir.delete(recursive: true));
    final entry = EngineLogEntry('A', '模型', 'stdout', '🙂');
    final size = entry.byteSize + 1;
    final files = EngineLogFiles(dir, byteLimit: size * 2);
    files.add(entry);
    files.add(entry);
    files.add(entry);
    await files.close();
    expect(await File('${dir.path}/engine.log').length(), size);
    expect(await File('${dir.path}/engine.1.log').length(), size * 2);
  });
  test('原文 UTF-8 字节计入上限，跨引擎合并与重新订阅不重复', () async {
    final a = _Source(), b = _Source();
    await _emit(a.engineLogs, 'A', '旧');
    await _emit(b.engineLogs, 'B', '中🙂');
    await _emit(a.engineLogs, 'A', '新');
    final expected = [b.engineLogs.entries.last, a.engineLogs.entries.last];
    final bytes = utf8
        .encode(expected.map((e) => '${e.header}${e.message}').join('\n'))
        .length;
    final feed = EngineLogFeed(byteLimit: bytes);
    addTearDown(feed.close);
    addTearDown(a.engineLogs.close);
    addTearDown(b.engineLogs.close);
    feed.attach([a, b]);
    feed.attach([b]);
    feed.attach([a, b]);
    expect(feed.entries, expected);
    expect(feed.byteSize, bytes);
    await _emit(b.engineLogs, 'B', '又一行🚀');
    expect(feed.entries.single.message, '又一行🚀');
    expect(feed.byteSize, lessThanOrEqualTo(bytes));
    final buffer = EngineLogBuffer(byteLimit: bytes);
    addTearDown(buffer.close);
    await _emit(buffer, 'A', '旧\n中🙂\n新');
    expect(buffer.entries.map((e) => e.message), ['中🙂', '新']);
    expect(buffer.byteSize, bytes);
  });
  test('字节限制对单引擎和合并面板同时生效', () async {
    final defaults = EngineLogBuffer();
    addTearDown(defaults.close);
    expect(defaults.limit, 50000);
    expect(defaults.byteLimit, 50 * 1024 * 1024);
    final buffer = EngineLogBuffer(byteLimit: 2 * 1024 * 1024);
    final feed = EngineLogFeed(byteLimit: 2 * 1024 * 1024);
    addTearDown(feed.close);
    addTearDown(buffer.close);
    feed.attach([_FixedSource(buffer)]);
    await _emit(
      buffer,
      'A',
      List.generate(60, (i) => '$i ${'汉' * 15000}').join('\n'),
    );
    expect(buffer.entries.length, lessThan(60));
    expect(feed.entries, buffer.entries);
    expect(feed.entries.last.message, startsWith('59 '));
    expect(feed.byteSize, lessThanOrEqualTo(2 * 1024 * 1024));
    expect(feed.byteSize, buffer.byteSize);
  });
  test('chunks preserve UTF-8 and retain original lines', () async {
    final buffer = EngineLogBuffer();
    addTearDown(buffer.close);
    final bytes = utf8.encode(
      '加载完成\r\nraw private-key authorization: Bearer other-key\n尾行',
    );
    buffer.capture(
      Stream.fromIterable(bytes.map((byte) => [byte])),
      engine: 'Splash',
      instance: 'h2o',
      channel: 'stdout',
    );
    await Future<void>.delayed(Duration.zero);
    expect(buffer.entries.map((entry) => entry.message), [
      '加载完成',
      'raw private-key authorization: Bearer other-key',
      '尾行',
    ]);
    expect(
      buffer.entries.every(
        (entry) => entry.instance == 'h2o' && entry.channel == 'stdout',
      ),
      isTrue,
    );
  });

  test(
    'bounded buffers discard oversized lines whole and ignore late output',
    () async {
      final buffer = EngineLogBuffer(limit: 2);
      final stream = StreamController<List<int>>();
      buffer.capture(
        stream.stream,
        engine: 'llama.cpp',
        instance: 'a',
        channel: 'stderr',
      );
      stream.add(utf8.encode('${'x' * 20000}secret\nready\rfinal\n'));
      await Future<void>.delayed(Duration.zero);
      expect(buffer.entries.map((entry) => entry.message), ['ready', 'final']);
      await _emit(buffer, 'llama.cpp', '${'x' * 17000}secret');
      expect(buffer.entries.last.message, '[日志行过长，已省略]');
      await buffer.close();
      stream.add(utf8.encode('late\n'));
      await stream.close();
      expect(buffer.entries.last.message, '[日志行过长，已省略]');
    },
  );

  test(
    'mixed feed orders sources, avoids duplicates and follows new providers',
    () async {
      final a = _Source(), b = _Source();
      final feed = EngineLogFeed(limit: 1000);
      addTearDown(() async {
        await feed.close();
        await a.engineLogs.close();
        await b.engineLogs.close();
      });
      await _emit(a.engineLogs, 'Splash', 'a1');
      await _emit(b.engineLogs, 'oMLX', 'b1');
      await _emit(a.engineLogs, 'Splash', 'a2');
      feed.attach([b, a]);
      feed.attach([a, b]);
      expect(feed.entries.map((entry) => entry.message), ['a1', 'b1', 'a2']);
      await _emit(b.engineLogs, 'oMLX', 'b2');
      expect(feed.entries.last.message, 'b2');
      feed.attach([b]);
      await _emit(a.engineLogs, 'Splash', 'detached');
      expect(feed.entries.last.message, 'b2');
      feed.attach([a, b]);
      expect(feed.entries.map((entry) => entry.message), [
        'a1',
        'b1',
        'a2',
        'b2',
        'detached',
      ]);
      for (var i = 0; i < 1005; i++) {
        await _emit(b.engineLogs, 'oMLX', '$i');
      }
      expect(feed.entries.length, 1000);
      expect(feed.entries.first.message, '5');
      expect(feed.entries.last.engine, 'oMLX');
      expect(b.engineLogs.entries.length, 3);
    },
  );

  test('live burst appends in order immediately and coalesces change notifications', () async {
    final source = _Source();
    final big = EngineLogBuffer(limit: 200);
    addTearDown(big.close);
    final feed = EngineLogFeed();
    addTearDown(feed.close);
    var notifications = 0;
    final sub = feed.changes.listen((_) => notifications++);
    addTearDown(sub.cancel);
    feed.attach([_FixedSource(big), source]);
    notifications = 0;

    for (var i = 0; i < 50; i++) {
      await _emit(big, 'Splash', 'burst-$i');
    }
    expect(feed.entries.length, 50);
    expect(feed.entries.last.message, 'burst-49');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(notifications, inInclusiveRange(1, 2));
  });
}

class _FixedSource implements EngineLogSource {
  _FixedSource(this.engineLogs);
  @override
  final EngineLogBuffer engineLogs;
}
