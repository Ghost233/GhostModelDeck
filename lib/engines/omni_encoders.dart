import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../storage/atomic_json_file.dart';
import '../storage/hf_model_browser.dart';
import '../storage/model_downloader.dart';
import '../storage/model_io_worker.dart';

enum OmniEncoder {
  vision('视觉编码器', 1106898496),
  audio('音频编码器', 630791392);

  const OmniEncoder(this.label, this.initialBytes);
  final String label;
  final int initialBytes;
  String get path => '$name/MiniCPM-o-5_5-$name-F16.gguf';
}

/// Each encoder has its own transfer, cancellation and active version. Updates
/// never modify a file referenced by a running instance.
class OmniEncoderDownload {
  OmniEncoderDownload(this.root, this.kind, this.notify, {this.endpoint})
    : downloader = ModelDownloader(hfEndpoint: endpoint) {
    _subscription = downloader.changes.listen((_) => notify());
    ready = _restore();
  }
  static const repository = 'openbmb/MiniCPM-o-5_5-gguf';
  final Directory root;
  final OmniEncoder kind;
  final void Function() notify;
  final Uri? endpoint;
  final ModelDownloader downloader;
  late final StreamSubscription<DownloadState> _subscription;
  late final Future<void> ready;
  HfModelBrowser? _browser;
  HfRepositoryFiles? _available;
  String? _installed;
  String? get installed => _installed;
  File get _receipt => File('${root.path}/${kind.name}.json');
  File _file(String hash) =>
      File('${root.path}/${kind.name}/$hash/$repository/${kind.path}');
  String? error;
  bool busy = false,
      checking = false,
      touched = false,
      _closed = false,
      _cancelled = false;
  String? status;
  bool get updateAvailable => _available != null;
  int get fileSize => _available?.files.single.sizeBytes ?? kind.initialBytes;
  Future<void> _restore() async {
    try {
      if (!await _receipt.exists()) return;
      final hash =
          jsonDecode(await _receipt.readAsString())['sha256'] as String;
      if (RegExp(r'^[a-f0-9]{64}$').hasMatch(hash) &&
          await _file(hash).exists()) {
        _installed = hash;
      }
    } catch (_) {
      error = '安装记录不可用，请重新下载';
    } finally {
      notify();
    }
  }

  Future<File?> verified() async {
    await ready;
    final hash = _installed;
    if (hash == null) return null;
    final file = _file(hash);
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.resolveSymbolicLinks() != file.absolute.path ||
        await sha256FileInIsolate(file.path) != hash) {
      if (hash == _installed) {
        _installed = null;
        error = '文件损坏或缺失，请重新下载';
        touched = true;
        notify();
      }
      return null;
    }
    return file;
  }

  Future<void> ensureInstalled() async {
    if (busy || _closed) return;
    try {
      if (await verified() != null) return;
    } on FileSystemException {
      error = '无法读取已下载的文件';
    }
    await run();
  }

  void cancel() {
    _cancelled = true;
    _browser?.close();
    downloader.cancel();
  }

  Future<void> run({bool checkOnly = false}) async {
    if (busy || _closed) return;
    busy = true;
    touched = true;
    checking = true;
    error = null;
    status = null;
    _cancelled = false;
    notify();
    try {
      await ready;
      if (_closed || _cancelled) return;
      final browser = _browser = HfModelBrowser(endpoint: endpoint);
      await browser.selectRepository(repository);
      if (_closed || _cancelled) return;
      final repo = browser.state.repository;
      if (repo == null || repo.summary.id != repository) {
        throw FormatException(browser.state.repositoryError ?? '无法读取官方编码器清单');
      }
      final file = repo.files.where((f) => f.path == kind.path).singleOrNull;
      final hash = file?.sha256?.toLowerCase();
      if (file == null ||
          hash == null ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash) ||
          (file.sizeBytes ?? 0) < 1) {
        throw const FormatException('官方清单缺少文件、大小或 SHA-256');
      }
      if (hash == _installed && await verified() != null) {
        _available = null;
        status = '已是最新';
        return;
      }
      _available = HfRepositoryFiles(
        summary: repo.summary,
        revision: repo.revision,
        requestedRevision: repo.requestedRevision,
        source: repo.source,
        files: [file],
      );
      if (checkOnly || _closed || _cancelled) return;
      checking = false;
      error = null;
      notify();
      final target = _file(hash);
      final store = Directory('${root.path}/${kind.name}/$hash');
      final manifests = Directory(
        '${store.path}/.ghostmodeldeck/installations',
      );
      if (await target.exists()
          ? await sha256FileInIsolate(target.path) != hash
          : await manifests.exists()) {
        if (await store.resolveSymbolicLinks() != store.absolute.path) {
          throw const FormatException('编码器路径异常');
        }
        await store.rename(
          '${store.path}.invalid-${DateTime.now().microsecondsSinceEpoch}',
        );
      }
      if (_closed || _cancelled) return;
      if (!await target.exists()) {
        final old = downloader.state.status;
        await downloader.download(
          repository: _available!,
          selectedFilePaths: {file.path},
          libraryDirectory: store,
          restart:
              old == DownloadStatus.restartRequired ||
              old == DownloadStatus.failed,
        );
        if (_closed || _cancelled) return;
        if (downloader.state.status != DownloadStatus.installed) {
          throw FormatException(downloader.state.error ?? '下载未完成');
        }
      }
      if (await target.resolveSymbolicLinks() != target.absolute.path ||
          await target.length() != file.sizeBytes ||
          await sha256FileInIsolate(target.path) != hash) {
        throw const FormatException('编码器校验失败');
      }
      if (_closed || _cancelled) return;
      await AtomicJsonFile(_receipt)
          .writeJson({'sha256': hash, 'revision': repo.revision});
      _installed = hash;
      _available = null;
      status = '已安装';
    } on FormatException catch (e) {
      error = e.message;
    } catch (_) {
      error = '编码器安装失败，请检查网络和磁盘空间';
    } finally {
      if (_cancelled) {
        error = null;
        status = '已取消';
      }
      _browser?.close();
      _browser = null;
      checking = false;
      busy = false;
      notify();
    }
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();
  Future<void> _close() async {
    _closed = true;
    cancel();
    await _subscription.cancel();
    await downloader.close();
  }
}
