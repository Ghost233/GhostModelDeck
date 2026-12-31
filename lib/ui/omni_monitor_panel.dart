import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../engines/omni_engine_models.dart';
import '../engines/runtime_monitor_controller.dart';
import 'app_theme.dart';
import 'omni_activity.dart';

/// Omni-specific runtime monitor content.
///
/// Each data source (/live, per-frame metrics.csv, launch configuration,
/// observed WS session overrides, and model assets) renders independently so
/// one failing or idle source never hides the others.
class OmniMonitorPanel extends StatelessWidget {
  const OmniMonitorPanel({
    super.key,
    required this.reading,
    required this.omni,
  });

  final MonitorReading reading;
  final OmniTelemetry omni;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final target = reading.target;
    final assets = omni.assets;
    return Material(
      type: MaterialType.transparency,
      child: Column(
        key: const Key('omni-monitor-panel'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            key: const Key('omni-header'),
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(target.publicName, style: theme.textTheme.bodyMedium),
              JevStatusChip(label: target.status),
              Text(target.engineName, style: theme.textTheme.bodySmall),
              SizedBox(
                width: MediaQuery.textScalerOf(context).scale(88),
                height: MediaQuery.textScalerOf(context).scale(28),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: reading.stale
                      ? Tooltip(
                          message: reading.error ?? '等待新的监控采样',
                          child: Text(
                            '引擎无响应',
                            maxLines: 1,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        )
                      : omni.live?.isOk == true
                      ? const JevStatusChip(
                          label: '正常',
                          tone: JevStatusTone.success,
                        )
                      : null,
                ),
              ),
              if (omni.relayUri case final uri?)
                IconButton(
                  tooltip: '复制全双工地址',
                  icon: const Icon(Icons.copy, size: 16),
                  onPressed: () => _copy(context, uri),
                ),
            ],
          ),
          const SizedBox(height: 7),
          OmniActivity(data: omni),
          const SizedBox(height: 4),
          ExpansionTile(
            key: ValueKey(target.identity),
            tilePadding: EdgeInsets.zero,
            title: Text('参数与逐帧明细', style: theme.textTheme.titleSmall),
            childrenPadding: const EdgeInsets.only(top: 8),
            expandedCrossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _section(
                context,
                keyName: 'omni-live',
                title: '存活状态（GET /live）',
                children: _liveChildren(context),
              ),
              _section(
                context,
                keyName: 'omni-frames',
                title: '实时逐帧监控（metrics.csv）',
                subtitle: '显示最近完成的帧，耗时单位为毫秒。',
                children: _frameChildren(context),
              ),
              _section(
                context,
                keyName: 'omni-session',
                title: 'WS 实际会话（日志 / 转发事件）',
                subtitle: '听说概率和视觉指标取自最近收到的事件。',
                children: _sessionChildren(context),
              ),
              _section(
                context,
                keyName: 'omni-endpoints',
                title: 'WS /backend 地址与可用端点',
                children: _endpointChildren(context),
              ),
              _section(
                context,
                keyName: 'omni-launch-options',
                title: '启动配置',
                subtitle: '客户端可在 session.init 中覆盖模式、TTS、FC 和会话参数。',
                children: _launchChildren(context),
              ),
              if (assets != null)
                _section(
                  context,
                  keyName: 'omni-assets',
                  title: '模型组合资产状态',
                  children: [
                    Text(
                      '模型目录：${assets.modelDirectory}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        for (final name
                            in OmniDefaults.requiredSiblingDirectories)
                          JevStatusChip(
                            label:
                                '$name/：${assets.present[name] == true ? '就绪' : '缺失'}',
                            tone: assets.present[name] == true
                                ? JevStatusTone.success
                                : JevStatusTone.error,
                          ),
                      ],
                    ),
                  ],
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _copy(BuildContext context, Uri uri) async {
    await Clipboard.setData(ClipboardData(text: uri.toString()));
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('已复制 WS 转发地址')));
    }
  }

  Widget _section(
    BuildContext context, {
    required String keyName,
    required String title,
    String? subtitle,
    required List<Widget> children,
  }) {
    final theme = Theme.of(context);
    return Padding(
      key: Key(keyName),
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(title, style: theme.textTheme.titleSmall),
          if (subtitle != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(
                subtitle,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 6),
          ...children,
        ],
      ),
    );
  }

  Widget _fields(BuildContext context, List<String> values) {
    final theme = Theme.of(context);
    return Wrap(
      spacing: 14,
      runSpacing: 4,
      children: [
        for (final value in values)
          Text(value, style: theme.textTheme.bodySmall),
      ],
    );
  }

  List<Widget> _liveChildren(BuildContext context) {
    final theme = Theme.of(context);
    final live = omni.live;
    final children = <Widget>[];
    if (live == null) {
      children.add(
        Text(
          '尚未读取到 /live 响应',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    } else {
      final stalled = live.isStalled;
      final ok = live.isOk;
      children.add(
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            JevStatusChip(
              label: stalled
                  ? '卡顿（HTTP 503）'
                  : ok
                  ? 'HTTP 200'
                  : '状态 ${live.status}（HTTP ${live.httpStatus}）',
              tone: stalled
                  ? JevStatusTone.error
                  : ok
                  ? JevStatusTone.success
                  : JevStatusTone.neutral,
            ),
            if (live.stallCheckOff)
              const JevStatusChip(
                label: '卡顿检测已关闭（stall_check: off）',
                tone: JevStatusTone.warning,
              ),
          ],
        ),
      );
      final details = <String>[
        '活跃会话 sessions：${live.sessions ?? '—'}',
        '卡顿会话 stalled：${live.stalled ?? '—'}',
        if (stalled || live.oldestStallMs != null)
          '最长卡顿 oldest_stall_ms：${_ms(live.oldestStallMs)} ms',
      ];
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: _fields(context, details),
        ),
      );
    }
    if (omni.liveError != null) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            '/live 错误：${omni.liveError}',
            key: const Key('omni-live-error'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ),
      );
    }
    return children;
  }

  List<Widget> _endpointChildren(BuildContext context) {
    final theme = Theme.of(context);
    final relay = omni.relayUri;
    final children = <Widget>[];
    if (relay != null) {
      children.add(
        Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          children: [
            Text(
              'WS 转发地址：$relay',
              key: const Key('omni-relay-uri'),
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            IconButton(
              tooltip: '复制 WS 转发地址',
              icon: const Icon(Icons.copy, size: 16),
              onPressed: () => _copy(context, relay),
            ),
          ],
        ),
      );
    } else if (omni.port != null) {
      children.add(
        Text(
          '原生回环地址：ws://127.0.0.1:${omni.port}/backend（未启用转发）',
          key: const Key('omni-native-ws'),
          style: theme.textTheme.bodyMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      );
    } else {
      children.add(
        Text(
          '原生回环端口未提供（未启用转发）',
          key: const Key('omni-native-ws'),
          style: theme.textTheme.bodyMedium,
        ),
      );
    }
    children.add(const SizedBox(height: 4));
    children.add(
      Text(
        '原生端点：${omni.nativeEndpoints.join(' · ')}',
        key: const Key('omni-native-endpoints'),
        style: theme.textTheme.bodySmall,
      ),
    );
    children.add(const SizedBox(height: 2));
    children.add(
      Text(
        '不支持普通 OpenAI 端点：${omni.unsupportedEndpoints.join('、')}',
        key: const Key('omni-unsupported-endpoints'),
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.error,
        ),
      ),
    );
    return children;
  }

  List<Widget> _launchChildren(BuildContext context) {
    final options = omni.launchOptions;
    return [
      _fields(context, [
        '全双工 duplex_mode：${options.duplexMode}',
        '媒体类型 media_type：${options.mediaType}',
        'TTS use_tts：${options.useTts}',
        'FC fc_mode：${options.fcMode}',
        '视觉后端 vision_backend：${options.visionBackend}',
        'TTS GPU 层 tts_gpu_layers：${options.ttsGpuLayers}',
        'Token2Wav 设备 token2wav_device：${options.token2wavDevice}',
        '上下文 --ctx-size：${options.contextSize}',
        '权重加载：${options.moeSlotBank > 0 ? 'LES 按需加载' : '常规内存映射'}',
        'MoE Slot Bank --moe-slot-bank：${options.moeSlotBank}',
        'MoE Decode Window --moe-decode-window：${options.moeDecodeWindow}',
        'ls_decision_mode：${options.lsDecisionMode ?? '默认'}',
        'speak_threshold：${options.speakThreshold ?? '默认'}',
        'ls_strict_unit：${options.lsStrictUnit ?? '默认'}',
        'ls_log_prob：${options.lsLogProb ?? '默认'}',
        'sliding_window_mode：${options.slidingWindowMode ?? '默认'}',
        'max_slice_nums：${options.maxSliceNums ?? '默认'}',
      ]),
    ];
  }

  List<Widget> _sessionChildren(BuildContext context) {
    final theme = Theme.of(context);
    final session = omni.session;
    if (session == null || session.isEmpty) {
      return [
        Text(
          '等待客户端建立会话',
          key: const Key('omni-session-empty'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ];
    }
    return [
      _fields(context, [
        '会话 ID：${session.sessionId ?? '—'}',
        'mode：${session.mode ?? '—'}',
        'fc：${_bool(session.fc)}',
        'use_tts：${_bool(session.useTts)}',
        'fc_duplex：${_bool(session.fcDuplex)}',
        '转发连接：${session.relayConnected}',
        '决策模式：${session.lsMode ?? '—'}',
        '决策修正：${_bool(session.lsFix)}',
        '说话阈值：${session.lsThreshold ?? '—'}',
        '严格单元：${_bool(session.lsStrictUnit)}',
        '记录概率：${_bool(session.lsLogProb)}',
        '听说决策 ls_decision：${session.lsDecision ?? '—'}',
        '说话概率 p_speak：${session.pSpeak ?? '—'}',
        '视觉 Token：${session.visionTokens ?? '—'}',
        '视觉切片：${session.visionSlices ?? '—'}',
      ]),
    ];
  }

  List<Widget> _frameChildren(BuildContext context) {
    final theme = Theme.of(context);
    final frames = omni.frames;
    final idle =
        omni.idleCleared || (omni.live?.sessions == 0 && frames.isEmpty);
    final children = <Widget>[];
    if (omni.metricsSessionDir != null) {
      children.add(
        Text(
          '指标会话目录：${omni.metricsSessionDir}',
          key: const Key('omni-metrics-dir'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }
    if (idle) {
      children.add(
        Text(
          '空闲，已清除旧帧',
          key: const Key('omni-frames-idle'),
          style: theme.textTheme.bodySmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      );
    }
    if (omni.metricsError != null) {
      children.add(
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            'metrics.csv 读取错误：${omni.metricsError}',
            key: const Key('omni-metrics-error'),
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.error,
            ),
          ),
        ),
      );
    }
    if (idle) return children;
    if (frames.isEmpty) {
      children.add(
        Text(
          '尚未读取到逐帧指标（等待 metrics.csv 尾部完整行）',
          key: const Key('omni-frames-empty'),
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
      return children;
    }
    children.add(_frameTable(context, frames));
    return children;
  }

  Widget _frameTable(BuildContext context, List<OmniFrameMetric> frames) {
    final theme = Theme.of(context);
    const maxShown = 16;
    final shown = frames.length > maxShown
        ? frames.sublist(frames.length - maxShown)
        : frames;
    final rows = shown.reversed.toList();
    const widths = <double>[58, 78, 82, 88, 72, 84, 84, 136];
    const headers = <String>[
      '帧序号',
      '阶段',
      'prefill ms',
      'generate ms',
      'wall ms',
      'KV (n_past)',
      'TTS token',
      '队列 ms（主要 FC）',
    ];
    Widget row(List<String> cells, {Key? key, TextStyle? style}) => Row(
      key: key,
      children: [
        for (var i = 0; i < cells.length; i++)
          SizedBox(
            width: widths[i],
            child: Text(
              cells[i],
              style: style,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
    );
    final summary = frames.length > maxShown
        ? '最近 ${rows.length} 帧（最新在前，共 ${frames.length} 帧）'
        : '最近 ${rows.length} 帧（最新在前）';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          summary,
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 4),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              row(
                headers,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const Divider(height: 10),
              for (final metric in rows)
                row(
                  [
                    '${metric.frame}',
                    metric.kind.label,
                    _ms(metric.prefillMs),
                    _ms(metric.generateMs),
                    _ms(metric.wallMs),
                    metric.nPast?.toString() ?? '—',
                    metric.ttsTokens?.toString() ?? '—',
                    _ms(metric.queueMs),
                  ],
                  key: Key('omni-frame-${metric.frame}'),
                  style: theme.textTheme.bodySmall,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

String _bool(bool? value) => value == null ? '—' : '$value';

String _ms(double? value) {
  if (value == null || !value.isFinite || value < 0) return '—';
  if (value == value.roundToDouble()) return value.toInt().toString();
  return value.toStringAsFixed(1);
}
