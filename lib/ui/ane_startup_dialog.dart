import 'package:flutter/material.dart';

import '../engines/ane_startup.dart';
import '../engines/engine_logs.dart';

Future<void> showAneStartup(
  BuildContext context,
  List<EngineLogEntry> entries,
) {
  final runs = AneStartup.fromLogs(entries).toList();
  final now = DateTime.now();
  return showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('GhostAneEmbed 启动诊断'),
      content: SizedBox(
        width: 600,
        child: SingleChildScrollView(
          child: SelectionArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (runs.isEmpty)
                  const Text('保留的日志中还没有模型准备记录。')
                else
                  const Text(
                    '按打开时保留的日志显示，左列为 token 档位。整档准备包含校验、编译和加载，不能与系统编译耗时相加。',
                  ),
                for (final run in runs) ...[
                  const Divider(height: 24),
                  Text(
                    '${run.first.instance} · PID ${run.first.pid}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text(
                    '${run.first.time.toString().substring(0, 19)} · ${run.ready == null ? '未见就绪记录' : '已就绪'}',
                  ),
                  const SizedBox(height: 10),
                  for (final tokens in run.stages.keys.toList()..sort())
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: 68,
                            child: Text(
                              '$tokens',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          Expanded(
                            child: Text(
                              run.stages[tokens]!.isEmpty
                                  ? '等待档位结果'
                                  : run.stages[tokens]!.join(' · '),
                            ),
                          ),
                        ],
                      ),
                    ),
                  _SystemTiming(run, now),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

class _SystemTiming extends StatefulWidget {
  const _SystemTiming(this.run, this.now);
  final AneStartup run;
  final DateTime now;
  @override
  State<_SystemTiming> createState() => _SystemTimingState();
}

class _SystemTimingState extends State<_SystemTiming> {
  Future<List<Duration>?>? _query;
  @override
  Widget build(BuildContext context) {
    final run = widget.run;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextButton.icon(
          icon: const Icon(Icons.timer_outlined, size: 16),
          label: const Text('查询 ANE 系统编译耗时'),
          onPressed: _query == null
              ? () {
                  setState(() {
                    _query = readAneCompilations(
                      run.first.pid!,
                      run.first.time,
                      run.ready ?? widget.now,
                    );
                  });
                }
              : null,
        ),
        if (_query == null)
          const Text('Core ML 复用时，ANE 仍可能重新编译。点击查询本机系统日志。')
        else
          FutureBuilder<List<Duration>?>(
            future: _query,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Text('正在查询本机日志…');
              }
              final times = snapshot.data;
              if (times == null) {
                return const Text('系统记录不足或查询失败，无法判断 ANE 编译情况。');
              }
              if (times.isEmpty) {
                return const Text('此时间段未发现匹配的 ANE 编译记录，不能据此确认缓存命中。');
              }
              final seconds =
                  times.fold<int>(0, (sum, d) => sum + d.inMilliseconds) / 1000;
              return Text(
                '疑似关联 ${times.length} 次 ANE 编译，共 ${seconds.toStringAsFixed(2)} 秒。\n${times.map((d) => "${(d.inMilliseconds / 1000).toStringAsFixed(2)} 秒").join(" · ")}\n按编译结束后 350 ms 内本进程创建程序匹配，其他并发任务可能影响结果。',
              );
            },
          ),
      ],
    );
  }
}
