import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/ane_startup.dart';
import 'package:ghost_model_deck/engines/engine_logs.dart';
import 'package:ghost_model_deck/ui/ane_startup_dialog.dart';

EngineLogEntry line(int pid, String message) => EngineLogEntry(
  'GhostAneEmbed',
  'embedding',
  'stderr',
  'ghost-ane-embed: $message',
  pid: pid,
);

void main() {
  test('Core AI hits never display a past specialization as current', () {
    final run = AneStartup.fromLogs([
      line(
        1,
        'coreai cache decision=hit action=load bucket_tokens=64 compile_ms=26896 load_ms=48',
      ),
      line(
        1,
        'gemma text bucket preloaded: state=loaded backend=coreai decision=hit action=load bucket_tokens=512 compile_ms=53169 load_ms=72',
      ),
      line(
        1,
        'gemma text bucket preloaded: state=loaded backend=coreai decision=miss action=specialize bucket_tokens=8192 conversion_ms=52 compile_ms=3210 function_load_ms=16 load_ms=3300',
      ),
    ]).single;
    expect(run.stages[64], ['Core AI 持久缓存命中', '加载 48 ms']);
    expect(run.stages[512], ['Core AI 持久缓存命中', '整档准备 72 ms']);
    expect(run.stages[8192], [
      '转换 52 ms',
      'Core AI 设备编译 3210 ms',
      '加载 16 ms',
      '整档准备 3300 ms',
    ]);
  });
  test(
    'separates conversion and compilation across launches of the same instance',
    () {
      final runs = AneStartup.fromLogs([
        line(
          1,
          'gemma gguf media text bucket conversion ready: decision=cache-hit bucket_tokens=8192',
        ),
        line(2, 'gemma gguf conversion decision=generated conversion_ms=180.3'),
        line(
          1,
          'gemma text bucket preloaded: bucket_tokens=8192 load_ms=180000.0 compile_calls=0',
        ),
        line(1, 'embedding engine ready: model=embeddinggemma-2'),
        line(
          2,
          'coreml cache decision=miss bucket_tokens=64 compile_calls=1 compile_ms=5 load_ms=34',
        ),
      ]).toList();
      expect(runs.first.stages[64], [
        '转换缓存 已转换 180 ms',
        'Core ML 编译 1 次 5 ms',
        '加载 34 ms',
      ]);
      expect(runs.last.stages[8192], [
        '转换缓存 命中',
        'Core ML 复用',
        '整档准备 180000 ms',
      ]);
      expect(runs.last.ready, isNotNull);
    },
  );
  test('pairs by thread and PID, never treats missing records as a hit', () {
    const evidence =
        '2026-12-30 21:38:52.535 Df ANECompilerService[45:ad] Start of compilation of network\n'
        '2026-12-30 21:39:06.089 Df ANECompilerService[45:ad] End of compilation of network\n'
        '2026-12-30 21:39:06.191 Df ghost-ane-embed[63:b] ProgramCreate';
    expect(aneCompilations(evidence, 63), [
      const Duration(milliseconds: 13554),
    ]);
    expect(aneCompilations(evidence, 64), isNull);
    expect(
      aneCompilations(evidence.replaceFirst('45:ad', '45:ff'), 63),
      isEmpty,
    );
    expect(
      aneCompilations(evidence.replaceFirst('06.191', '07.191'), 63),
      isEmpty,
    );
  });
  testWidgets('opens a selectable snapshot with explicit ANE uncertainty', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showAneStartup(context, [
              line(
                42,
                'coreml cache decision=hit bucket_tokens=64 load_ms=101 compile_calls=0',
              ),
            ]),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Core ML 复用 · 加载 101 ms'), findsOneWidget);
    expect(find.textContaining('仍可能重新编译'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
  });
}
