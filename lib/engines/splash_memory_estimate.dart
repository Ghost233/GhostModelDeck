import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import 'engine_launch_configuration.dart';
import 'engine_parameter_recognition.dart';

int _ceil(int a, int b) => (a + b - 1) ~/ b;

/// V9, non-windowed GhostSplash 10.0.3. Never retain raw status or command text.
class SplashMemoryProfile {
  SplashMemoryProfile._(this.values, this.format);
  final Map<String, int> values;
  final String format;
  int operator [](String key) => values[key]!;
  static const fixedFields = [
    'target_weights_bytes',
    'draft_weights_bytes',
    'vision_weights_bytes',
    'shared_prefill_bytes',
    'shared_decode_bytes',
    'pipeline_reserve_bytes',
    'runtime_overhead_reserve_bytes',
    'streamed_table_bytes',
    'ane_ffn_bytes',
    'state_staging_bytes',
    'host_held_back_bytes',
  ];
  static const fields = [
    'fixed_runtime_bytes',
    ...fixedFields,
    'maximum_batch_width',
    'lane_state_bytes',
    'kv_page_tokens',
    'kv_page_bytes',
    'kv_extent_pages',
    'hard_budget_bytes',
    'physical_memory_bytes',
    'recommended_working_set_bytes',
    'working_set_margin_bytes',
    'kv_smallest_extent_pages',
    'kv_index_page_bytes',
  ];
  static SplashMemoryProfile? capture(Map<String, dynamic> status) {
    final plan = status['memory_plan'], accounts = status['memory_governor'];
    if (status['schema_version'] != 9 ||
        plan is! Map ||
        plan['valid'] != true ||
        accounts is! Map ||
        accounts['accounts'] is! List)
      return null;
    final b = plan['budget'], m = plan['model'];
    if (b is! Map ||
        m is! Map ||
        m['memory'] is! Map ||
        m['memory']['window_table_bytes'] != 0 ||
        b['cached_states_bytes'] != 0)
      return null;
    final spill = b['kv_spill'];
    if (spill != null && spill is! Map) return null;
    final v = <String, Object?>{
      for (final k in fields) k: b[k],
      'context': status['maximum_context_tokens'],
      'maxContext': m['maximum_context_tokens'],
      'heads': m['kv_heads'],
      'layers': m['attention_layers'],
      'dimension': m['head_dimension'],
      'runway': spill is Map ? spill['index_runway_bytes'] : 0,
    };
    // MemoryLedger reports fixed as a residual; staging is its own account.
    final base = <String, int>{};
    for (final a in accounts['accounts'] as List) {
      if (a is! Map) return null;
      final name = a['name'], cost = a['current_bytes'];
      if (name != 'fixed' && name != 'state_staging') continue;
      if (name is! String || cost is! int || cost < 0 || base.containsKey(name))
        return null;
      base[name] = cost;
    }
    if (b['fixed_runtime_bytes'] is! int ||
        base['fixed'] == null ||
        (base['state_staging'] ?? 0) != b['state_staging_bytes'])
      return null;
    final fixed = base['fixed']! + (base['state_staging'] ?? 0);
    v['tables'] = fixed - (b['fixed_runtime_bytes'] as int);
    if ((v['tables'] as int) % 16384 != 0) return null;
    return decode({...v, 'format': m['kv_format']});
  }

  static SplashMemoryProfile? decode(Object? raw) {
    if (raw is! Map || raw['format'] is! String) return null;
    final v = <String, int>{};
    for (final k in [
      ...fields,
      'context',
      'maxContext',
      'runway',
      'tables',
      'heads',
      'layers',
      'dimension',
    ]) {
      final value = raw[k];
      if (value is! int || value < 0 || value > 1 << 52) return null;
      v[k] = value;
    }
    if ([
          'hard_budget_bytes',
          'lane_state_bytes',
          'kv_page_bytes',
          'kv_extent_pages',
          'context',
          'maximum_batch_width',
          'layers',
          'heads',
          'dimension',
          'kv_smallest_extent_pages',
        ].any((k) => v[k] == 0) ||
        v['kv_page_tokens'] != 32 ||
        v['recommended_working_set_bytes']! <= v['working_set_margin_bytes']! ||
        v['physical_memory_bytes'] == 0 ||
        v['context']! > v['maxContext']! ||
        v['maxContext']! > 1048576 ||
        v['kv_extent_pages']! > 65536 ||
        v['maximum_batch_width']! > 1024 ||
        v['kv_page_bytes']! > 1 << 29 ||
        v['lane_state_bytes']! > 1 << 42)
      return null;
    if (fixedFields.fold<int>(0, (s, k) => s + v[k]!) !=
        v['fixed_runtime_bytes'])
      return null;
    return SplashMemoryProfile._(Map.unmodifiable(v), raw['format'] as String);
  }
}

class SplashMemoryEstimate {
  SplashMemoryEstimate(
    this.profile,
    this.context,
    this.lanes,
    this.limit, {
    required this.projection,
  });
  final SplashMemoryProfile profile;
  final int context, lanes, limit;
  final bool projection;
  int get pages => lanes * _ceil(context + 15, profile['kv_page_tokens']);
  // PagedKv.hpp: rebuild candidate extents for the uniform NVFP4 layout.
  // Other layouts retain the sampled extent and are labelled projections.
  late final int extent = _extent();
  int _extent() {
    final p = profile, old = p['kv_extent_pages'], size = p['kv_page_bytes'];
    if (limit == p['hard_budget_bytes'] || p.format != 'nvfp4') return old;
    final layers = p['layers'], index = p['kv_index_page_bytes'];
    if (index % layers != 0 || p['dimension'] % 16 != 0) return old;
    final scale = p['heads'] * p['dimension'] * 2;
    if (scale * 18 * layers + index != size) return old;
    final step = 65536 ~/ 65536.gcd(scale).gcd(index ~/ layers);
    const target = 128 << 20;
    final low = _ceil(target ~/ 2, step * size) * step;
    if (low != p['kv_smallest_extent_pages']) return old;
    final high = math.max(low, (target * 3 ~/ 2) ~/ (step * size) * step);
    final capacity =
        (limit - fixed - p['lane_state_bytes'] - p['runway']) ~/
        (size + 32 * 89);
    int best = 0;
    for (int e = low; e <= high && e <= capacity; e += step) {
      if (e.isEven && e ~/ 2 >= low && (e ~/ 2) % step == 0) continue;
      if (e % 3 == 0 && e ~/ 3 >= low && (e ~/ 3) % step == 0) continue;
      if (best == 0 ||
          capacity % e < capacity % best ||
          (capacity % e == capacity % best &&
              (e * size - target).abs() < (best * size - target).abs()))
        best = e;
    }
    return best == 0 ? old : best;
  }

  int get groups => _ceil(pages, extent);
  int get allocatedPages => groups * extent;
  int get kv => allocatedPages * profile['kv_page_bytes'];
  int get lookup => allocatedPages * profile['kv_page_tokens'] * 89;
  int get states => lanes * profile['lane_state_bytes'];
  int get fixed => profile['fixed_runtime_bytes'] + profile['tables'];
  int get planned => fixed + states + kv + lookup + profile['runway'];
  int get remaining => limit - planned;

  static int? parseLimit(String text) {
    final m = RegExp(r'^(\d+)(?:\.(\d+))?([KMG]?)$')
        .firstMatch(text.trim().toUpperCase());
    if (m == null || (m[2] != null && m[3] == '') || text.length > 48)
      return null;
    final decimal = m[2] ?? '';
    final bytes =
        (BigInt.parse(m[1]! + decimal) <<
            ({'K': 10, 'M': 20, 'G': 30}[m[3]] ?? 0)) ~/
        BigInt.from(10).pow(decimal.length);
    return bytes.isValidInt && bytes > BigInt.zero ? bytes.toInt() : null;
  }

  static SplashMemoryEstimate? fromDraft(
    SplashMemoryProfile p,
    EngineLaunchConfiguration draft,
    EngineParameterRecognition rules,
  ) {
    String? arg(String k) =>
        draft.argumentValue(k, recognition: rules)?.trim().toLowerCase();
    final c = arg('--max-context'),
        n = arg('--max-concurrent-requests'),
        m = arg('--max-memory');
    final context = c == null || c == 'auto'
        ? p['context']
        : draft.contextLengthFor(recognition: rules);
    final lanes = n == null || n == 'auto'
        ? p['maximum_batch_width']
        : int.tryParse(n);
    final physical = p['physical_memory_bytes'];
    final requested = m == null || m == 'auto'
        ? physical - physical ~/ 100 * 10
        : parseLimit(m);
    final limit = requested == null
        ? null
        : math.min(
            requested,
            p['recommended_working_set_bytes'] - p['working_set_margin_bytes'],
          );
    if (context == null ||
        context <= 0 ||
        context > p['maxContext'] ||
        lanes == null ||
        lanes < 1 ||
        lanes > 1024 ||
        limit == null)
      return null;
    return SplashMemoryEstimate(
      p,
      context,
      lanes,
      limit,
      projection:
          context != p['context'] ||
          lanes != p['maximum_batch_width'] ||
          limit != p['hard_budget_bytes'] ||
          [c, n, m].any((x) => x == null || x == 'auto'),
    );
  }
}

/// Cache only numeric cost factors. A new successful launch replaces a prior miss.
class SplashMemoryProfiles {
  SplashMemoryProfiles(this.directory, {required File binary})
    : _namespace = _identify(binary);
  final Future<String> _namespace;
  static Future<String> _identify(File binary) async {
    final info = await binary.stat();
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              binary.path,
              info.size,
              info.modified.microsecondsSinceEpoch,
            ]),
          ),
        )
        .toString();
  }

  final Directory directory;
  final _cache = <String, Future<SplashMemoryProfile?>>{};
  static String key(
    String asset,
    Map<String, String> fingerprints,
    EngineLaunchConfiguration draft,
    EngineParameterRecognition rules,
  ) {
    final args = draft
        .command(
          executable: '',
          modelPath: '',
          recognition: rules,
          validateSupport: false,
        )
        .arguments;
    final keep = <String>[];
    for (var i = 0; i < args.length; i++) {
      final token = args[i], name = rules.canonicalName(token.split('=').first);
      if (const {
        '--max-context',
        '--max-concurrent-requests',
        '--max-memory',
      }.contains(name)) {
        if (!token.contains('=')) i++;
      } else {
        keep.add(token);
      }
    }
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'v1',
              asset,
              for (final k in fingerprints.keys.toList()..sort())
                [k, fingerprints[k]],
              keep,
              draft.drafter?.toJson(),
              draft.splashVision.enabled,
              draft.splashVision.projector,
            ]),
          ),
        )
        .toString();
  }

  Future<File> _file(String id) async =>
      File('${directory.path}/memory-plans/${await _namespace}/$id.json');
  Future<SplashMemoryProfile?> load(String id) {
    if (_cache.length >= 32 && !_cache.containsKey(id))
      _cache.remove(_cache.keys.first);
    return _cache.putIfAbsent(id, () async {
      try {
        return SplashMemoryProfile.decode(
          jsonDecode(await (await _file(id)).readAsString()),
        );
      } on FileSystemException {
        return null;
      } on FormatException {
        return null;
      }
    });
  }

  Future<void> save(String id, SplashMemoryProfile profile) async {
    _cache[id] = Future.value(profile);
    try {
      final file = await _file(id);
      await file.parent.create(recursive: true);
      await file.writeAsString(
        jsonEncode({...profile.values, 'format': profile.format}),
      );
    } on FileSystemException {
      /* A read-only installation can still use the in-memory sample. */
    }
  }
}
