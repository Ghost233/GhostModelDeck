import 'dart:io';

import 'download_preferences.dart';
import 'hf_model_browser.dart';
import 'model_downloader.dart';
import 'model_package.dart';

/// Keeps the task's source, revision and destination across cancel/retry.
class DownloadTaskController {
  DownloadTaskController({required this.downloader, required this.preferences});

  final ModelDownloader downloader;
  final DownloadPreferences preferences;
  ModelPackageSelection? _selection;
  HfRepositoryFiles? _repository;
  String? _libraryPath;
  DownloadSource? _source;

  bool get canRetry =>
      _selection != null &&
      downloader.acceptsDownloads &&
      !downloader.state.isActive;

  Future<void> start({
    required ModelPackageSelection selection,
    required HfRepositoryFiles currentRepository,
    required String libraryPath,
  }) async {
    if (!downloader.acceptsDownloads || downloader.state.isActive) return;
    _selection = selection;
    _repository = currentRepository;
    _libraryPath = libraryPath;
    _source = preferences.source;
    await _run();
  }

  Future<void> retry({bool restart = false}) async {
    if (!canRetry) return;
    await _run(restart: restart);
  }

  Future<void> _run({bool restart = false}) async {
    try {
      await downloader.downloadPackage(
        selection: _selection!,
        currentRepository: _repository!,
        libraryDirectory: Directory(_libraryPath!),
        source: _source!,
        restart: restart,
      );
    } catch (_) {
      // The desktop displays terminal cleanup failure through downloader state.
      // The owning downloader still rejects close/manager shutdown with it.
      if (downloader.acceptsDownloads ||
          downloader.state.status != DownloadStatus.failed) {
        rethrow;
      }
    }
  }
}
