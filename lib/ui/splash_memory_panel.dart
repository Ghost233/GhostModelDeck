import 'package:flutter/material.dart';

import '../engines/engine_launch_configuration.dart';
import '../engines/splash_engine.dart';
import '../engines/splash_memory_estimate.dart';

class SplashMemoryPanel extends StatelessWidget {
  const SplashMemoryPanel(this.estimate, {super.key});
  final SplashMemoryEstimate estimate;

  static Widget forDraft(
    SplashEngine engine,
    String asset,
    EngineLaunchConfiguration draft,
  ) {
    final installation = engine.installation;
    final rules = installation.recognition;
    final String id;
    try {
      id = SplashMemoryProfiles.key(
        asset,
        installation.fingerprints,
        draft,
        rules,
      );
    } on FormatException {
      return const Text('内存估算 · 请检查启动参数');
    } on LaunchArgumentTextException {
      return const Text('内存估算 · 请检查参数文本');
    }
    return FutureBuilder<SplashMemoryProfile?>(
      key: ValueKey(id),
      future: engine.memoryProfiles.load(id),
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done)
          return const Text('正在读取内存规划…');
        final p = snapshot.data;
        if (p == null)
          return const Text(
            '满载内存估算\n尚无匹配的内存规划。可用「测试运行」采集。仅支持返回第 9 版状态数据的非滑窗文本模型。',
          );
        final value = SplashMemoryEstimate.fromDraft(p, draft, rules);
        if (value == null) return const Text('满载内存估算\n请检查上下文长度、并发数和内存上限。');
        return SplashMemoryPanel(value);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final e = estimate,
        p = e.profile,
        t = Theme.of(context),
        color = e.remaining < 0 ? t.colorScheme.error : t.colorScheme.primary;
    String gib(int n) => '${(n / 1073741824).toStringAsFixed(6)} GiB';
    String mib(int n) => '${(n / 1048576).toStringAsFixed(3)} MiB';
    final rows = <String, int>{
      '主模型': p['target_weights_bytes'],
      '草稿模型': p['draft_weights_bytes'],
      '视觉权重': p['vision_weights_bytes'],
      '预填充缓冲': p['shared_prefill_bytes'],
      '解码缓冲': p['shared_decode_bytes'],
      '管线预留': p['pipeline_reserve_bytes'],
      '运行时预留': p['runtime_overhead_reserve_bytes'],
      '流式表': p['streamed_table_bytes'],
      'ANE': p['ane_ffn_bytes'],
      '状态暂存': p['state_staging_bytes'],
      '主机预留': p['host_held_back_bytes'],
      '读取页表': p['tables'],
      '各路状态合计': e.states,
      'KV 整组': e.kv,
      '查找索引上界': e.lookup,
      '备用索引上界': p['runway'],
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('满载内存估算', style: t.textTheme.titleSmall),
        const SizedBox(height: 6),
        Text(
          '${e.lanes} 路 × ${e.context} token · ${p.format.toUpperCase()}',
          style: t.textTheme.bodySmall,
        ),
        Text(
          gib(e.planned),
          style: t.textTheme.titleLarge?.copyWith(color: color),
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: (e.planned / e.limit).clamp(0.0, 1.0),
          color: color,
        ),
        const SizedBox(height: 6),
        Text('有效预算 ${gib(e.limit)}'),
        Text(
          '${e.remaining < 0 ? '超出' : '剩余'} ${mib(e.remaining.abs())}',
          style: t.textTheme.labelLarge?.copyWith(color: color),
        ),
        const SizedBox(height: 6),
        Text(
          e.projection ? '试算基于上次固定开销。自动上下文与并发沿用采样值，测试运行可更新。' : '按上次启动规划复算。',
          style: t.textTheme.bodySmall,
        ),
        Text('独立文本，KV 全驻留。含引擎预留，不含可选缓存和图片处理峰值。', style: t.textTheme.bodySmall),
        const Divider(),
        for (final row in rows.entries)
          if (row.value != 0)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                spacing: 6,
                children: [Text(row.key), Text(mib(row.value))],
              ),
            ),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text('精确字节与公式'),
          children: [
            SelectableText(
              [
                '总计 ${e.planned} B',
                '上限 ${e.limit} B',
                '差额 ${e.remaining} B',
                '采样基准 ${p['maximum_batch_width']} 路 × ${p['context']}，预算 ${p['hard_budget_bytes']} B',
                '每路状态 ${p['lane_state_bytes']} B × ${e.lanes}',
                for (final row in rows.entries) '${row.key}  ${row.value} B',
                '页数 = ${e.lanes} × ⌈(${e.context} + 15) / 32⌉ = ${e.pages}',
                '组数 = ⌈${e.pages} / ${e.extent}⌉ = ${e.groups}',
                'KV = ${e.allocatedPages} 页 × ${p['kv_page_bytes']} B',
                '查找索引上界 = ${e.allocatedPages} × 32 × 89 B',
                '固定 ${e.fixed} B + 各路状态 + KV + 查找索引 + 备用索引',
              ].join('\n'),
              style: t.textTheme.bodySmall,
            ),
          ],
        ),
      ],
    );
  }
}
