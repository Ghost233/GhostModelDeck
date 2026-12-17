enum RuntimeMemorySource { current, budget, startup, estimate }

class RuntimeMemoryItem {
  const RuntimeMemoryItem(
    this.label,
    this.bytes, {
    this.limitBytes,
    this.parameter,
  });

  final String label;
  final int bytes;
  final int? limitBytes;
  final String? parameter;
}

typedef RuntimeMemoryGroup = ({
  RuntimeMemorySource source,
  List<RuntimeMemoryItem> items,
});

class RuntimeMemory {
  RuntimeMemory(List<RuntimeMemoryGroup> groups, {this.summary})
    : groups = List.unmodifiable([
        for (final group in groups)
          if (group.items.isNotEmpty)
            (
              source: group.source,
              items: List<RuntimeMemoryItem>.unmodifiable(group.items),
            ),
      ]);

  final List<RuntimeMemoryGroup> groups;
  final RuntimeMemoryItem? summary;

  factory RuntimeMemory.splash(
    Map<String, Object?> status, {
    required bool encoder,
  }) {
    final current = <RuntimeMemoryItem>[];
    final budget = <RuntimeMemoryItem>[];
    final memoryPlan = _section(status['memory_plan']);
    final plan = _section(memoryPlan['budget']);
    final actual = _section(status['memory_actual']);
    final memory = _section(status['memory']);
    final governor = _section(status['memory_governor']);
    final limit = _bytes(
      encoder ? memory['max_memory_bytes'] : plan['hard_budget_bytes'],
    );
    final summary = _item(
      encoder ? '当前分配' : 'Metal 当前',
      encoder
          ? memory['allocated_bytes']
          : actual['current_bytes'] ?? actual['allocated_bytes'],
      limitBytes: limit,
      parameter: '--max-memory',
    );
    _add(
      current,
      encoder ? '分配峰值' : 'Metal 峰值',
      encoder ? memory['peak_allocated_bytes'] : actual['peak_bytes'],
    );
    if (encoder) {
      _addFields(current, memory, const {
        'loaded_weight_bytes': '已加载权重',
        'quantized_weight_bytes': '量化权重',
        'auxiliary_weight_bytes': '辅助权重',
        'fp16_weight_cache_bytes': 'FP16 权重缓存',
        'workspace_bytes': '工作缓冲',
        'kv_bytes': 'KV 缓存',
        'state_bytes': '状态缓存',
      });
    } else {
      final kv = _section(status['kv']);
      final state = _section(status['state']);
      final experts = _section(status['streamed_experts']);
      final ple = _section(status['streamed_table']);
      final spill = _section(status['kv_spill']);
      _add(current, 'KV 已分配', kv['allocated_bytes'], parameter: '--kv-format');
      _add(current, 'KV 活跃', kv['active_bytes']);
      _add(current, 'KV 可回收', kv['reclaimable_bytes']);
      _add(
        current,
        '状态已分配',
        state['allocated_bytes'],
        parameter: '--state-format',
      );
      _add(current, '状态缓存', state['bytes']);
      _add(
        current,
        '专家缓存',
        experts['arena_bytes'],
        parameter: '--expert-memory',
      );
      _add(current, '专家暂存', experts['staging_bytes']);
      _add(current, 'PLE 缓存', ple['cache_bytes'], parameter: '--ple-memory');
      final hotCache = _section(spill['block_cache']);
      _add(current, 'KV 热缓存', hotCache['bytes']);
      _add(current, 'KV 索引页', _section(spill['pages'])['index_bytes']);
      _add(
        current,
        'KV 读取暂存',
        _section(spill['history_stream'])['staging_bytes'],
      );
      _addFields(current, _section(status['images']), const {
        'arena_bytes': '视觉工作区',
        'cached_bytes': '图像嵌入缓存',
        'state_held_bytes': '状态持有的图像嵌入',
        'rows_bytes': '图像行缓冲',
      });
      _add(
        budget,
        '专家存储上限',
        experts['cap_bytes'],
        parameter: '--expert-memory',
      );
      _add(budget, '专家存储下限', experts['floor_bytes']);
      _add(budget, '主机空闲预留目标', governor['host_reserve_bytes']);
      _add(
        budget,
        '用户设置的内存上限',
        plan['configured_memory_limit_bytes'],
        parameter: '--max-memory',
      );
      _add(
        budget,
        'KV 预算',
        plan['kv_capacity_bytes'],
        parameter: '--max-context',
      );
      _addFields(budget, plan, const {
        'target_weights_bytes': '主模型权重',
        'draft_weights_bytes': '草稿权重',
        'vision_weights_bytes': '视觉权重',
        'lane_state_bytes': '推理槽状态',
        'shared_prefill_bytes': 'Prefill 工作缓冲',
        'shared_decode_bytes': 'Decode 工作缓冲',
        'cached_states_bytes': '状态缓存',
        'streamed_table_bytes': 'PLE 存储',
        'ane_ffn_bytes': 'ANE FFN',
        'state_staging_bytes': '状态暂存',
        'pipeline_reserve_bytes': '流水线预留',
        'runtime_overhead_reserve_bytes': '运行时预留',
        'host_held_back_bytes': '主机保留',
      });
      _addFields(
        budget,
        _section(_section(memoryPlan['model'])['memory']),
        const {'page_table_bytes': '页表', 'window_table_bytes': '窗口表'},
      );
    }
    _add(current, '引擎预算余量', governor['headroom_bytes']);
    if (summary == null) {
      _add(budget, '有效内存上限', limit, parameter: '--max-memory');
    }
    return RuntimeMemory([
      (source: RuntimeMemorySource.current, items: current),
      (source: RuntimeMemorySource.budget, items: budget),
    ], summary: summary);
  }

  factory RuntimeMemory.omlx(
    Map<String, Object?> stats,
    Map<String, Object?> model,
  ) {
    final active = _section(stats['active_models']);
    final pressure = _section(active['memory_pressure']);
    final current = <RuntimeMemoryItem>[];
    final estimate = <RuntimeMemoryItem>[];
    final cacheModels = _section(stats['runtime_cache'])['models'];
    if (cacheModels is List) {
      final cache = cacheModels
          .whereType<Map>()
          .where((row) => row['id'] == model['id'])
          .singleOrNull;
      if (cache != null) {
        _add(
          current,
          '内存热缓存',
          cache['hot_cache_size_bytes'],
          limitBytes: _bytes(cache['hot_cache_max_bytes']),
        );
      }
    }
    final summary = pressure['enabled'] == true
        ? _item(
            '池进程物理内存',
            pressure['current_bytes'],
            limitBytes: _bytes(active['model_memory_max']),
          )
        : null;
    if (summary == null && active['model_memory_used'] != null) {
      _add(
        estimate,
        '模型池驻留估算',
        active['model_memory_used'],
        limitBytes: _bytes(active['model_memory_max']),
      );
    }
    _add(estimate, '所选模型大小估算', model['estimated_size']);
    if (_bytes(model['actual_size']) case final actual? when actual > 0) {
      _add(estimate, '模型加载后增量（可能回退估算）', actual);
    }
    return RuntimeMemory([
      (source: RuntimeMemorySource.current, items: current),
      (source: RuntimeMemorySource.estimate, items: estimate),
    ], summary: summary);
  }

  bool get isEmpty => summary == null && groups.isEmpty;
}

Map<Object?, Object?> _section(Object? value) =>
    value is Map<Object?, Object?> ? value : const {};

int? _bytes(Object? value) =>
    value is num &&
        value.isFinite &&
        value >= 0 &&
        value == value.roundToDouble()
    ? value.toInt()
    : null;

RuntimeMemoryItem? _item(
  String label,
  Object? value, {
  int? limitBytes,
  String? parameter,
}) {
  final bytes = _bytes(value);
  return bytes == null
      ? null
      : RuntimeMemoryItem(
          label,
          bytes,
          limitBytes: limitBytes != null && limitBytes > 0 ? limitBytes : null,
          parameter: parameter,
        );
}

void _add(
  List<RuntimeMemoryItem> items,
  String label,
  Object? value, {
  int? limitBytes,
  String? parameter,
}) {
  final item = _item(
    label,
    value,
    limitBytes: limitBytes,
    parameter: parameter,
  );
  if (item != null) items.add(item);
}

void _addFields(
  List<RuntimeMemoryItem> items,
  Map<Object?, Object?> section,
  Map<String, String> labels,
) {
  for (final entry in labels.entries) {
    _add(items, entry.value, section[entry.key]);
  }
}

/// llama.cpp reports buffer allocations at startup, in MiB. The readings
/// belong to one process and describe allocated buffers, including mapped weights.
class LlamaStartupMemory {
  static final _buffer = RegExp(
    r'\b(?:load_tensors|llama_model_load|llama_context|llama_kv_cache(?:_unified)?|llama_memory_recurrent|llama_init_from_model|reserve|sched_reserve): .+?\b(model|KV|RS|compute|output) buffer size\s*=\s*(\d+(?:\.\d+)?) MiB\s*$',
  );
  final _sizes = <String, int>{};

  void add(String line) {
    final match = _buffer.firstMatch(line);
    if (match == null) return;
    final bytes = double.parse(match[2]!) * 1024 * 1024;
    if (!bytes.isFinite || bytes >= 1 << 53) return;
    _sizes.update(
      match[1]!,
      (old) => old + bytes.round(),
      ifAbsent: bytes.round,
    );
  }

  RuntimeMemory snapshot() {
    final items = <RuntimeMemoryItem>[];
    _add(items, '模型权重缓冲', _sizes['model'], parameter: '--n-gpu-layers');
    _add(items, 'KV 缓冲', _sizes['KV'], parameter: '--ctx-size');
    _add(items, '递归状态缓冲', _sizes['RS'], parameter: '--ctx-size');
    _add(items, '计算缓冲', _sizes['compute'], parameter: '--ubatch-size');
    _add(items, '输出缓冲', _sizes['output']);
    return RuntimeMemory([(source: RuntimeMemorySource.startup, items: items)]);
  }
}
