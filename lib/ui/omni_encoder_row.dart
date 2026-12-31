import 'package:flutter/material.dart';

import '../engines/omni_encoders.dart';
import '../storage/model_downloader.dart';
import 'byte_size_formatter.dart';

class OmniEncoderRow extends StatelessWidget {
  const OmniEncoderRow({super.key, required this.task});
  final OmniEncoderDownload task;

  @override
  Widget build(BuildContext context) {
    final progress = task.downloader.state;
    final installed = task.installed;
    final label = task.error != null
        ? '重试'
        : task.updateAvailable && installed != null
        ? '更新'
        : installed == null
        ? '下载'
        : '检查更新';
    final total = progress.totalBytes ?? task.fileSize;
    final detail = task.busy
        ? task.checking
              ? '检查官方清单…'
              : progress.status == DownloadStatus.downloading
              ? '${formatByteSize(progress.downloadedBytes)} / ${formatByteSize(total)}'
              : '校验中…'
        : task.error ??
              (task.updateAvailable && installed != null
                  ? '有可用更新'
                  : task.status ?? (installed == null ? '未安装' : '已安装'));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${task.kind.label} · ${formatByteSize(task.fileSize)}',
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    Text(
                      [
                        detail,
                        if (installed != null)
                          'SHA-256 ${installed.substring(0, 8)}',
                      ].join(' · '),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: task.error != null
                            ? Theme.of(context).colorScheme.error
                            : null,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                key: ValueKey('omni-${task.kind.name}-download'),
                onPressed: task.busy
                    ? task.cancel
                    : () => task.run(
                        checkOnly:
                            installed != null &&
                            !task.updateAvailable &&
                            task.error == null,
                      ),
                child: Text(task.busy ? '取消' : label),
              ),
            ],
          ),
          if (task.busy)
            LinearProgressIndicator(
              value:
                  !task.checking &&
                      progress.status == DownloadStatus.downloading &&
                      total > 0
                  ? (progress.downloadedBytes / total).clamp(0, 1)
                  : null,
            ),
        ],
      ),
    );
  }
}
