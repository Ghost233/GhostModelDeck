import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../engines/engine_launch_configuration.dart';
import '../engines/splash_engine.dart';
import '../engines/splash_memory_estimate.dart';
import '../storage/model_library.dart';

class SplashMemoryPreview extends StatefulWidget {
  const SplashMemoryPreview(this.request, {super.key});
  final SplashPlanRequest request;
  factory SplashMemoryPreview.forDraft(
    SplashEngine engine,
    LibraryArtifact asset,
    EngineLaunchConfiguration draft,
  ) {
    final i = engine.installation;
    return SplashMemoryPreview(
      SplashPlanRequest(
        i.python,
        i.moduleRoot,
        File('${i.nativeBinary.parent.path}/splash.metallib'),
        asset,
        draft,
        i.recognition,
      ),
    );
  }
  @override
  State<SplashMemoryPreview> createState() => _SplashMemoryPreviewState();
}

class _SplashMemoryPreviewState extends State<SplashMemoryPreview> {
  Timer? timer;
  SplashMemoryEstimate? value;
  String? error;
  bool running = false;
  int generation = 0;
  @override
  void initState() {
    super.initState();
    schedule();
  }

  @override
  void didUpdateWidget(SplashMemoryPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.request.sameInput(widget.request)) schedule();
  }

  void schedule() {
    generation++;
    timer?.cancel();
    value = null;
    error = null;
    timer = Timer(
      const Duration(milliseconds: 250),
      () => unawaited(compute()),
    );
  }

  Future<void> compute() async {
    if (running) return;
    running = true;
    final id = generation;
    try {
      final next = await widget.request.resolve();
      if (mounted && id == generation) setState(() => value = next);
    } catch (e) {
      if (mounted && id == generation) {
        setState(
          () => error = e is FormatException
              ? e.message
              : e is TimeoutException
              ? '读取模型结构超时。'
              : '无法静态规划，请检查文件路径和引擎参数。',
        );
      }
    } finally {
      running = false;
      if (mounted && id != generation && timer?.isActive == false) {
        unawaited(compute());
      }
    }
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => value != null
      ? SplashMemoryPanel(value!)
      : Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('满载内存估算', style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 8),
            Text(error ?? '正在读取模型结构…'),
            if (error != null)
              TextButton(
                onPressed: () => setState(schedule),
                child: const Text('重新计算'),
              ),
          ],
        );
}

class SplashMemoryPanel extends StatelessWidget {
  const SplashMemoryPanel(this.estimate, {super.key});
  final SplashMemoryEstimate estimate;
  @override
  Widget build(BuildContext context) {
    final e = estimate,
        p = e.profile,
        t = Theme.of(context),
        s = e.spill,
        useDisk = s != null && s.total < e.planned && e.remaining < 0,
        cost = useDisk ? s.total : e.planned,
        remaining = e.limit - cost,
        diskShort = useDisk && s.disk > s.quota,
        limited = e.context > p["maximum"]!,
        color = remaining < 0 || diskShort || limited
            ? t.colorScheme.error
            : t.colorScheme.primary;
    String gib(int n) => '${(n / 1073741824).toStringAsFixed(6)} GiB';
    String mib(int n) => '${(n / 1048576).toStringAsFixed(3)} MiB';
    final rows = <String, int>{
      '主模型': p['target_weights_bytes']!,
      '草稿模型': p['draft_weights_bytes']!,
      '视觉权重': p['vision_weights_bytes']!,
      '预填充缓冲': p['shared_prefill_bytes']!,
      '解码缓冲': p['shared_decode_bytes']!,
      '管线预留': p['pipeline_reserve_bytes']!,
      '运行时预留': p['runtime_overhead_reserve_bytes']!,
      '流式表': p['streamed_table_bytes']!,
      'ANE': p['ane_ffn_bytes']!,
      '状态暂存': p['state_staging_bytes']!,
      '主机预留': p['host_held_back_bytes']!,
      '读取页表': p['tables']!,
      '各路状态合计': e.states,
      if (useDisk) ...{
        "保留完整页": s.full,
        "卸载页索引": s.indices,
        "共享读缓冲": s.readers,
        "查找索引": s.lookup,
      } else ...{
        "KV 整组": e.kv,
        "查找索引上界": e.lookup,
      },
      '备用索引上界': p['runway']!,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('满载内存估算', style: t.textTheme.titleSmall),
        const SizedBox(height: 6),
        Text(
          '${e.lanes} 路 × ${e.context} token · ${e.format.toUpperCase()}',
          style: t.textTheme.bodySmall,
        ),
        Text(gib(cost), style: t.textTheme.titleLarge?.copyWith(color: color)),
        const SizedBox(height: 6),
        LinearProgressIndicator(
          value: (cost / e.limit).clamp(0.0, 1.0),
          color: color,
        ),
        const SizedBox(height: 6),
        Text('有效预算 ${gib(e.limit)}'),
        Text(
          '${remaining < 0 ? '超出' : '剩余'} ${mib(remaining.abs())}',
          style: t.textTheme.labelLarge?.copyWith(color: color),
        ),
        const SizedBox(height: 6),
        if (limited)
          Text(
            "单路规划上限为 ${p['maximum']} token，低于请求值。",
            style: t.textTheme.bodySmall?.copyWith(color: color),
          ),
        if (s != null) ...[
          Text(
            "${useDisk ? 'SSD 卸载' : 'KV 全驻留'} · ${remaining < 0 || diskShort || limited
                ? '满载受限'
                : useDisk
                ? '预计需卸载'
                : '预算内'}",
            style: t.textTheme.labelLarge?.copyWith(color: color),
          ),
          Text(useDisk ? "全驻留需 ${gib(e.planned)}" : "全部卸载情景 ${gib(s.total)}"),
          Text("全路卸载磁盘需求 ${gib(s.disk)}"),
          Text("${s.automatic ? '自动配额上限' : '规划配额'} ${gib(s.quota)}"),
          if (s.disk > s.quota)
            Text("磁盘配额不足以同时卸载全部请求。", style: t.textTheme.bodySmall),
          Text(
            "热池目标 ${mib(p['hot_target_bytes']!)} · 满并发 ${mib(p['hot_limit_bytes']!)}",
            style: t.textTheme.bodySmall,
          ),
        ],
        Text('静态规划 · GhostSplash 10.0.3 规则', style: t.textTheme.bodySmall),
        Text(
          s == null
              ? "独立文本，KV 全驻留。含引擎预留，不含可选缓存、图片处理峰值和动态 ANE 校准。"
              : "按独立文本估算。卸载按需发生，未计额外驻留、分配取整及图片峰值。磁盘受剩余空间和写入预算限制。满载受限时仍可能启动。",
          style: t.textTheme.bodySmall,
        ),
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
                "总计 $cost B",
                if (s != null) ...[
                  "卸载估算 ${s.total} B，完整页 ${s.fullPages} 页，索引页 ${e.lanes * e.blocks - s.fullPages} 页",
                  "读缓冲 = max(热池 ${p['hot_limit_bytes']} B, 暂存 ${p['staging_bytes']} B)",
                  "磁盘 = ${e.lanes} × (⌈${e.context} / ${e.pageTokens}⌉ × ${p['slot_bytes']} + ${p['stateSlotBytes']}) = ${s.disk} B",
                ],
                '上限 ${e.limit} B',
                '差额 $remaining B',
                '每路状态 ${p['lane_state_bytes']!} B × ${e.lanes}',
                for (final row in rows.entries) '${row.key}  ${row.value} B',
                '全驻留参照 ${e.planned} B',
                '页数 = ${e.lanes} × ⌈(${e.context} + ${p['scratch']!}) / ${e.pageTokens}⌉ + ${e.windowPages} 窗口页 = ${e.pages}',
                '组数 = ⌈${e.pages} / ${e.extent}⌉ = ${e.groups}',
                'KV = ${e.allocatedPages} 页 × ${p['kv_page_bytes']!} B',
                '查找索引上界 = ${e.allocatedPages - e.windowPages} × ${e.pageTokens} × ${p['lookup']!} B',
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
