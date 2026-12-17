import 'package:flutter/material.dart';

import '../storage/download_task_controller.dart';
import '../storage/hf_model_browser.dart';
import '../storage/model_downloader.dart';
import '../storage/model_package.dart';

export '../storage/download_task_controller.dart';

/// The selected package has one action; configuration lives in Settings.
class DownloadPanel extends StatelessWidget {
  const DownloadPanel({
    super.key,
    required this.downloads,
    required this.browser,
    required this.modelPackage,
    this.variantId,
    required this.libraryPath,
    this.onDownloadStarted,
  });

  final DownloadTaskController downloads;
  final HfModelBrowser browser;
  final ModelPackage? modelPackage;
  final String? variantId;
  final String libraryPath;
  final VoidCallback? onDownloadStarted;

  ModelVariant? get _variant {
    final variants = modelPackage?.variants;
    if (variants == null || variants.isEmpty) return null;
    if (variantId == null) return variants.length == 1 ? variants.single : null;
    final matches = variants.where((variant) => variant.id == variantId);
    return matches.length == 1 ? matches.single : null;
  }

  @override
  Widget build(BuildContext context) => StreamBuilder<HfBrowserState>(
    stream: browser.changes,
    initialData: browser.state,
    builder: (context, browserSnapshot) => StreamBuilder<DownloadState>(
      stream: downloads.downloader.changes,
      initialData: downloads.downloader.state,
      builder: (context, snapshot) {
        final repository = browserSnapshot.data!.repository;
        final variant = _variant;
        final canDownload =
            downloads.downloader.acceptsDownloads &&
            !snapshot.data!.isActive &&
            libraryPath.isNotEmpty &&
            browserSnapshot.data!.repositoryStatus == RequestStatus.ready &&
            modelPackage != null &&
            variant != null &&
            variant.canDownload &&
            repository?.summary.id == modelPackage!.repository.summary.id &&
            repository?.revision == modelPackage!.repository.revision;
        return Padding(
          padding: const EdgeInsets.only(top: 24),
          child: SizedBox(
            width: double.infinity,
            height: 40,
            child: FilledButton.icon(
              onPressed: canDownload
                  ? () {
                      downloads.start(
                        selection: modelPackage!.selectVariant(variant.id),
                        currentRepository: repository!,
                        libraryPath: libraryPath,
                      );
                      onDownloadStarted?.call();
                    }
                  : null,
              icon: const Icon(Icons.download_outlined, size: 18),
              label: const Text('下载'),
            ),
          ),
        );
      },
    ),
  );
}
