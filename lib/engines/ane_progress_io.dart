import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../platform/managed_process_runner.dart';
import '../storage/model_io_worker.dart';

const aneBuckets = [64, 512, 768, 3072, 4096, 6144, 8192];

// Match the v1 F16 cache keys without opening model packages or probing Core AI.
String _hash(String s) => sha256.convert(utf8.encode(s)).toString();
String aneSource(String name, int bytes, String digest) => _hash(
  'ghostane-embed-coreml-source-fingerprint/1\n$name\x00$bytes\x00$digest\n',
);
String aneKey(String source, int tokens) {
  final slots = const {64: 8, 512: 16, 768: 24}[tokens] ?? 1;
  return _hash(
    jsonEncode({
      'format': 'ghostane-embed-coreml-cache-key/1',
      'source_fingerprint': source,
      'config': {
        'model_name': 'embeddinggemma-2',
        'function_name': tokens <= 768 ? 'embed_$tokens' : 'winl${tokens}_b512',
        'bucket_tokens': tokens,
        'compute_units': 'neuralEngine',
        'profile': 'fp16-coreai',
        'requested_quant': 'original',
        'source_dtype': 'f16-gguf',
        'converter_version': 'coreai-gguf-text-bucket-v1-slots$slots',
        'os_version': '',
      },
    }),
  );
}

class AneArtifacts {
  AneArtifacts(this.root, this.source, this.history);
  final Directory root;
  final String source;
  final File history;
  static Future<AneArtifacts?> open(
    String path, {
    String? digest,
    String? cacheDir,
  }) async {
    final home = Platform.environment['HOME'];
    if (home == null) return null;
    final model = File(await File(path).resolveSymbolicLinks());
    final before = await statFileIdentity(model.path);
    if (before == null) return null;
    final sha = digest ?? await sha256FileInIsolate(model.path);
    if (before != await statFileIdentity(model.path)) return null;
    final source = aneSource(model.uri.pathSegments.last, before.size, sha);
    // Managed engines inherit HOME but not the host cache override.
    final base = cacheDir ?? '$home/Library/Caches/GhostAneEmbed';
    return AneArtifacts(
      Directory('$base/coreai_cache'),
      source,
      File('$home/Library/Caches/GhostModelDeck/ane-timings/$source.json'),
    );
  }

  Directory entry(int n) => Directory('${root.path}/${aneKey(source, n)}');
  Future<Map<String, dynamic>> _read(File file) async {
    try {
      if (await file.length() > 65536) return {};
      final obj = jsonDecode(await file.readAsString());
      if (obj is Map<String, dynamic>) return obj;
    } on FileSystemException {
      return {};
    } on FormatException {
      return {};
    }
    return {};
  }

  Future<Map<int, Map<String, int>>> samples() async {
    final saved = await _read(history);
    final result = <int, Map<String, int>>{};
    for (final n in aneBuckets) {
      final rows = <String, int>{};
      final past = saved['$n'];
      if (past is Map<String, dynamic>) {
        for (final e in past.entries) {
          if (DateTime.tryParse(e.key) != null &&
              e.value is int &&
              e.value > 0) {
            rows[e.key] = e.value as int;
          }
        }
      }
      final m = await _read(File('${entry(n).path}/manifest.json'));
      final stamp = m['compiled_at'], ms = m['compile_ms'];
      if (m['source_sha256'] == source &&
          m['cache_key'] == aneKey(source, n) &&
          m['bucket_tokens'] == n &&
          stamp is String &&
          DateTime.tryParse(stamp) != null &&
          ms is int &&
          ms > 0) {
        rows[stamp] = ms;
      }
      if (rows.isNotEmpty) result[n] = rows;
    }
    return result;
  }

  // The manifest timestamp deduplicates repeated starts and cache hits.
  Future<void> save(Map<int, Map<String, int>> prior) async {
    final fresh = await samples();
    final data = <String, Map<String, int>>{};
    for (final n in aneBuckets) {
      final all = {...?prior[n], ...?fresh[n]};
      final dates = all.keys.toList()
        ..sort((a, b) => DateTime.parse(b).compareTo(DateTime.parse(a)));
      if (dates.isNotEmpty) {
        data['$n'] = {for (final stamp in dates.take(5)) stamp: all[stamp]!};
      }
    }
    if (data.isEmpty) return;
    await history.parent.create(recursive: true);
    final temp = File(
      '${history.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      await temp.writeAsString(jsonEncode(data));
      await temp.rename(history.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<int?> bytes(List<int> buckets) async {
    if (!await root.exists()) return null;
    final keys = {for (final n in buckets) aneKey(source, n)};
    int total = 0;
    bool found = false;
    await for (final folder in root.list(followLinks: false)) {
      if (folder is! Directory) continue;
      final name = folder.path.split('/').last;
      if (!keys.contains(name) &&
          !keys.any((k) => name.startsWith('.staging-pkg-$k-'))) {
        continue;
      }
      found = true;
      await for (final f in folder.list(recursive: true, followLinks: false)) {
        if (f is File) total += await f.length();
      }
    }
    return found ? total : null;
  }
}

/// Values are cumulative CPU seconds by PID, across the shared macOS service.
Map<int, double> compilerTimes(String text) {
  final values = <int, double>{};
  final row = RegExp(
    r'^\s*(\d+)\s+(?:(\d+)-)?(?:(\d+):)?(\d+):(\d+(?:\.\d+)?)\s+\S*/ANECompilerService$',
  );
  for (final line in text.split('\n')) {
    final m = row.firstMatch(line.trimRight());
    if (m != null) {
      values[int.parse(m[1]!)] =
          (int.tryParse(m[2] ?? '') ?? 0) * 86400 +
          (int.tryParse(m[3] ?? '') ?? 0) * 3600 +
          int.parse(m[4]!) * 60 +
          double.parse(m[5]!);
    }
  }
  return values;
}

Future<Map<int, double>> sampleCompiler() async {
  final r = await runManagedProcess(
    '/bin/ps',
    ['-A', '-o', 'pid=,time=,comm='],
    timeout: const Duration(seconds: 1),
    maxOutputBytes: 1024 * 1024,
  );
  return r.exitCode == 0 && !r.stdoutTruncated ? compilerTimes(r.stdout) : {};
}
