import '../platform/managed_process_runner.dart';
import 'engine_logs.dart';

class AneStartup {
  AneStartup(this.first);
  final EngineLogEntry first;
  DateTime? ready;
  final stages = <int, List<String>>{};
  static final _field = RegExp(r'(?:^| )(\w+)=([\w.-]+)');

  static Iterable<AneStartup> fromLogs(List<EngineLogEntry> entries) {
    final runs = <int, AneStartup>{};
    for (final e in entries) {
      final pid = e.pid;
      if (pid == null || e.engine != 'GhostAneEmbed' || e.channel != 'stderr') {
        continue;
      }
      final line = e.message;
      if (line.startsWith('ghost-ane-embed listening on ') &&
          line.contains('loading EmbeddingGemma 2 GGUF') &&
          line.contains('embed_64')) {
        runs
            .putIfAbsent(pid, () => AneStartup(e))
            .stages
            .putIfAbsent(64, () => []);
        continue;
      }
      if (!line.startsWith('ghost-ane-embed: ')) continue;
      final run = runs.putIfAbsent(pid, () => AneStartup(e));
      if (run.ready != null) continue;
      if (line.startsWith('ghost-ane-embed: embedding engine ready:')) {
        run.ready = e.time;
        continue;
      }
      run._observe(line.substring('ghost-ane-embed: '.length));
    }
    return runs.values.where((r) => r.stages.isNotEmpty).toList().reversed;
  }

  void _observe(String line) {
    final coreAI = line.startsWith('coreai cache decision=');
    final main = coreAI || line.startsWith('coreml cache decision=');
    final conversion = line.startsWith('gemma gguf conversion decision=');
    final bucketConversion = line.startsWith(
      'gemma gguf media text bucket conversion ready:',
    );
    final loaded = line.startsWith('gemma text bucket preloaded:');
    final preparing = line.startsWith('gemma gguf text preparation:');
    if (!main && !conversion && !bucketConversion && !loaded && !preparing) {
      return;
    }
    final fields = {for (final m in _field.allMatches(line)) m[1]!: m[2]!};
    final tokens = conversion
        ? 64
        : int.tryParse(fields['bucket_tokens'] ?? '');
    if (tokens == null || tokens <= 0) return;
    final stage = stages.putIfAbsent(tokens, () => []);
    String time(String key) {
      final ms = double.tryParse(fields[key] ?? '');
      return ms == null || !ms.isFinite || ms < 0 ? '' : ' ${ms.round()} ms';
    }

    if (conversion || bucketConversion) {
      final result = switch (fields['decision']) {
        'cache-hit' => '命中',
        'generated' => '已转换',
        _ => '未知',
      };
      stage.insert(0, '转换缓存 $result${time('conversion_ms')}');
    } else if (coreAI || (loaded && fields['backend'] == 'coreai')) {
      final hit = fields['decision'] == 'hit' && fields['action'] == 'load';
      if (hit) {
        stage.add('Core AI 持久缓存命中');
      } else if (fields['action'] == 'specialize') {
        if (!main && fields.containsKey('conversion_ms')) {
          stage.add('转换${time('conversion_ms')}');
        }
        stage.add('Core AI 设备编译${time('compile_ms')}');
      } else {
        stage.add('Core AI 缓存状态未知');
      }
      if (fields.containsKey('validate_ms')) {
        stage.add('校验${time('validate_ms')}');
      }
      if (fields.containsKey('function_load_ms')) {
        stage.add('加载${time('function_load_ms')}');
      }
      if (fields.containsKey('load_ms')) {
        stage.add('${main ? '加载' : '整档准备'}${time('load_ms')}');
      }
    } else if (main || loaded) {
      final calls = int.tryParse(fields['compile_calls'] ?? '');
      final state = calls == 0 && (!main || fields['decision'] == 'hit')
          ? '复用'
          : calls != null && calls > 0
          ? '编译 $calls 次'
          : '未知';
      if (fields.containsKey('validate_ms')) {
        stage.add('校验${time('validate_ms')}');
      }
      stage.add('Core ML $state${time('compile_ms')}');
      if (fields.containsKey('load_ms')) {
        stage.add('${main ? '加载' : '整档准备'}${time('load_ms')}');
      }
    }
  }
}

// The system redacts network names. Correlate by compiler thread and time,
// never assign a compilation to a token bucket by position.
List<Duration>? aneCompilations(String log, int pid) {
  final starts = <String, DateTime>{};
  final durations = <Duration>[];
  DateTime? end;
  Duration? elapsed;
  bool created = false;
  final event = RegExp(
    r'^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+)\s+\w+ (ANECompilerService|ghost-ane-embed)\[(\d+):([^\]]+)\]',
  );
  for (final line in log.split('\n')) {
    final m = event.firstMatch(line);
    if (m == null) continue;
    final at = DateTime.tryParse(m[1]!);
    if (at == null) continue;
    final thread = '${m[3]}:${m[4]}';
    if (m[2] == 'ANECompilerService') {
      if (line.contains('Start of compilation of network')) starts[thread] = at;
      if (line.contains('End of compilation of network')) {
        end = at;
        final start = starts.remove(thread);
        elapsed = start == null ? null : at.difference(start);
      }
    } else if (m[3] == '$pid' && line.contains('ProgramCreate')) {
      created = true;
      if (end != null &&
          elapsed != null &&
          !at.isBefore(end) &&
          at.difference(end) <= const Duration(milliseconds: 350)) {
        durations.add(elapsed);
      }
      end = null;
    }
  }
  return created ? durations : null;
}

Future<List<Duration>?> readAneCompilations(
  int pid,
  DateTime start,
  DateTime end,
) async {
  String stamp(DateTime t) => t.toLocal().toString().substring(0, 19);
  final result = await runManagedProcess(
    '/usr/bin/log',
    [
      'show',
      '--info',
      '--style',
      'compact',
      '--start',
      stamp(start),
      '--end',
      stamp(end.add(const Duration(seconds: 1))),
      '--predicate',
      '(process == "ANECompilerService" AND eventMessage CONTAINS "compilation of network") OR (process == "ghost-ane-embed" AND processID == $pid AND eventMessage CONTAINS "ProgramCreate")',
    ],
    timeout: const Duration(seconds: 12),
    maxOutputBytes: 512 * 1024,
  );
  if (result.exitCode != 0 || result.stdoutTruncated) return null;
  return aneCompilations(result.stdout, pid);
}
