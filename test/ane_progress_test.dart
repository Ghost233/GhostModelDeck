import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/ane_progress.dart';
import 'package:ghost_model_deck/engines/ane_progress_io.dart';
import 'package:ghost_model_deck/engines/ane_cache.dart';
import 'package:ghost_model_deck/ui/ane_preparation_progress.dart';

void main() {
  final start = DateTime.utc(2026, 1, 1);
  DateTime at(int s) => start.add(Duration(seconds: s));
  const special =
      'ghost-ane-embed: coreai prepare: specializing bucket=512 bytes=2097152';
  const hit = 'ghost-ane-embed: coreai cache hit: bucket=64 key=abc';
  test(
    'weighted estimate requires history and telemetry, never grants readiness',
    () {
      final p = AneProgress(256, start: start);
      expect(p.buckets, [64, 512]);
      expect(p.observe(hit, start), isTrue);
      expect(p.observe(hit, at(1)), isFalse);
      expect(p.observe(special, at(10)), isTrue);
      expect(p.observe(special, at(11)), isFalse);
      expect(p.modelBytes, 2097152);
      expect(p.completed.keys, [64]);
      p.activity.update({42: 0}, at(10));
      p.activity.update({42: 1}, at(12));
      expect(p.activity.cpu, 50);
      expect(p.estimate(at(12)), isNull);
      p.weights.addAll({64: 10000, 512: 30000});
      expect(p.estimate(at(12)), (percent: 30, seconds: 28));
      expect(p.estimate(at(40)), isNull);
      expect(p.completed.length, 1);
      expect(
        p.observe(
          'ghost-ane-embed: coreai ready: bucket=512 state=cached bytes=2097152 compile_ms=39010',
          at(50),
        ),
        isTrue,
      );
      expect(p.compiledMs[512], 39010);
      expect(p.estimate(at(50)), isNull);
      expect(p.completed.length, 2);
    },
  );
  test('shared CPU seconds, replacement, quiet interval and recovery', () {
    final values = compilerTimes(
      ' 72  1:02:03.12 /System/ANECompilerService\n42 0:01.00 /bin/other',
    );
    expect(
      compilerTimes(' 73 1-00:01:02.00 /System/ANECompilerService')[73],
      86462,
    );
    expect(values.keys, [72]);
    expect(values[72], closeTo(3723.12, 0.001));
    final a = CompilerActivity();
    for (int i = 0; i <= 90; i += 2) {
      a.update({10: 123}, at(i));
    }
    expect(a.quiet(at(90)), isTrue);
    a.update({10: 124}, at(92));
    expect(a.quiet(at(92)), isFalse);
    expect(a.cpu, 50);
    expect(a.lastActive, at(92));
    a.update({20: 200}, at(94));
    expect(a.cpu, isNull);
    a.update({}, at(96));
    expect(a.quiet(at(96)), isFalse);
  });
  test('partial response cannot grant completion', () {
    final s = AneCacheSnapshot(
      supported: true,
      buckets: const [
        AneCacheBucket(tokens: 64, state: AneCacheBucketState.cached),
      ],
      checkedAt: start,
      ctxSize: 8192,
      action: AneCacheAction.prepare,
    );
    expect(s.allPrepared, isFalse);
  });
  test(
    'history deduplicates manifests and counts only matching non-link files',
    () async {
      final dir = await Directory.systemTemp.createTemp('ane-timing-');
      addTearDown(() => dir.delete(recursive: true));
      final store = AneArtifacts(dir, 'model', File('${dir.path}/old.json'));
      final entry = store.entry(64);
      await entry.create();
      final manifest = File('${entry.path}/manifest.json');
      Future<File> record(int i) => manifest.writeAsString(
        jsonEncode({
          'source_sha256': 'model',
          'cache_key': aneKey('model', 64),
          'compiled_at': at(i).toIso8601String(),
          'bucket_tokens': 64,
          'compile_ms': 1000 + i,
        }),
      );
      await record(1);
      await store.save(await store.samples());
      expect((await store.samples())[64]!.length, 1);
      for (int i = 2; i <= 7; i++) {
        final prior = await store.samples();
        await record(i);
        await store.save(prior);
      }
      expect((await store.samples())[64]!.length, 5);
      await Link('${entry.path}/link').create(store.history.path);
      expect(await store.bytes([64]), await manifest.length());
      expect(await store.bytes([512]), isNull);
      await manifest.writeAsString('broken');
      expect((await store.samples())[64]!.length, 5);
    },
  );
  testWidgets(
    'slow compile admits no fake percent without a sample or after overrun',
    (tester) async {
      final now = DateTime.now();
      final p = AneProgress(512)
        ..observe(hit, now)
        ..observe(special, now.subtract(const Duration(seconds: 10)))
        ..weights.addAll({64: 10000, 512: 30000});
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AnePreparationProgress(
              phase: p.phase!,
              progress: p,
              detailed: true,
            ),
          ),
        ),
      );
      expect(find.textContaining('活动未知'), findsOneWidget);
      expect(find.textContaining('已完成 1/2 档'), findsOneWidget);
      p.activity.update({10: 3}, now.subtract(const Duration(seconds: 2)));
      p.activity.update({10: 4}, now);
      await p.finish();
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('预计还需'), findsOneWidget);
      expect(find.textContaining('50.0%'), findsOneWidget);
      p.compileStart = now.subtract(const Duration(minutes: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('超过历史均值'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        isNull,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
