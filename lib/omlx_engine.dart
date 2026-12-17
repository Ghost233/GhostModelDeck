import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'engine_redownload.dart';

import 'dart:math';

import 'package:crypto/crypto.dart';

import 'chat_protocol.dart';
import 'engine_runtime.dart';
import 'engine_logs.dart';
import 'jev_debug.dart';
import 'engine_launch_configuration.dart';
import 'engine_parameter_recognition.dart';
import 'ephemeral_port_allocator.dart';
import 'model_library.dart';
import 'model_use_registry.dart';
import 'native_text_api.dart';
import 'runtime_monitor.dart';
import 'engine_install_progress.dart';
import 'managed_engine_release.dart';

class OmlxException implements Exception {
  const OmlxException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum OmlxInstallationStatus { notInstalled, installing, installed, failed }

/// Observed installer identity, not a model capability or Ready assertion.
class OmlxRuntimeIdentity {
  const OmlxRuntimeIdentity({required this.python, required this.architecture});
  final String python;
  final String architecture;
}

class OmlxReceipt {
  const OmlxReceipt({
    required this.bundleManifestSha256,
    required this.entries,
    required this.sizeBytes,
    required this.runtimeIdentity,
    this.dmgSha256,
    this.parameterRecognition,
    this.releaseLabel = '0.7.0',
    this.build = '2987',
  });
  final String releaseLabel;
  final String build;
  final String bundleManifestSha256;
  final int entries;
  final int sizeBytes;
  final String? dmgSha256;
  final OmlxRuntimeIdentity runtimeIdentity;
  // Current inspection only; help observations are never installation identity
  // or persisted rules. The receipt is published after validation and cleanup.
  final EngineParameterRecognition? parameterRecognition;
  Map<String, Object?> toJson() => {
    'release': releaseLabel,
    'build': build,
    'bundleManifestSha256': bundleManifestSha256,
    'entries': entries,
    'sizeBytes': sizeBytes,
    'dmgSha256': dmgSha256,
    'python': runtimeIdentity.python,
    'architecture': runtimeIdentity.architecture,
  };
  static OmlxReceipt fromJson(Object? value) {
    if (value is! Map ||
        value['release'] is! String ||
        value['build'] is! String ||
        (value['build'] as String).isEmpty ||
        value['bundleManifestSha256'] is! String ||
        !RegExp(r'^[a-f0-9]{64}$')
            .hasMatch(value['bundleManifestSha256'] as String) ||
        value['entries'] is! int ||
        (value['entries'] as int) <= 0 ||
        value['sizeBytes'] is! int ||
        (value['sizeBytes'] as int) <= 0 ||
        value['python'] is! String ||
        value['architecture'] != 'arm64' ||
        (value['dmgSha256'] != null && value['dmgSha256'] is! String)) {
      throw const OmlxException('oMLX 安装收据无效');
    }
    return OmlxReceipt(
      releaseLabel: value['release'] as String,
      build: value['build'] as String,
      bundleManifestSha256: value['bundleManifestSha256'] as String,
      entries: value['entries'] as int,
      sizeBytes: value['sizeBytes'] as int,
      runtimeIdentity: OmlxRuntimeIdentity(
        python: value['python'] as String,
        architecture: 'arm64',
      ),
      dmgSha256: value['dmgSha256'] as String?,
    );
  }
}

class OmlxState {
  const OmlxState({
    required this.status,
    this.receipt,
    this.error,
    this.residualDirectory,
    this.ownedDevice,
  });
  final OmlxInstallationStatus status;
  final OmlxReceipt? receipt;
  final String? error;

  /// Retained on cleanup failure. Never advertised as removable/installed.
  final String? residualDirectory;
  final String? ownedDevice;
}

class OmlxRemovalPlan {
  OmlxRemovalPlan._(this._owner, this.receipt, this.bundlePath, this._snapshot);
  final Object _owner;
  final OmlxReceipt receipt;
  final String bundlePath;
  final String _snapshot;
  int get sizeBytes => receipt.sizeBytes;
}

/// Injectable adapters are only process and artifact HTTP I/O, not business rules.
abstract interface class OmlxProcessIO {
  Future<ProcessResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
    String? workingDirectory,
    Map<String, String> environment = const {},
    String? input,
  });
  Future<void> download(Uri url, File destination);
}

abstract interface class OmlxProgressiveDownload {
  Future<void> downloadWithProgress(
    Uri url,
    File destination, {
    required DecisionCancellation cancellation,
    required void Function(int bytes) onProgress,
  });
}

class NativeOmlxProcessIO implements OmlxProcessIO, OmlxProgressiveDownload {
  @override
  Future<ProcessResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
    String? workingDirectory,
    Map<String, String> environment = const {},
    String? input,
  }) async {
    final child = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: {
        'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
        'LC_ALL': 'C',
        ...environment,
      },
      includeParentEnvironment: false,
    );
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    try {
      if (input != null) child.stdin.write(input);
      await child.stdin.close();
      final code = await child.exitCode.timeout(timeout);
      final collected = await Future.wait([output, errors]);
      return ProcessResult(child.pid, code, collected[0], collected[1]);
    } catch (_) {
      // A failed stdin write/close or decode owns the child just as a timeout does.
      // Kill and collect before the installation operation can release admission.
      child.kill(ProcessSignal.sigkill);
      await child.exitCode;
      try {
        await Future.wait([output, errors]);
      } catch (_) {
        /* Discard raw output. */
      }
      throw const OmlxException('oMLX 原生检查失败或超时，子进程已回收');
    }
  }

  @override
  Future<void> download(Uri url, File destination) => downloadWithProgress(
    url,
    destination,
    cancellation: DecisionCancellation(),
    onProgress: (_) {},
  );

  @override
  Future<void> downloadWithProgress(
    Uri url,
    File destination, {
    required DecisionCancellation cancellation,
    required void Function(int bytes) onProgress,
  }) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 60);
    final remove = cancellation.listen(() => client.close(force: true));
    try {
      if (cancellation.isCancelled) throw const OmlxException('oMLX 下载已取消');
      final request = await client.getUrl(url);
      final response = await request.close().timeout(
        const Duration(seconds: 60),
      );
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        throw const OmlxException('oMLX 官方分发下载失败');
      }
      final sink = destination.openWrite();
      try {
        var received = 0;
        final clock = Stopwatch()..start();
        await for (final bytes in response.timeout(
          const Duration(seconds: 60),
        )) {
          if (cancellation.isCancelled) throw const OmlxException('oMLX 下载已取消');
          received += bytes.length;
          sink.add(bytes);
          if (received == bytes.length || clock.elapsedMilliseconds >= 100) {
            onProgress(received);
            clock.reset();
          }
        }
        await sink.flush();
        onProgress(received);
      } finally {
        await sink.close();
      }
    } finally {
      remove();
      client.close(force: true);
    }
  }
}

class _Manifest {
  const _Manifest(this.digest, this.entries, this.bytes);
  final String digest;
  final int entries;
  final int bytes;
}

/// Injectable seam for launching the owned front-end `serve` process. The
/// production adapter uses Process.start; tests hand out boundary doubles.
abstract class OmlxPoolIO {
  Future<OmlxPoolChild> start(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String> environment = const {},
  });
}

abstract class OmlxPoolChild {
  int get pid;
  Future<int> get exitCode;
  Stream<List<int>> get stdout;
  Stream<List<int>> get stderr;
  void kill([ProcessSignal signal = ProcessSignal.sigterm]);
}

class _NativeOmlxPoolChild implements OmlxPoolChild {
  _NativeOmlxPoolChild(this._process);
  final Process _process;
  @override
  int get pid => _process.pid;
  @override
  Future<int> get exitCode => _process.exitCode;
  @override
  Stream<List<int>> get stdout => _process.stdout;
  @override
  Stream<List<int>> get stderr => _process.stderr;
  @override
  void kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _process.kill(signal);
}

class NativeOmlxPoolIO implements OmlxPoolIO {
  const NativeOmlxPoolIO();
  @override
  Future<OmlxPoolChild> start(
    String executable,
    List<String> arguments, {
    String? workingDirectory,
    Map<String, String> environment = const {},
  }) async {
    final process = await Process.start(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: false,
    );
    return _NativeOmlxPoolChild(process);
  }
}

/// Last path segment after the final separator (model id from its directory).
String _baseName(String path) => path.substring(path.lastIndexOf('/') + 1);

/// Everything before the final separator (the owning model directory).
String _dirName(String path) => path.substring(0, path.lastIndexOf('/'));

/// Request-facing failures of the owned pool. [notReady] is a fence verdict,
/// never a hidden retry or background load.
enum OmlxRequestKind {
  notReady,
  cancelled,
  serviceFailed,
  invalidResponse,
  timeout,
}

class OmlxRequestException implements Exception {
  const OmlxRequestException(this.kind, this.message);
  final OmlxRequestKind kind;
  final String message;
  @override
  String toString() => message;
}

/// Owns the native oMLX installation, its exact validation lifecycle, and the
/// owned front-end model pool: one supervised serve process per generation,
/// pin-only enablement, fenced routing, and exact stop/recycle semantics.
class OmlxEngine
    implements
        EngineRuntime,
        RuntimeMonitorSource,
        EngineLogSource,
        NativeTextRuntime {
  OmlxEngine({
    required this.installationDirectory,
    ManagedEngineRelease? release,
    OmlxProcessIO? io,
    this._library,
    OmlxPoolIO? poolIo,
    this._useRegistry,
    this._poolLoadTimeout = const Duration(seconds: 120),
    this._poolStopTimeout = const Duration(seconds: 20),
    EngineLogBuffer? engineLogs,
  }) : _selectedRelease =
           release ??
           ManagedEngineRelease(
             family: EngineFamily.omlx,
             tag: 'v0.7.0',
             url: Uri.parse(artifactUrl),
             sha256: dmgDigest,
             sizeBytes: 830879938,
           ),
       io = io ?? NativeOmlxProcessIO(),
       _poolIo = poolIo ?? const NativeOmlxPoolIO(),
       engineLogs = engineLogs ?? EngineLogBuffer(),
       _ownsLogs = engineLogs == null;
  @override
  final EngineLogBuffer engineLogs;
  final bool _ownsLogs;
  static const dmgDigest =
      '2e3bb06ac6ee7f50986ba1417e909d432ccd2be471db752a4a2d3b5651e3bce0';
  static const artifactUrl =
      'https://github.com/jundot/omlx/releases/download/v0.7.0/oMLX-0.7.0-macos26-27.dmg';
  static const builderPath =
      '/Users/cryingneko/Workspace/omlx/omlx/packaging/_export/cpython-3.11/lib/python3.11/site-packages';
  final OmlxProcessIO io;
  final Directory installationDirectory;
  ManagedEngineRelease _selectedRelease;
  ManagedEngineRelease get release => _selectedRelease;
  void selectRelease(ManagedEngineRelease value) {
    assertRemovable();
    if (value.family != EngineFamily.omlx ||
        state.status == OmlxInstallationStatus.installing) {
      throw const OmlxException('oMLX 发行选择无效或安装尚未结束');
    }
    _selectedRelease = value;
  }

  final _changes = StreamController<OmlxState>.broadcast();
  OmlxState _state = const OmlxState(
    status: OmlxInstallationStatus.notInstalled,
  );
  final _inspectionResiduals = <String>{};
  OmlxState get state => _state;
  Stream<OmlxState> get changes => _changes.stream;
  EngineInstallProgress? installationProgress;
  DecisionCancellation? _downloadCancellation;
  void cancelInstallation() {
    if (_state.status != OmlxInstallationStatus.installing) return;
    _downloadCancellation?.cancel();
    _epoch++;
  }

  void _installProgress(
    EngineInstallPhase phase,
    int bytes, {
    double bytesPerSecond = 0,
    String? error,
  }) {
    installationProgress = EngineInstallProgress(
      phase,
      received: bytes,
      total: release.sizeBytes,
      bytesPerSecond: bytesPerSecond,
      error: error,
    );
    if (!_changes.isClosed) _changes.add(_state);
  }

  Future<void> _operations = Future.value();
  int _epoch = 0;
  bool _closed = false;
  bool _held = false;
  int _admissionHolds = 0;
  bool _redownloading = false;
  final ModelLibrary? _library;
  final OmlxPoolIO _poolIo;
  final ModelUseRegistry? _useRegistry;
  final Duration _poolLoadTimeout;
  final Duration _poolStopTimeout;
  final List<_OmlxRun> _runs = <_OmlxRun>[];
  final _configured = <String, OmlxEngine>{};
  final _configuredStarts = <String, Future<RuntimeInstance>>{};
  int _configuredGeneration = 0;
  final _configuredSubscriptions = <String, StreamSubscription<OmlxState>>{};
  Directory? _selectedBundle;
  EngineLaunchConfiguration? _selectedConfiguration;
  String? _selectedModelDirectory;
  String? _launchInstanceId;
  int? _launchRevision;
  bool _temporaryTest = false;
  String? _runtimePrefix;
  _OmlxPool? _startingPool;
  _OmlxPool? _pool;
  Future<void> _poolQueue = Future<void>.value();
  int _runtimeIds = 0;
  int _poolGeneration = 0;
  int _startHolds = 0;
  final _runtimeStarts = <Future<RuntimeInstance>>{};
  void Function() holdInstallationAdmission() {
    cancelInstallation();
    _admissionHolds++;
    _epoch++;
    var released = false;
    return () {
      if (!released) {
        released = true;
        _admissionHolds--;
      }
    };
  }

  Directory get _versionDirectory =>
      Directory('${installationDirectory.path}/${release.version}');
  Directory get bundle =>
      _selectedBundle ?? Directory('${_versionDirectory.path}/oMLX.app');
  File get _marker => File('${_versionDirectory.path}/installation.json');
  void _set(OmlxState state) {
    _state = _inspectionResiduals.isEmpty
        ? state
        : OmlxState(
            status: OmlxInstallationStatus.failed,
            receipt: state.receipt,
            error: state.error ?? 'oMLX 私有检查目录清理未完成',
            residualDirectory:
                state.residualDirectory ?? _inspectionResiduals.first,
            ownedDevice: state.ownedDevice,
          );
    if (!_changes.isClosed) _changes.add(_state);
  }

  Future<T> _serial<T>(Future<T> Function(int epoch) work) {
    if (_closed || _held || _admissionHolds != 0) {
      return Future.error(const OmlxException('oMLX 安装管理正在退出或回收'));
    }
    final epoch = _epoch;
    final result = _operations.then((_) {
      _check(epoch);
      return work(epoch);
    });
    _operations = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  void _check(int epoch) {
    if (_closed || epoch != _epoch) throw const OmlxException('oMLX 操作已取消');
  }

  Future<ProcessResult> _run(
    String executable,
    List<String> arguments, {
    Duration timeout = const Duration(seconds: 120),
    String? input,
    String? cwd,
    Map<String, String> env = const {},
  }) async {
    final result = await io.run(
      executable,
      arguments,
      timeout: timeout,
      workingDirectory: cwd,
      environment: {'LC_ALL': 'C', ...env},
      input: input,
    );
    if (result.exitCode != 0) throw const OmlxException('oMLX 原生验证失败');
    return result;
  }

  Future<bool> _isEmptyDirectory(Directory directory) async {
    try {
      return await directory.list(followLinks: false).isEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<Map<String, Object?>> _plist(String input) async {
    final result = await _run('/usr/bin/plutil', [
      '-convert',
      'json',
      '-o',
      '-',
      '-',
    ], input: input);
    final value = jsonDecode(result.stdout.toString());
    if (value is! Map<String, dynamic>) {
      throw const OmlxException('oMLX 原生属性格式无效');
    }
    return Map<String, Object?>.from(value);
  }

  Future<int> _uid() async {
    final result = await _run('/usr/bin/id', [
      '-u',
    ], timeout: const Duration(seconds: 10));
    final uid = int.tryParse(result.stdout.toString().trim());
    if (uid == null || uid <= 0) {
      throw const OmlxException('oMLX 启动安全检查无法确认当前用户');
    }
    return uid;
  }

  /// `%Mp%Lp` keeps the set-uid/set-gid/sticky digit that `%Lp` alone drops;
  /// macOS prints a sticky directory such as /private/tmp as plain 777
  /// without it, which made trusted system sticky roots unreachable.
  static const _statFields = '%u:%g:%Mp%Lp:%HT';

  Future<void> _safeDirectory(
    String path,
    int uid, {
    bool private = false,
    bool sticky = false,
  }) async {
    final result = await _run('/usr/bin/stat', [
      '-f',
      _statFields,
      path,
    ], timeout: const Duration(seconds: 10));
    final fields = result.stdout.toString().trim().split(':');
    final owner = fields.length == 4 ? int.tryParse(fields[0]) : null;
    final mode = fields.length == 4 ? int.tryParse(fields[2], radix: 8) : null;
    final trustedSticky =
        sticky && owner == 0 && mode != null && mode & 0x200 != 0;
    if (owner == null ||
        mode == null ||
        fields[3] != 'Directory' ||
        (!trustedSticky && mode & 0x12 != 0) ||
        ((owner != 0 && owner != uid) && mode & 0x80 != 0) ||
        (private && (owner != uid || mode & 0x3f != 0))) {
      throw const OmlxException('oMLX 路径存在链接、权限歧义或其他用户可写祖先');
    }
    final acl = await _run('/bin/ls', [
      '-lde',
      path,
    ], timeout: const Duration(seconds: 10));
    final lines = acl.stdout.toString().trim().split('\n');
    // Deny-only ACEs (for example the standard `group:everyone deny delete`
    // on macOS home directories) can only restrict access, never widen it;
    // any allow entry or unclassifiable line stays fail-closed.
    if (!RegExp(r'^d[rwxstST-]{9}[+@]?\s').hasMatch(lines[0]) ||
        lines
            .skip(1)
            .any(
              (line) =>
                  !RegExp(r'^\s*\d+: (user|group):\S+ deny [a-z_,]+$')
                      .hasMatch(line),
            )) {
      throw const OmlxException('oMLX 路径 ACL 无法安全分类');
    }
  }

  Future<void> _ancestors(String path, int uid, {bool sticky = false}) async {
    await _safeDirectory('/', uid, sticky: sticky);
    var current = '';
    for (final part in path.split('/').where((p) => p.isNotEmpty)) {
      current = '$current/$part';
      await _safeDirectory(current, uid, sticky: sticky);
    }
  }

  Future<void> _builderGate() async {
    final uid = await _uid();
    await _safeDirectory('/', uid);
    var path = '';
    var missing = false;
    for (final part in builderPath.split('/').where((p) => p.isNotEmpty)) {
      path = '$path/$part';
      final result = await io.run(
        '/usr/bin/stat',
        ['-f', _statFields, path],
        timeout: const Duration(seconds: 10),
        environment: const {'LC_ALL': 'C'},
      );
      if (result.exitCode != 0) {
        // No bool.exists: permission/parse/other errors do not count as absence.
        if (result.exitCode == 1 &&
            result.stderr.toString().contains('No such file or directory')) {
          missing = true;
          continue;
        }
        throw const OmlxException('oMLX builder 路径无法安全分类');
      }
      if (missing) throw const OmlxException('oMLX builder 路径检查发生变化');
      try {
        await _safeDirectory(path, uid);
      } on OmlxException {
        throw const OmlxException('oMLX builder 路径存在链接、权限歧义或其他用户可写祖先');
      }
      if (path == builderPath) {
        throw const OmlxException('oMLX builder 路径存在，拒绝启动 Python');
      }
    }
    if (!missing) throw const OmlxException('oMLX builder 路径存在');
  }

  Future<Directory> _privateDirectory(String prefix) async {
    await installationDirectory.create(recursive: true);
    final parent = Directory(
      await installationDirectory.resolveSymbolicLinks(),
    );
    await _ancestors(parent.path, await _uid(), sticky: true);
    final directory = await parent.createTemp(prefix);
    try {
      await _run('/bin/chmod', [
        '700',
        directory.path,
      ], timeout: const Duration(seconds: 10));
      await _safeDirectory(directory.path, await _uid(), private: true);
      return directory;
    } catch (_) {
      // Creation already transferred ownership even if setup never returned.
      _inspectionResiduals.add(directory.path);
      _set(
        const OmlxState(
          status: OmlxInstallationStatus.failed,
          error: 'oMLX 私有目录初始化未完成，保留现场',
        ),
      );
      throw const OmlxException('oMLX 私有目录初始化未完成，保留现场');
    }
  }

  Future<({String release, String build})> _signature(Directory app) async {
    final plist = await _run('/usr/bin/plutil', [
      '-convert',
      'json',
      '-o',
      '-',
      '${app.path}/Contents/Info.plist',
    ]);
    final value = jsonDecode(plist.stdout.toString());
    return (
      release: value is Map && value['CFBundleShortVersionString'] is String
          ? value['CFBundleShortVersionString'] as String
          : '未知版本',
      build: value is Map && value['CFBundleVersion'] is String
          ? value['CFBundleVersion'] as String
          : 'unknown',
    );
  }

  // This is an installation metadata snapshot, not a package integrity check.
  Future<_Manifest> _inventory(Directory app) async {
    final canonical = await app.resolveSymbolicLinks();
    if (canonical != app.absolute.path) {
      throw const OmlxException('oMLX app 根路径不能是链接');
    }
    final executable = File('${app.path}/Contents/MacOS/omlx-cli');
    final stat = await executable.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw const OmlxException('oMLX 启动文件缺失');
    }
    return _Manifest(
      sha256
          .convert(
            utf8.encode(
              'omlx-cli:${stat.size}:${stat.modified.microsecondsSinceEpoch}',
            ),
          )
          .toString(),
      1,
      stat.size,
    );
  }

  Future<void> _bundleOwnership(Directory app) async {
    final uid = await _uid();
    await _ancestors(app.path, uid, sticky: true);
    final paths = <String>[app.path];
    await for (final entry in app.list(recursive: true, followLinks: false)) {
      if (await FileSystemEntity.type(entry.path, followLinks: false) !=
          FileSystemEntityType.link) {
        paths.add(entry.path);
      }
    }
    for (var index = 0; index < paths.length; index += 200) {
      final batch = paths.sublist(
        index,
        index + 200 > paths.length ? paths.length : index + 200,
      );
      final result = await _run('/usr/bin/stat', ['-f', _statFields, ...batch]);
      final lines = result.stdout.toString().trim().split('\n');
      if (lines.length != batch.length) {
        throw const OmlxException('oMLX 资源所有权证据不完整');
      }
      for (final line in lines) {
        final fields = line.split(':');
        final owner = fields.length == 4 ? int.tryParse(fields[0]) : null;
        final mode = fields.length == 4
            ? int.tryParse(fields[2], radix: 8)
            : null;
        if (owner == null ||
            mode == null ||
            mode & 0x12 != 0 ||
            ((owner != uid && owner != 0) && mode & 0x80 != 0)) {
          throw const OmlxException('oMLX 资源可由其他本地用户修改');
        }
      }
      // ACL presence is rejected rather than guessing group membership/deny order.
      final acl = await _run('/bin/ls', ['-lde', ...batch]);
      final aclLines = acl.stdout.toString().trim().split('\n');
      if (aclLines.length != batch.length ||
          aclLines.any(
            (line) => !RegExp(r'^[d-][rwxstST-]{9}[@]?\s').hasMatch(line),
          )) {
        throw const OmlxException('oMLX 资源 ACL 存在或无法解析');
      }
    }
  }

  Future<ProcessResult> _python(
    Directory app,
    Directory cwd,
    String executable,
    List<String> arguments, {
    bool optionalHelp = false,
  }) async {
    await _builderGate();
    await _safeDirectory(cwd.path, await _uid(), private: true);
    await _bundleOwnership(app);
    // Full-bundle ownership enumeration can be slow; make the baked-path check
    // again immediately before each launch, not only before that enumeration.
    await _builderGate();
    final resources = '${app.path}/Contents/Resources';
    try {
      return await _run(
        executable,
        arguments,
        timeout: Duration(
          seconds: optionalHelp
              ? 10
              : executable.endsWith('/omlx-cli')
              ? 60
              : 120,
        ),
        cwd: cwd.path,
        env: {
          'HOME': cwd.path,
          'TMPDIR': cwd.path,
          'PYTHONNOUSERSITE': '1',
          'PYTHONDONTWRITEBYTECODE': '1',
          if (executable.endsWith('/python3'))
            'PYTHONHOME': '$resources/Python/cpython-3.11',
          if (executable.endsWith('/python3'))
            'PYTHONPATH':
                '$resources:$resources/Python/framework-mlx-base/lib/python3.11/site-packages',
        },
      );
    } catch (_) {
      if (!optionalHelp) rethrow;
      // Only optional command I/O is soft. All private builder/ownership guards
      // above and the inspection's identity/content gates remain mandatory.
      return ProcessResult(0, 1, '', '');
    }
  }

  Future<OmlxReceipt> readParameters(
    Directory app, {
    OmlxReceipt? previousReceipt,
  }) => _serial(
    (epoch) => _readParameters(app, epoch, previousReceipt: previousReceipt),
  );

  Future<OmlxReceipt> _readParameters(
    Directory app,
    int epoch, {
    OmlxReceipt? previousReceipt,
  }) async {
    final metadata = await _inspect(app, epoch);
    final receipt = app.path == bundle.path
        ? (_state.receipt ?? metadata)
        : metadata;
    final cwd = await _privateDirectory('.inspect-');
    try {
      final help = await _python(
        app,
        cwd,
        '${app.path}/Contents/MacOS/omlx-cli',
        ['serve', '--help'],
        optionalHelp: true,
      );
      _check(epoch);
      final observed = OmlxReceipt(
        releaseLabel: receipt.releaseLabel,
        build: receipt.build,
        bundleManifestSha256: receipt.bundleManifestSha256,
        entries: receipt.entries,
        sizeBytes: receipt.sizeBytes,
        runtimeIdentity: receipt.runtimeIdentity,
        dmgSha256: receipt.dmgSha256,
        parameterRecognition:
            help.exitCode == 0 &&
                '${help.stdout}\n${help.stderr}'.length <= 512 * 1024
            ? EngineParameterRecognition.fromHelp(
                '${help.stdout}\n${help.stderr}',
                family: EngineFamily.omlx,
                version: receipt.releaseLabel,
                executablePath: '${app.path}/Contents/MacOS/omlx-cli',
                contentFingerprint: receipt.bundleManifestSha256,
                previous: previousReceipt?.parameterRecognition,
              )
            : (previousReceipt?.parameterRecognition ??
                      receipt.parameterRecognition ??
                      metadata.parameterRecognition ??
                      EngineParameterRecognition.builtIn(
                        family: EngineFamily.omlx,
                        version: receipt.releaseLabel,
                        executablePath: '${app.path}/Contents/MacOS/omlx-cli',
                        contentFingerprint: receipt.bundleManifestSha256,
                      ))
                  .withReadFailure(
                    version: receipt.releaseLabel,
                    notice: '本次帮助读取失败；保留原配置，由实际启动报告结果。',
                  ),
      );
      if (app.path == bundle.path &&
          _state.status == OmlxInstallationStatus.installed) {
        _set(
          OmlxState(
            status: OmlxInstallationStatus.installed,
            receipt: observed,
          ),
        );
      }
      return observed;
    } finally {
      if (await cwd.resolveSymbolicLinks() != cwd.path) {
        _inspectionResiduals.add(cwd.path);
        _set(
          const OmlxState(
            status: OmlxInstallationStatus.failed,
            error: 'oMLX 参数读取目录发生变化，保留现场',
          ),
        );
        throw const OmlxException('oMLX 参数读取目录发生变化，保留现场');
      }
      await cwd.delete(recursive: true);
    }
  }

  Future<OmlxReceipt> _inspect(
    Directory app,
    int epoch, {
    String? dmgSha256,
    EngineParameterRecognition? previousRecognition,
  }) async {
    _check(epoch);
    final snapshot = await _inventory(app);
    final identity = await _signature(app);
    _check(epoch);
    return OmlxReceipt(
      releaseLabel: identity.release,
      build: identity.build,
      bundleManifestSha256: snapshot.digest,
      entries: snapshot.entries,
      sizeBytes: snapshot.bytes,
      dmgSha256: dmgSha256,
      parameterRecognition:
          previousRecognition ??
          EngineParameterRecognition.builtIn(
            family: EngineFamily.omlx,
            version: identity.release,
            executablePath: '${app.path}/Contents/MacOS/omlx-cli',
            contentFingerprint: snapshot.digest,
          ),
      runtimeIdentity: const OmlxRuntimeIdentity(
        python: 'unknown',
        architecture: 'arm64',
      ),
    );
  }

  Future<OmlxReceipt> inspectLinked(
    Directory app, {
    OmlxReceipt? previousReceipt,
  }) => _serial((epoch) async {
    try {
      if (previousReceipt == null) {
        return await _readParameters(app.absolute, epoch);
      }
      return await _inspect(
        app.absolute,
        epoch,
        previousRecognition: previousReceipt.parameterRecognition,
      );
    } on OmlxException {
      rethrow;
    } catch (_) {
      throw const OmlxException('oMLX 完整 app 验证失败；原生输出已丢弃');
    }
  });

  /// Unlink/removal rechecks content without launching the foreign application.
  Future<String> linkedDigest(Directory app) => _serial((epoch) async {
    try {
      final result = await _inventory(app);
      _check(epoch);
      return result.digest;
    } catch (_) {
      throw const OmlxException('oMLX 关联 app 内容无法重新确认');
    }
  });

  Future<void> redownload({File? verifiedArtifact}) async {
    assertRemovable();
    if (_redownloading) throw const OmlxException('oMLX 正在重新下载');
    _redownloading = true;
    try {
      if (await _versionDirectory.exists()) {
        final receipt = _state.receipt;
        if (receipt == null) throw const OmlxException('无法确认重新下载目录的归属');
        await _ownedRemovalRange(receipt);
      }
      await redownloadEngine(
        _versionDirectory,
        () => install(verifiedArtifact: verifiedArtifact),
      );
    } catch (_) {
      await refreshInstallation();
      rethrow;
    } finally {
      _redownloading = false;
    }
  }

  Future<void> install({File? verifiedArtifact}) => _serial((epoch) async {
    final cancellation = DecisionCancellation();
    _downloadCancellation = cancellation;
    Directory? work;
    String? ownedDevice;
    bool detached = false;
    bool attachAttempted = false;
    bool published = false;
    _Manifest? publishedManifest;
    final publishedMetadata = <String, String>{};
    if (_state.residualDirectory != null || _state.ownedDevice != null) {
      throw const OmlxException('oMLX 清理残留尚未解决，禁止新安装');
    }
    _set(const OmlxState(status: OmlxInstallationStatus.installing));
    _installProgress(EngineInstallPhase.downloading, 0);
    try {
      // Existence is lexical, including dangling symlinks; never overwrite.
      if (await FileSystemEntity.type(
            _versionDirectory.path,
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        throw const OmlxException('oMLX 目标已存在，请验证或移除后重试');
      }
      if (verifiedArtifact != null) await _verifyArtifact(verifiedArtifact);
      work = await _privateDirectory('.install-');
      final artifact = verifiedArtifact ?? File('${work.path}/official.dmg');
      if (verifiedArtifact == null) {
        if (io case OmlxProgressiveDownload downloader) {
          final clock = Stopwatch()..start();
          await downloader.downloadWithProgress(
            release.url,
            artifact,
            cancellation: cancellation,
            onProgress: (bytes) => _installProgress(
              EngineInstallPhase.downloading,
              bytes,
              bytesPerSecond:
                  bytes *
                  Duration.microsecondsPerSecond /
                  max(1, clock.elapsedMicroseconds),
            ),
          );
        } else {
          await io.download(release.url, artifact);
        }
      }
      _installProgress(EngineInstallPhase.verifying, await artifact.length());
      await _verifyArtifact(
        artifact,
      ); // Even a preverified artifact is rehashed here.
      _check(epoch);
      _installProgress(
        EngineInstallPhase.unpacking,
        installationProgress!.received,
      );
      final mount = await Directory('${work.path}/readonly-mount').create();
      attachAttempted = true;
      final ProcessResult attach;
      try {
        attach = await _run('/usr/bin/hdiutil', [
          'attach',
          '-readonly',
          '-nobrowse',
          '-noautoopen',
          '-plist',
          '-mountpoint',
          mount.path,
          artifact.path,
        ]);
      } on OmlxException {
        // A command that failed cleanly with nothing mounted leaves no
        // ownership to prove, so the work directory can be removed normally.
        // A timeout or any other failure keeps the conservative residue path.
        if (await _isEmptyDirectory(mount)) attachAttempted = false;
        rethrow;
      }
      final attachment = await _plist(attach.stdout.toString());
      final entities = attachment['system-entities'];
      if (entities is! List) throw const OmlxException('oMLX 挂载所有权不明确，保留现场');
      final disks = entities
          .whereType<Map>()
          .map((e) => e['dev-entry'])
          .whereType<String>()
          .toSet();
      final mounted = entities
          .whereType<Map>()
          .where((e) => e['mount-point'] == mount.path)
          .toList();
      if (mounted.length != 1) throw const OmlxException('oMLX 挂载位置不明确，保留现场');
      final info = await _diskInfo(mount.path);
      final stores = info['APFSPhysicalStores'];
      if (info['MountPoint'] != mount.path ||
          info['BusProtocol'] != 'Disk Image' ||
          info['Writable'] != false ||
          stores is! List ||
          stores.length != 1 ||
          stores[0] is! Map) {
        throw const OmlxException('oMLX 只读挂载身份验证失败，保留现场');
      }
      final store = stores[0]['APFSPhysicalStore'];
      if (store is! String || !RegExp(r'^disk[0-9]+s[0-9]+$').hasMatch(store)) {
        throw const OmlxException('oMLX 物理设备身份无效');
      }
      final device = '/dev/${store.replaceFirst(RegExp(r's[0-9]+$'), '')}';
      if (!disks.contains(device)) {
        throw const OmlxException('oMLX 物理设备不属于当前挂载');
      }
      final deviceInfo = await _diskInfo(device);
      if (deviceInfo['DeviceNode'] != device ||
          deviceInfo['WholeDisk'] != true ||
          deviceInfo['BusProtocol'] != 'Disk Image') {
        throw const OmlxException('oMLX 整盘身份验证失败');
      }
      ownedDevice = device;
      _check(epoch);
      final source = Directory('${mount.path}/oMLX.app');
      await _signature(source);
      final sourceInventory = await _inventory(source);
      final staging = await Directory('${work.path}/staging').create();
      final copied = Directory('${staging.path}/oMLX.app');
      await _run('/usr/bin/ditto', [
        '--rsrc',
        '--extattr',
        '--acl',
        source.path,
        copied.path,
      ], timeout: const Duration(seconds: 180));
      if ((await _inventory(copied)).bytes != sourceInventory.bytes) {
        throw const OmlxException('oMLX 启动文件复制未完成');
      }
      // The official bundle ships group-writable CPython entries; only this
      // owned private copy is normalized, never ancestors or user paths.
      // _inspect below re-verifies manifest, signature and ownership on the
      // normalized bytes before any Python launch.
      await _run('/bin/chmod', [
        '-R',
        'go-w',
        copied.path,
      ], timeout: const Duration(seconds: 180));
      await _inspect(copied, epoch, dmgSha256: release.sha256);
      // No publication while an owned device still needs cleanup.
      await _detach(device, mount.path);
      detached = true;
      _check(epoch);
      if (await FileSystemEntity.type(
            _versionDirectory.path,
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        throw const OmlxException('oMLX 发布目标发生变化');
      }
      publishedManifest = await _inventory(copied);
      await staging.rename(_versionDirectory.path);
      published = true;
      final receipt = await _inspect(bundle, epoch, dmgSha256: release.sha256);
      final temporary = File('${_marker.path}.tmp');
      final metadata = jsonEncode({'schema': 1, 'receipt': receipt.toJson()});
      await temporary.writeAsString(metadata, flush: true);
      publishedMetadata[temporary.path] = metadata;
      await temporary.rename(_marker.path);
      publishedMetadata.remove(temporary.path);
      publishedMetadata[_marker.path] = metadata;
      _check(epoch);
      _set(
        OmlxState(status: OmlxInstallationStatus.installed, receipt: receipt),
      );
    } catch (_) {
      _set(
        const OmlxState(
          status: OmlxInstallationStatus.failed,
          error: 'oMLX 安装未完成；没有模型运行能力或 Ready 证明',
        ),
      );
      // Only undo a publication created by this operation with unchanged app bytes.
      if (published && publishedManifest != null) {
        try {
          if (await _versionDirectory.resolveSymbolicLinks() !=
                  _versionDirectory.path ||
              (await _inventory(bundle)).digest != publishedManifest.digest) {
            throw const OmlxException('oMLX 发布后内容变化，保留现场');
          }
          final entries = await _versionDirectory
              .list(followLinks: false)
              .toList();
          final owned = {bundle.path, ...publishedMetadata.keys};
          if (entries.length != owned.length ||
              entries.any((entry) => !owned.contains(entry.path))) {
            throw const OmlxException('oMLX 发布目录含未拥有文件，保留现场');
          }
          for (final entry in publishedMetadata.entries) {
            if (await FileSystemEntity.type(entry.key, followLinks: false) !=
                    FileSystemEntityType.file ||
                await File(entry.key).readAsString() != entry.value) {
              throw const OmlxException('oMLX 发布收据发生变化，保留现场');
            }
          }
          await _versionDirectory.delete(recursive: true);
        } catch (_) {
          _set(
            OmlxState(
              status: OmlxInstallationStatus.failed,
              error: 'oMLX 发布清理未完成',
              residualDirectory: _versionDirectory.path,
            ),
          );
        }
      }
      throw const OmlxException('oMLX 安装验证失败或取消；原生输出已丢弃');
    } finally {
      if (ownedDevice != null && !detached) {
        try {
          await _detach(ownedDevice, '${work!.path}/readonly-mount');
          detached = true;
        } catch (_) {
          _set(
            OmlxState(
              status: OmlxInstallationStatus.failed,
              error: 'oMLX 自有设备清理未完成',
              ownedDevice: ownedDevice,
              residualDirectory: work?.path,
            ),
          );
        }
      }
      // Unknown mount ownership: never detach guesses or delete its mountpoint.
      if (work != null) {
        if ((attachAttempted && ownedDevice == null) ||
            (ownedDevice != null && !detached)) {
          _set(
            OmlxState(
              status: OmlxInstallationStatus.failed,
              error: 'oMLX 挂载残留需人工确认',
              ownedDevice: ownedDevice,
              residualDirectory: work.path,
            ),
          );
        } else {
          try {
            if (await work.resolveSymbolicLinks() != work.path) {
              throw const OmlxException('oMLX 自有目录发生变化');
            }
            await work.delete(recursive: true);
          } catch (_) {
            _inspectionResiduals.add(
              work.path,
            ); // No active/ambiguous mount reaches this branch.
            _set(
              OmlxState(
                status: OmlxInstallationStatus.failed,
                error: 'oMLX 自有目录清理未完成',
                residualDirectory: work.path,
              ),
            );
          }
        }
      }
      _downloadCancellation = null;
      _installProgress(
        _state.status == OmlxInstallationStatus.installed
            ? EngineInstallPhase.complete
            : cancellation.isCancelled
            ? EngineInstallPhase.cancelled
            : EngineInstallPhase.failed,
        installationProgress?.received ?? 0,
        error: _state.error,
      );
    }
  });
  Future<void> _verifyArtifact(File artifact) async {
    if (await artifact.length() != release.sizeBytes ||
        (await sha256.bind(artifact.openRead()).first).toString() !=
            release.sha256) {
      throw const OmlxException('oMLX 官方 DMG 摘要或大小不符');
    }
  }

  Future<Map<String, Object?>> _diskInfo(String device) async {
    final result = await _run('/usr/sbin/diskutil', ['info', '-plist', device]);
    return _plist(result.stdout.toString());
  }

  Future<void> _detach(String device, String mountPath) async {
    final mounted = await _diskInfo(mountPath);
    final stores = mounted['APFSPhysicalStores'];
    if (mounted['MountPoint'] != mountPath ||
        mounted['BusProtocol'] != 'Disk Image' ||
        mounted['Writable'] != false ||
        stores is! List ||
        stores.length != 1 ||
        stores[0] is! Map ||
        stores[0]['APFSPhysicalStore'] is! String ||
        !RegExp(r'^disk[0-9]+s[0-9]+$')
            .hasMatch(stores[0]['APFSPhysicalStore'] as String) ||
        '/dev/${(stores[0]['APFSPhysicalStore'] as String).replaceFirst(RegExp(r's[0-9]+$'), '')}' !=
            device) {
      throw const OmlxException('oMLX 自有挂载与整盘关联已变化，拒绝卸载');
    }
    final info = await _diskInfo(device);
    if (info['DeviceNode'] != device ||
        info['WholeDisk'] != true ||
        info['BusProtocol'] != 'Disk Image') {
      throw const OmlxException('oMLX 待卸载自有整盘身份发生变化');
    }
    await _run('/usr/bin/hdiutil', [
      'detach',
      device,
    ], timeout: const Duration(seconds: 60));
  }

  Future<void> refreshInstallation() => _serial((epoch) async {
    // A metadata refresh must not erase unresolved device/directory ownership.
    if (_state.residualDirectory != null || _state.ownedDevice != null) return;
    if (await FileSystemEntity.type(
          _versionDirectory.path,
          followLinks: false,
        ) ==
        FileSystemEntityType.notFound) {
      _set(const OmlxState(status: OmlxInstallationStatus.notInstalled));
      return;
    }
    try {
      final marker = jsonDecode(await _marker.readAsString());
      if (marker is! Map || marker['schema'] != 1) {
        throw const OmlxException('oMLX 收据无效');
      }
      final expected = OmlxReceipt.fromJson(marker['receipt']);
      if (!await File('${bundle.path}/Contents/MacOS/omlx-cli').exists()) {
        throw const OmlxException('oMLX 启动文件缺失');
      }
      final actual = expected;
      _set(
        OmlxState(status: OmlxInstallationStatus.installed, receipt: actual),
      );
    } catch (_) {
      _set(
        const OmlxState(
          status: OmlxInstallationStatus.failed,
          error: 'oMLX 安装未通过重新验证；保留原有内容',
        ),
      );
    }
  });
  Future<void> _ownedRemovalRange(
    OmlxReceipt expected, {
    Directory? versionDirectory,
  }) async {
    final directory = versionDirectory ?? _versionDirectory;
    final ownedBundle = Directory('${directory.path}/oMLX.app');
    final marker = File('${directory.path}/installation.json');
    final finderMetadata = File('${directory.path}/.DS_Store');
    try {
      if (await directory.parent.resolveSymbolicLinks() !=
              await installationDirectory.resolveSymbolicLinks() ||
          await directory.resolveSymbolicLinks() != directory.path) {
        throw const OmlxException('oMLX 受管目录身份发生变化');
      }
      final entries = await directory.list(followLinks: false).toList();
      if ((entries.length != 2 && entries.length != 3) ||
          entries.any(
            (e) =>
                e.path != ownedBundle.path &&
                e.path != marker.path &&
                e.path != finderMetadata.path,
          ) ||
          (entries.length == 3 &&
              (await FileSystemEntity.type(
                        finderMetadata.path,
                        followLinks: false,
                      ) !=
                      FileSystemEntityType.file ||
                  await finderMetadata.length() > 65536)) ||
          await FileSystemEntity.type(marker.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await marker.length() > 65536) {
        throw const OmlxException('oMLX 删除范围含未拥有文件或收据链接');
      }
      final value = jsonDecode(await marker.readAsString());
      if (value is! Map ||
          value.length != 2 ||
          value['schema'] != 1 ||
          value['receipt'] is! Map ||
          (value['receipt'] as Map).length != expected.toJson().length ||
          jsonEncode(OmlxReceipt.fromJson(value['receipt']).toJson()) !=
              jsonEncode(expected.toJson())) {
        throw const OmlxException('oMLX 删除收据发生变化');
      }
    } on OmlxException {
      rethrow;
    } catch (_) {
      throw const OmlxException('oMLX 删除范围无法安全确认');
    }
  }

  bool get hasLiveInstances =>
      _configuredStarts.isNotEmpty ||
      _runtimeStarts.isNotEmpty ||
      _startingPool != null ||
      _pool?.dead == false ||
      _configured.values.any((engine) => engine.hasLiveInstances) ||
      runtimeInstances.any(
        (run) =>
            run.hasLiveProcess || run.status == RuntimeInstanceStatus.starting,
      );

  void assertRemovable() {
    if (hasLiveInstances) {
      throw const OmlxException('请先停止该引擎的模型实例');
    }
  }

  Future<OmlxRemovalPlan> prepareRemoval() => _serial((epoch) async {
    assertRemovable();
    if (_state.status != OmlxInstallationStatus.installed ||
        _state.receipt == null ||
        _state.residualDirectory != null ||
        _state.ownedDevice != null) {
      throw const OmlxException('oMLX 未通过验证或存在清理残留');
    }
    await _ownedRemovalRange(_state.receipt!);
    final current = await _inventory(bundle);
    _check(epoch);
    return OmlxRemovalPlan._(
      this,
      _state.receipt!,
      bundle.path,
      current.digest,
    );
  });
  Future<void> removeInstallation(
    OmlxRemovalPlan plan, {
    required bool confirmed,
  }) => _serial((epoch) async {
    if (!confirmed) return;
    assertRemovable();
    if (!identical(plan._owner, this) ||
        plan.bundlePath != bundle.path ||
        _state.receipt?.bundleManifestSha256 !=
            plan.receipt.bundleManifestSha256 ||
        _state.residualDirectory != null ||
        _state.ownedDevice != null ||
        (await _inventory(bundle)).digest != plan._snapshot) {
      throw const OmlxException('oMLX 删除计划已失效或不属于当前安装');
    }
    await _ownedRemovalRange(plan.receipt);
    _check(epoch);
    final canonical = await _versionDirectory.resolveSymbolicLinks();
    if (canonical != _versionDirectory.path) {
      throw const OmlxException('oMLX 删除目录发生变化');
    }
    await _versionDirectory.delete(recursive: true);
    _set(const OmlxState(status: OmlxInstallationStatus.notInstalled));
  });

  /// Removes a previously planned managed version only after a different
  /// version has been installed and its release selection has been committed.
  Future<void> removeSupersededInstallation(
    OmlxRemovalPlan plan, {
    Set<String> protectedPaths = const {},
  }) => _serial((epoch) async {
    assertRemovable();
    final oldBundle = Directory(plan.bundlePath);
    final oldDirectory = oldBundle.parent;
    if (!identical(plan._owner, this) ||
        oldBundle.path != '${oldDirectory.path}/oMLX.app' ||
        oldDirectory.path == _versionDirectory.path ||
        _state.status != OmlxInstallationStatus.installed ||
        _state.receipt == null ||
        _state.residualDirectory != null ||
        _state.ownedDevice != null) {
      throw const OmlxException('oMLX 新旧安装状态无法确认，保留旧版本');
    }
    await _ownedRemovalRange(_state.receipt!);
    await _ownedRemovalRange(plan.receipt, versionDirectory: oldDirectory);
    if ((await _inventory(oldBundle)).digest != plan._snapshot) {
      throw const OmlxException('oMLX 旧安装已变化，保留旧版本');
    }
    for (final path in protectedPaths) {
      var canonical = path;
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        try {
          canonical = await Directory(path).resolveSymbolicLinks();
        } catch (_) {
          throw const OmlxException('oMLX 关联目录无法核验，保留旧版本');
        }
      }
      if (canonical == oldDirectory.path ||
          canonical.startsWith('${oldDirectory.path}/') ||
          canonical == '/' ||
          oldDirectory.path.startsWith(
            '${canonical.replaceFirst(RegExp(r'/$'), '')}/',
          )) {
        throw const OmlxException('oMLX 旧版本仍被关联，保留旧版本');
      }
    }
    final openFiles = await io.run('/usr/sbin/lsof', [
      '-n',
      '-P',
      '-F',
      'p',
      '+D',
      oldDirectory.path,
    ], timeout: const Duration(seconds: 60));
    if (openFiles.exitCode != 1 ||
        openFiles.stdout.toString().trim().isNotEmpty ||
        openFiles.stderr.toString().trim().isNotEmpty) {
      throw const OmlxException('oMLX 旧版本仍被使用或无法确认，保留旧版本');
    }
    _check(epoch);
    assertRemovable();
    await _ownedRemovalRange(plan.receipt, versionDirectory: oldDirectory);
    if ((await _inventory(oldBundle)).digest != plan._snapshot) {
      throw const OmlxException('oMLX 旧安装已变化，保留旧版本');
    }
    await oldDirectory.delete(recursive: true);
  });
  Future<void> _retryResidualCleanup() async {
    final originallyInspected = Set<String>.of(_inspectionResiduals);
    for (final path in originallyInspected) {
      try {
        final directory = Directory(path);
        final parent = await directory.parent.resolveSymbolicLinks();
        if (parent != await installationDirectory.resolveSymbolicLinks()) {
          throw const OmlxException('oMLX 清理父目录变化');
        }
        await _ancestors(parent, await _uid(), sticky: true);
        if (await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          if (await directory.resolveSymbolicLinks() != path) {
            throw const OmlxException('oMLX 清理目录变为链接');
          }
          await _safeDirectory(path, await _uid(), private: true);
          await directory.delete(recursive: true);
        }
        _inspectionResiduals.remove(path);
      } catch (_) {
        throw const OmlxException('oMLX 私有检查残留无法安全清理');
      }
    }
    var clearedDevice = false;
    var remaining = _state.residualDirectory;
    if (originallyInspected.contains(remaining)) remaining = null;
    if (_state.ownedDevice != null && remaining != null) {
      try {
        final work = Directory(remaining);
        if (await work.resolveSymbolicLinks() != work.path ||
            await work.parent.resolveSymbolicLinks() !=
                await installationDirectory.resolveSymbolicLinks()) {
          throw const OmlxException('oMLX 自有挂载目录变化');
        }
        await _safeDirectory(work.path, await _uid(), private: true);
        await _detach(_state.ownedDevice!, '${work.path}/readonly-mount');
        // Record successful detach before a directory-cleanup failure.
        _set(
          OmlxState(
            status: OmlxInstallationStatus.failed,
            error: 'oMLX 自有目录待清理',
            residualDirectory: remaining,
          ),
        );
        _inspectionResiduals.add(work.path);
        await work.delete(recursive: true);
        _inspectionResiduals.remove(work.path);
        remaining = null;
        clearedDevice = true;
      } catch (_) {
        throw const OmlxException('oMLX 自有挂载残留无法安全清理');
      }
    }
    if (remaining != null || _state.ownedDevice != null) {
      throw const OmlxException('oMLX 挂载所有权不明确或目录清理未完成；保留现场');
    }
    if (originallyInspected.isNotEmpty || clearedDevice) {
      _set(
        const OmlxState(
          status: OmlxInstallationStatus.failed,
          error: 'oMLX 残留已清理；安装需重新验证',
        ),
      );
    }
  }

  // ---------------------------------------------------------------------
  // Owned oMLX model pool (docs/spec.md A04/A05/A07).
  //
  // Installed ≠ Started ≠ Ready. One owned front-end serve process per pool
  // generation; enablement is pin-only settings + fallback-false readback +
  // physical load + physical-row reconciliation. Inference only follows explicit requests. The
  // request fence rejects unknown/cold/disabled/drifted selections without
  // hidden retries or background loads.
  // ---------------------------------------------------------------------

  Future<T> _poolSerial<T>(Future<T> Function() work) {
    final result = _poolQueue.then((_) => work());
    _poolQueue = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  @override
  List<RuntimeInstance> get runtimeInstances => List.unmodifiable([
    ..._runs.map((run) => run.snapshot()),
    for (final child in _configured.values) ...child.runtimeInstances,
  ]);

  OmlxEngine? _configuredOwner(String id) => _configured.values
      .where((child) => child.runtimeInstances.any((run) => run.id == id))
      .singleOrNull;

  @override
  Future<RuntimeTelemetry> readTelemetry(
    String instanceId, {
    required DecisionCancellation cancellation,
  }) async {
    final owner = _configuredOwner(instanceId);
    if (owner != null) {
      return owner.readTelemetry(instanceId, cancellation: cancellation);
    }
    final run = _admitRun(instanceId);
    final uri = run.pool
        .uri('/admin/api/stats')
        .replace(queryParameters: {'model': run.modelId, 'scope': 'session'});
    final raw = await readMonitorHttp(
      uri,
      cancellation: cancellation,
      headers: {'cookie': 'omlx_admin_session=${run.pool.cookie}'},
    );
    if (cancellation.isCancelled || !identical(_admitRun(instanceId), run)) {
      throw StateError('实例已变化');
    }
    return RuntimeTelemetry.omlx(
      jsonDecode(raw),
      run.modelId,
      modelScoped: true,
    );
  }

  EngineLaunchCommand? actualCommandFor(String id) {
    final owner = _configuredOwner(id);
    if (owner != null) return owner.actualCommandFor(id);
    return _runs.where((run) => run.id == id).firstOrNull?.pool.command;
  }

  String? actualVersionFor(String id) {
    final owner = _configured.values
        .where((child) => child.runtimeInstances.any((run) => run.id == id))
        .firstOrNull;
    return (owner ?? this)._state.receipt?.parameterRecognition?.version;
  }

  EngineLaunchCommand previewLaunch(
    EngineLaunchConfiguration configuration, {
    Directory? sourceBundle,
    EngineParameterRecognition? recognition,
  }) => _composePoolCommand(
    configuration,
    sourceBundle ?? bundle,
    '<仅包含所选模型的运行目录>',
    '<启动时分配的私有数据目录>',
    '<启动时分配的端口>',
    recognition: recognition,
    provisional: true,
  );

  EngineLaunchCommand _composePoolCommand(
    EngineLaunchConfiguration configuration,
    Directory app,
    String modelRoot,
    String basePath,
    String port, {
    EngineParameterRecognition? recognition,
    bool provisional = false,
  }) {
    final parameters = configuration.command(
      executable: '${app.path}/Contents/MacOS/omlx-cli',
      modelPath: '',
      recognition: recognition,
    );
    return EngineLaunchCommand(
      executable: '${app.path}/Contents/MacOS/omlx-cli',
      provisional: provisional,
      arguments: [
        'serve',
        '--model-dir',
        modelRoot,
        '--host',
        '127.0.0.1',
        '--port',
        port,
        '--base-path',
        basePath,
        '--no-hf-cache',
        ...parameters.arguments,
      ],
      overriddenForm: parameters.overriddenForm,
      notices: parameters.notices,
    );
  }

  Future<RuntimeInstance> startWithConfiguration(
    String artifactId,
    EngineLaunchConfiguration configuration, {
    required String launchInstanceId,
    required int launchRevision,
    Directory? sourceBundle,
    OmlxReceipt? sourceReceipt,
    DecisionCancellation? cancellation,
    bool temporaryTest = false,
  }) {
    if (_closed ||
        _held ||
        _redownloading ||
        _admissionHolds != 0 ||
        _startHolds != 0) {
      return Future.error(const OmlxException('oMLX 启动准入已关闭'));
    }
    final pending = _configuredStarts[launchInstanceId];
    if (pending != null) return pending;
    final operation = _startConfigured(
      artifactId,
      configuration,
      launchInstanceId,
      launchRevision,
      sourceBundle ?? bundle,
      sourceReceipt ?? _state.receipt,
      cancellation,
      temporaryTest,
    );
    _configuredStarts[launchInstanceId] = operation;
    unawaited(
      operation.then<void>(
        (_) {
          _configuredStarts.remove(launchInstanceId);
        },
        onError: (Object _) {
          _configuredStarts.remove(launchInstanceId);
        },
      ),
    );
    return operation;
  }

  Future<RuntimeInstance> _startConfigured(
    String artifactId,
    EngineLaunchConfiguration configuration,
    String launchInstanceId,
    int launchRevision,
    Directory sourceBundle,
    OmlxReceipt? receipt,
    DecisionCancellation? cancellation,
    bool temporaryTest,
  ) async {
    if (configuration.family != EngineFamily.omlx || receipt == null) {
      throw const OmlxException('oMLX 参数或安装收据不可用');
    }
    configuration.validateArgumentText();
    final previous = _configured[launchInstanceId];
    if (previous != null) {
      final ready = previous.runtimeInstances.where(
        (run) =>
            run.status == RuntimeInstanceStatus.ready && run.hasLiveProcess,
      );
      if (ready.length == 1) return ready.single;
      if (previous.runtimeInstances.any((run) => run.hasLiveProcess)) {
        throw const OmlxException('oMLX 实例仍有未释放的运行资源');
      }
      await previous.shutdown();
      await _configuredSubscriptions.remove(launchInstanceId)?.cancel();
      previous.close();
      _configured.remove(launchInstanceId);
    }
    final library = _library;
    if (library == null) throw const OmlxException('oMLX 没有已关联模型库');
    final artifact = library.state.artifacts
        .where((asset) => asset.id == artifactId)
        .singleOrNull;
    if (artifact == null) throw const OmlxException('oMLX 模型引用缺失');
    final directory = await _modelDirectory(artifact);
    if (_closed ||
        _held ||
        _startHolds != 0 ||
        cancellation?.isCancelled == true) {
      throw const OmlxException('oMLX 启动已取消');
    }
    final child =
        OmlxEngine(
            installationDirectory: installationDirectory,
            release: release,
            io: io,
            library: library,
            poolIo: _poolIo,
            useRegistry: _useRegistry,
            poolLoadTimeout: _poolLoadTimeout,
            poolStopTimeout: _poolStopTimeout,
            engineLogs: engineLogs,
          )
          .._selectedBundle = sourceBundle
          .._selectedConfiguration = configuration
          .._selectedModelDirectory = directory
          .._launchInstanceId = launchInstanceId
          .._launchRevision = launchRevision
          .._temporaryTest = temporaryTest
          .._runtimePrefix = '$launchInstanceId-${++_configuredGeneration}';
    _configured[launchInstanceId] = child;
    _configuredSubscriptions[launchInstanceId] = child.changes.listen(
      (_) => _set(_state),
    );
    final removeCancellation = cancellation?.listen(child.beginShutdown);
    try {
      child._set(
        OmlxState(status: OmlxInstallationStatus.installed, receipt: receipt),
      );
      if (_closed || cancellation?.isCancelled == true) {
        throw const OmlxException('oMLX 启动已取消');
      }
      return await child.startRuntime(artifactId);
    } catch (error) {
      try {
        await child.shutdown();
      } catch (cleanup) {
        throw OmlxException('$error；运行资源收尾失败：$cleanup');
      }
      // A child that never ran has nothing left to show or to clean up.
      if (!child.hasLiveInstances) {
        await _disposeConfigured(launchInstanceId, child);
      }
      rethrow;
    } finally {
      removeCancellation?.call();
    }
  }

  @override
  void Function() holdStartAdmission() {
    _startHolds++;
    var released = false;
    return () {
      if (!released) {
        released = true;
        _startHolds--;
      }
    };
  }

  @override
  Future<RuntimeInstance> startRuntime(String artifactId) {
    if (_closed ||
        _held ||
        _redownloading ||
        _admissionHolds != 0 ||
        _startHolds != 0) {
      return Future.error(const OmlxException('oMLX 安装管理正在退出或回收'));
    }
    final epoch = _epoch;
    final operation = _poolSerial(() => _startRuntime(artifactId, epoch));
    _runtimeStarts.add(operation);
    unawaited(
      operation.then<void>(
        (_) => _runtimeStarts.remove(operation),
        onError: (Object _) => _runtimeStarts.remove(operation),
      ),
    );
    return operation;
  }

  Future<RuntimeInstance> _startRuntime(String artifactId, int epoch) async {
    _checkRuntimeStart(epoch);
    if (_state.status != OmlxInstallationStatus.installed ||
        _state.receipt == null) {
      throw const OmlxException('oMLX 尚未通过安装核验，模型池不可用');
    }
    final library = _library;
    if (library == null) {
      throw const OmlxException('oMLX 模型池需要已扫描的模型库');
    }
    final artifact = library.state.artifacts
        .where((asset) => asset.id == artifactId)
        .singleOrNull;
    if (artifact == null) throw const OmlxException('oMLX 模型引用缺失');
    if (artifact.format != 'Safetensors') {
      throw const OmlxException('oMLX 需要 Safetensors 模型');
    }
    final directory = await _modelDirectory(artifact);
    _checkRuntimeStart(epoch);
    final modelId = _baseName(directory);
    for (final run in _runs.toList()) {
      if (run.artifactId != artifactId) continue;
      if (run.status == RuntimeInstanceStatus.ready) {
        return run.snapshot();
      }
      if (run.status == RuntimeInstanceStatus.stopped ||
          (run.status == RuntimeInstanceStatus.failed && !run.hasLiveProcess)) {
        // A terminal run without a live process is replaced, keeping one
        // visible run per enabled artifact.
        _runs.remove(run);
        continue;
      }
      throw const OmlxException('oMLX 实例正在停止或回收，请稍后重试');
    }
    final pool = await _ensurePool();
    _checkRuntimeStart(epoch);
    final run = _OmlxRun(
      id: '${_runtimePrefix ?? 'omlx'}-${++_runtimeIds}',
      launchInstanceId: _launchInstanceId,
      launchRevision: _launchRevision,
      temporaryTest: _temporaryTest,
      artifactId: artifactId,
      modelId: modelId,
      directory: directory,
      filePaths: artifact.files.map((file) => file.path).toSet(),
      pool: pool,
    );
    _runs.add(run);
    await _syncUseRegistration();
    var loaded = false;
    try {
      await _pin(pool, modelId, true);
      _checkRuntimeStart(epoch);
      await _load(pool, modelId);
      loaded = true;
      await _checkPhysicalRow(pool, run);
      _checkRuntimeStart(epoch);
      run.status = RuntimeInstanceStatus.ready;
      run.acceptingRequests = true;
      await _syncUseRegistration();
      return run.snapshot();
    } catch (error) {
      Object? cleanupFailure;
      if (loaded) {
        try {
          await _unload(pool, modelId);
        } catch (cleanup) {
          cleanupFailure = cleanup;
        }
      }
      run.status = RuntimeInstanceStatus.failed;
      run.acceptingRequests = false;
      run.hasLiveProcess = cleanupFailure != null || (_closed && !pool.dead);
      run.error = pool.redact(
        '$error${cleanupFailure == null ? '' : '；卸载失败：$cleanupFailure'}',
      );
      await _syncUseRegistration();
      throw OmlxException(run.error!);
    }
  }

  void _checkRuntimeStart(int epoch) {
    _check(epoch);
    if (_held || _startHolds != 0) {
      throw const OmlxException('oMLX 启动已取消');
    }
  }

  Future<String> _modelDirectory(LibraryArtifact artifact) async {
    if (artifact.files.isEmpty) {
      throw const OmlxException('oMLX 资产没有可核验文件');
    }
    final directories = <String>{};
    for (final file in artifact.files) {
      final resolved = await File(file.path).resolveSymbolicLinks();
      directories.add(_dirName(resolved));
    }
    if (directories.length != 1) {
      throw const OmlxException('oMLX 资产文件组不符合单目录冻结形态');
    }
    return directories.single;
  }

  Future<_OmlxPool> _ensurePool() async {
    final existing = _pool;
    if (existing != null && !existing.dead) return existing;
    if (existing != null) {
      existing.child.kill(ProcessSignal.sigkill);
      existing.client.close(force: true);
      await _retirePoolBase(existing);
      _pool = null;
    }
    final pool = await _spawnPool();
    _pool = pool;
    return pool;
  }

  Future<_OmlxPool> _spawnPool() async {
    final rootPath = _library?.state.rootPath;
    if (rootPath == null) {
      throw const OmlxException('oMLX 模型库尚未扫描');
    }
    var modelRoot = await Directory(rootPath).resolveSymbolicLinks();
    final generation = ++_poolGeneration;

    final base = await _privateDirectory('.pool-');
    if (_selectedModelDirectory != null) {
      final root = await Directory('${base.path}/models').create();
      await Link('${root.path}/${_baseName(_selectedModelDirectory!)}')
          .create(_selectedModelDirectory!);
      modelRoot = root.path;
    }
    OmlxPoolChild? child;
    _OmlxPool? spawned;
    PortReservation? portReservation;
    try {
      // Check bundle ownership before reserving the port so multi-second stat
      // sweeps never widen the port-reservation TOCTOU window.
      await _bundleOwnership(bundle);
      final apiKey = _poolSecret('k');
      final signingSecret = _poolSecret('s');
      for (var portAttempt = 0; portAttempt < 3; portAttempt++) {
        final stderrTail = StringBuffer();
        try {
          portReservation = await EphemeralPortAllocator.instance.reserve();
          final port = portReservation.port;
          final settings = <String, Object?>{
            'version': '1.0',
            'server': {
              'host': '127.0.0.1',
              'port': port,
              // Real default 'chunk' emits keepalive frames whose model is the
              // literal string 'keepalive', breaking decoder binding (#23).
              'sse_keepalive_mode': 'off',
            },
            'model': {
              'model_dirs': [modelRoot],
              'model_fallback': false,
            },
            'auth': {
              'api_key': apiKey,
              'secret_key': signingSecret,
              'skip_api_key_verification': false,
              'allow_unauthenticated_inference': false,
              'sub_keys': <Object?>[],
            },
          };
          final settingsFile = File('${base.path}/settings.json');
          await settingsFile.writeAsString(jsonEncode(settings));
          await _run('/bin/chmod', [
            '600',
            settingsFile.path,
          ], timeout: const Duration(seconds: 10));

          final command = _composePoolCommand(
            _selectedConfiguration ??
                EngineLaunchConfiguration(family: EngineFamily.omlx),
            bundle,
            modelRoot,
            base.path,
            '$port',
            recognition: _state.receipt?.parameterRecognition,
          );
          child = await _poolIo.start(
            command.executable,
            command.arguments,
            workingDirectory: base.path,
            environment: {
              'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
              'HOME': base.path,
              'LC_ALL': 'C',
            },
          );
          final pool = _OmlxPool(
            generation: generation,
            command: command,
            child: child,
            base: base,
            port: port,
            apiKey: apiKey,
            signingSecret: signingSecret,
            client: HttpClient()
              ..connectionTimeout = const Duration(seconds: 15),
          );
          spawned = pool;
          // Bind redaction to this pool's credentials before consuming any output.
          unawaited(
            child.exitCode.then(
              (code) => _onPoolExit(pool, code),
              onError: (Object _) {},
            ),
          );
          for (final output in [
            (child.stdout, 'stdout'),
            (child.stderr, 'stderr'),
          ]) {
            engineLogs.capture(
              output.$1,
              engine: 'oMLX · ${release.tag}',
              instance: _launchInstanceId ?? 'oMLX 服务 $generation',
              channel: output.$2,
              onBytes: output.$2 != 'stderr'
                  ? null
                  : (bytes) {
                      stderrTail.write(
                        utf8.decode(bytes, allowMalformed: true),
                      );
                      if (stderrTail.length > 4096) {
                        final text = stderrTail.toString();
                        stderrTail
                          ..clear()
                          ..write(text.substring(text.length - 4096));
                      }
                    },
              redact: (line) =>
                  sealDebugJson({
                        'credentials': [
                          {'api_key': pool.apiKey},
                          {'api_key': pool.signingSecret},
                          {'cookie': pool.cookie},
                        ],
                        'message': line,
                      })['message']
                      as String,
            );
          }
          _startingPool = pool;
          await _awaitHealth(pool);
          portReservation.release();
          portReservation = null;
          pool.cookie = await _login(pool);
          await _enforceFallback(pool);
          await _reconcileStale(pool);
          _startingPool = null;
          return pool;
        } catch (error) {
          portReservation?.release();
          portReservation = null;
          if (spawned?.dead == true && stderrTail.isEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
          }
          final logText = '$error\n$stderrTail'.toLowerCase();
          final isAddrInUse =
              logText.contains('address already in use') ||
              logText.contains('eaddrinuse');
          if (portAttempt < 2 &&
              !_closed &&
              !_held &&
              (spawned?.dead ?? false) &&
              isAddrInUse) {
            _startingPool = null;
            spawned?.client.close(force: true);
            spawned = null;
            child?.kill(ProcessSignal.sigkill);
            if (child != null) {
              try {
                await child.exitCode.timeout(_poolStopTimeout);
              } catch (_) {}
            }
            child = null;
            continue;
          }
          rethrow;
        }
      }
      throw const OmlxException('oMLX 服务端口分配失败');
    } catch (_) {
      portReservation?.release();
      _startingPool = null;
      spawned?.client.close(force: true);
      child?.kill(ProcessSignal.sigkill);
      if (child != null) {
        try {
          await child.exitCode.timeout(_poolStopTimeout);
        } catch (_) {
          // The base below is still removed; the original failure is reported.
        }
      }
      try {
        await base.delete(recursive: true);
      } catch (_) {
        // An owned residual base is safe; the next spawn uses a fresh one.
      }
      rethrow;
    }
  }

  static String _poolSecret(String prefix) {
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256));
    return '$prefix-${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
  }

  Future<void> _onPoolExit(_OmlxPool pool, int code) async {
    if (pool.retired || pool.dead) return;
    pool.dead = true;
    await _poolSerial(() async {
      if (pool.retired ||
          (!identical(_pool, pool) && !identical(_startingPool, pool))) {
        return;
      }
      for (final run in _runs) {
        if (!identical(run.pool, pool) ||
            (run.status != RuntimeInstanceStatus.ready &&
                run.status != RuntimeInstanceStatus.starting)) {
          continue;
        }
        run.status = RuntimeInstanceStatus.failed;
        run.acceptingRequests = false;
        run.hasLiveProcess = false;
        run.error = 'oMLX 服务进程意外退出';
        for (final op in run.inFlight.toList()) {
          op.cancel(
            const OmlxRequestException(
              OmlxRequestKind.serviceFailed,
              'oMLX 服务进程意外退出',
            ),
          );
        }
      }
      await _syncUseRegistration();
    });
  }

  Future<void> _awaitHealth(_OmlxPool pool) async {
    final deadline = DateTime.now().add(_poolLoadTimeout);
    while (true) {
      if (_closed || _held) throw const OmlxException('oMLX 启动已取消');
      if (pool.dead) {
        throw const OmlxException('oMLX 服务进程在启动期退出');
      }
      try {
        final request = await pool.client.getUrl(pool.uri('/health'));
        final response = await request.close().timeout(
          const Duration(seconds: 2),
        );
        await response.drain<void>();
        if (response.statusCode == 200) return;
      } catch (_) {
        // Not up yet; keep polling until the deadline.
      }
      if (DateTime.now().isAfter(deadline)) {
        throw const OmlxException('oMLX 服务健康检查超时');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<String> _login(_OmlxPool pool) async {
    final request = await pool.client.postUrl(pool.uri('/admin/api/login'));
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'api_key': pool.apiKey, 'remember': false}));
    final response = await request.close().timeout(_poolLoadTimeout);
    final body = await utf8.decoder.bind(response).join();
    if (response.statusCode != 200) {
      throw OmlxException('oMLX 管理会话登录失败：${pool.redact(body)}');
    }
    for (final header in response.headers['set-cookie'] ?? const <String>[]) {
      final match = RegExp(r'omlx_admin_session=([^;\s]+)').firstMatch(header);
      if (match != null) return match.group(1)!;
    }
    throw const OmlxException('oMLX 管理会话缺少登录凭据');
  }

  Future<Map<String, Object?>> _admin(
    _OmlxPool pool,
    String method,
    String path,
    Map<String, Object?>? body,
  ) async {
    final request = await pool.client.openUrl(method, pool.uri(path));
    request.headers.contentType = ContentType.json;
    request.headers.set('cookie', 'omlx_admin_session=${pool.cookie}');
    if (body != null) request.write(jsonEncode(body));
    final response = await request.close().timeout(_poolLoadTimeout);
    final text = await utf8.decoder.bind(response).join();
    if (response.statusCode != 200) {
      throw OmlxException('oMLX 管理请求失败：${pool.redact(text)}');
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const OmlxException('oMLX 管理响应无法投影');
    }
    return Map<String, Object?>.from(decoded);
  }

  Future<String> _bearer(
    _OmlxPool pool,
    String method,
    String path,
    Map<String, Object?>? body, {
    Duration? timeout,
    Set<HttpClientRequest>? track,
  }) async {
    final request = await pool.client.openUrl(method, pool.uri(path));
    // A tracked request can be aborted on its own (shutdown / recycle) without
    // closing the shared client that the unload of other models still needs.
    track?.add(request);
    try {
      if (track != null && (_closed || _held)) request.abort();
      request.headers.set('authorization', 'Bearer ${pool.apiKey}');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close().timeout(
        timeout ?? _poolLoadTimeout,
      );
      final text = await utf8.decoder.bind(response).join();
      if (response.statusCode != 200) {
        throw OmlxException('oMLX 服务请求失败：${pool.redact(text)}');
      }
      return text;
    } finally {
      track?.remove(request);
    }
  }

  Future<void> _pin(_OmlxPool pool, String modelId, bool pinned) async {
    final response = await _admin(
      pool,
      'PUT',
      '/admin/api/models/$modelId/settings',
      {'is_pinned': pinned},
    );
    final settings = response['settings'];
    if (settings is! Map || settings['is_pinned'] != pinned) {
      throw const OmlxException('oMLX 模型 pin 设置读回失败');
    }
  }

  Future<void> _enforceFallback(_OmlxPool pool) async {
    final response = await _admin(pool, 'POST', '/admin/api/global-settings', {
      'model_fallback': false,
    });
    // Real packaged 0.7.0 acknowledges with {success, runtime_applied} and
    // does not echo the settings (issue #22); a settings echo is absent.
    final applied = response['runtime_applied'];
    if (response['success'] != true ||
        applied is! List ||
        !applied.contains('model_fallback')) {
      throw const OmlxException('oMLX model_fallback 设置未被接受');
    }
    // Read back via GET. The raw body carries live credentials, so only the
    // nested flag is projected in memory; the body never reaches exceptions,
    // logs, snapshots, or evidence.
    final readback = await _admin(
      pool,
      'GET',
      '/admin/api/global-settings',
      null,
    );
    final model = readback['model'];
    if (model is! Map || model['model_fallback'] != false) {
      throw const OmlxException('oMLX model_fallback 读回失败');
    }
  }

  /// A resurrected pin or load from a previous service state is unwound
  /// before any enablement work of this generation.
  Future<void> _reconcileStale(_OmlxPool pool) async {
    final text = await _bearer(pool, 'GET', '/v1/models/status', null);
    final decoded = jsonDecode(text);
    if (decoded is! Map || decoded['models'] is! List) {
      throw const OmlxException('oMLX 状态响应无法投影');
    }
    for (final row in decoded['models'] as List) {
      if (row is! Map || row['source_model_id'] != null) continue;
      final id = row['id'];
      if (id is! String) continue;
      if (row['pinned'] == true) await _pin(pool, id, false);
      if (row['loaded'] == true) await _unload(pool, id);
    }
  }

  Future<void> _load(_OmlxPool pool, String modelId) async {
    try {
      await _bearer(
        pool,
        'POST',
        '/v1/models/$modelId/load',
        const {},
        track: pool.loadRequests,
      );
    } on OmlxException catch (error) {
      throw OmlxException('oMLX 模型物理装载失败：${pool.redact(error.message)}');
    }
  }

  Future<void> _unload(_OmlxPool pool, String modelId) async {
    try {
      await _bearer(pool, 'POST', '/v1/models/$modelId/unload', const {});
    } on OmlxException catch (error) {
      // An unload rejected because the row is already unloaded still
      // satisfies the exact lifecycle; anything else keeps evidence.
      final row = await _physicalRow(pool, modelId);
      if (row['loaded'] != false) {
        throw OmlxException('oMLX 模型卸载失败：${pool.redact(error.message)}');
      }
    }
  }

  Future<Map<String, Object?>> _physicalRow(
    _OmlxPool pool,
    String modelId,
  ) async {
    final text = await _bearer(pool, 'GET', '/v1/models/status', null);
    final decoded = jsonDecode(text);
    if (decoded is! Map || decoded['models'] is! List) {
      throw const OmlxException('oMLX 状态响应无法投影');
    }
    for (final row in decoded['models'] as List) {
      if (row is Map &&
          row['id'] == modelId &&
          row['source_model_id'] == null) {
        return Map<String, Object?>.from(row);
      }
    }
    throw const OmlxException('oMLX 状态缺少所选模型的物理行');
  }

  Future<void> _checkPhysicalRow(_OmlxPool pool, _OmlxRun run) async {
    final row = await _physicalRow(pool, run.modelId);
    final path = row['model_path'];
    String? canonical;
    if (path is String) {
      try {
        canonical = await File(path).resolveSymbolicLinks();
      } catch (_) {
        canonical = null;
      }
    }
    if (row['loaded'] != true ||
        row['is_loading'] != false ||
        row['pinned'] != true ||
        canonical == null ||
        canonical != run.directory) {
      throw const OmlxException('oMLX 物理行与冻结构造不一致');
    }
  }

  _OmlxRun _admitRun(String instanceId) {
    if (_closed) {
      throw const OmlxRequestException(OmlxRequestKind.notReady, 'oMLX 引擎已关闭');
    }
    for (final run in _runs) {
      if (run.id != instanceId) continue;
      final pool = run.pool;
      if (run.status != RuntimeInstanceStatus.ready ||
          !run.acceptingRequests ||
          !identical(_pool, pool) ||
          pool.dead ||
          pool.retired) {
        throw const OmlxRequestException(
          OmlxRequestKind.notReady,
          'oMLX 实例未就绪或已回收',
        );
      }
      return run;
    }
    throw const OmlxRequestException(OmlxRequestKind.notReady, '未知 oMLX 实例');
  }

  void _release(_OmlxRun run, _OmlxInFlight op) {
    run.inFlight.remove(op);
    if (!op.done.isCompleted) op.done.complete();
  }

  @override
  Future<void> runNativeText(
    String instanceId, {
    required int expectedGeneration,
    required NativeTextCall call,
    required DecisionCancellation cancellation,
    required NativeTextConsumer consume,
  }) async {
    final owner = _configuredOwner(instanceId);
    if (owner != null && !_closed) {
      return owner.runNativeText(
        instanceId,
        expectedGeneration: expectedGeneration,
        call: call,
        cancellation: cancellation,
        consume: consume,
      );
    }
    if (call.endpoint != NativeTextEndpoint.chat) {
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    }
    final _OmlxRun run;
    try {
      run = _admitRun(instanceId);
    } on OmlxRequestException {
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    }
    final pool = run.pool;
    if (pool.generation != expectedGeneration) {
      throw const NativeTextFailure(DecisionFailureKind.notReady);
    }
    final permit = DecisionCancellation();
    final op = _OmlxInFlight()..abort = permit.cancel;
    run.inFlight.add(op);
    final unlisten = cancellation.listen(permit.cancel);
    try {
      await call.forward(
        address: pool.uri('/'),
        model: run.modelId,
        authentication: {'authorization': 'Bearer ${pool.apiKey}'},
        redact: pool.redact,
        remaining: call.timeout,
        cancellation: permit,
        consume: consume,
      );
    } finally {
      unlisten();
      _release(run, op);
    }
  }

  @override
  Future<TextResult> generateText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) async {
    final owner = _configuredOwner(instanceId);
    if (owner != null && !_closed) {
      return owner.generateText(
        instanceId,
        request,
        timeout: timeout,
        cancellation: cancellation,
      );
    }
    final run = _admitRun(instanceId);
    final pool = run.pool;
    final op = _OmlxInFlight();
    run.inFlight.add(op);
    final unlisten = cancellation?.listen(
      () => op.cancel(
        const OmlxRequestException(OmlxRequestKind.cancelled, '请求已取消'),
      ),
    );
    try {
      final text = await _inFlightCall(
        pool,
        op,
        '/v1/chat/completions',
        jsonEncode(request.toChat(model: run.modelId)),
        timeout,
      );
      if (op.cancelled) throw op.terminal!;
      try {
        return TextResult.parse(text, expectedModel: run.modelId);
      } on TextProtocolException catch (error) {
        throw OmlxRequestException(
          OmlxRequestKind.invalidResponse,
          'oMLX 响应无效：${error.message}',
        );
      }
    } finally {
      unlisten?.call();
      _release(run, op);
    }
  }

  static const _maxResponseBytes = 16 * 1024 * 1024;
  static const _maxStreamBufferChars = 4 * 1024 * 1024;

  /// Reads a response body under a total deadline and a size cap; either
  /// limit ends the read with the matching request failure.
  Future<String> _readBounded(
    Stream<List<int>> response,
    Duration remaining,
  ) async {
    final bytes = BytesBuilder(copy: false);
    final read = () async {
      await for (final chunk in response) {
        bytes.add(chunk);
        if (bytes.length > _maxResponseBytes) {
          throw const OmlxRequestException(
            OmlxRequestKind.invalidResponse,
            'oMLX 响应超过大小上限',
          );
        }
      }
      return utf8.decode(bytes.takeBytes(), allowMalformed: true);
    }();
    return read.timeout(remaining);
  }

  Future<String> _inFlightCall(
    _OmlxPool pool,
    _OmlxInFlight op,
    String path,
    String body,
    Duration timeout,
  ) async {
    HttpClientRequest? request;
    final watch = Stopwatch()..start();
    try {
      request = await pool.client.postUrl(pool.uri(path));
      request.headers.set('authorization', 'Bearer ${pool.apiKey}');
      request.headers.contentType = ContentType.json;
      op.abort = () => request?.abort();
      if (op.cancelled) request.abort();
      request.write(body);
      final response = await request.close().timeout(timeout);
      final remaining = timeout - watch.elapsed;
      if (remaining <= Duration.zero) throw TimeoutException('oMLX response');
      final text = await _readBounded(response, remaining);
      if (op.cancelled) throw op.terminal!;
      if (response.statusCode != 200) {
        throw OmlxRequestException(
          OmlxRequestKind.serviceFailed,
          'oMLX 服务拒绝请求：${pool.redact(text)}',
        );
      }
      return text;
    } on TimeoutException {
      request?.abort();
      throw const OmlxRequestException(OmlxRequestKind.timeout, 'oMLX 请求超时');
    } on OmlxRequestException {
      rethrow;
    } catch (_) {
      if (op.cancelled) throw op.terminal!;
      throw const OmlxRequestException(
        OmlxRequestKind.serviceFailed,
        'oMLX 服务连接失败',
      );
    }
  }

  /// Real SSE over the same fenced path: genuine finish/usage/[DONE], abort
  /// on cancellation, never a fabricated terminal frame.
  ///
  /// The stream is controller-backed so that cancelling the subscription
  /// aborts the upstream request at once and releases the admitted request,
  /// and every wait on the response is bounded by [timeout].
  @override
  Stream<TextStreamEvent> streamText(
    String instanceId,
    TextRequest request, {
    Duration timeout = const Duration(seconds: 30),
    DecisionCancellation? cancellation,
  }) {
    final owner = _configuredOwner(instanceId);
    if (owner != null && !_closed) {
      return owner.streamText(
        instanceId,
        request,
        timeout: timeout,
        cancellation: cancellation,
      );
    }
    late final StreamController<TextStreamEvent> controller;
    _OmlxInFlight? op;
    var listenerCancelled = false;
    controller = StreamController<TextStreamEvent>(
      onListen: () => unawaited(
        _pumpTextStream(
          controller,
          instanceId,
          request,
          timeout,
          cancellation,
          (admitted) => op = admitted,
          () => listenerCancelled,
        ),
      ),
      onCancel: () {
        listenerCancelled = true;
        op?.cancel(
          const OmlxRequestException(OmlxRequestKind.cancelled, '请求已取消'),
        );
        return op?.done.future ?? Future<void>.value();
      },
    );
    return controller.stream;
  }

  Future<void> _pumpTextStream(
    StreamController<TextStreamEvent> controller,
    String instanceId,
    TextRequest request,
    Duration timeout,
    DecisionCancellation? cancellation,
    void Function(_OmlxInFlight op) admitted,
    bool Function() isListenerCancelled,
  ) async {
    _OmlxRun? run;
    _OmlxInFlight? op;
    void Function()? unlisten;
    HttpClientRequest? nativeRequest;
    void fail(Object error) {
      if (!controller.isClosed && !isListenerCancelled()) {
        controller.addError(error);
      }
    }

    try {
      final admittedRun = _admitRun(instanceId);
      run = admittedRun;
      final pool = admittedRun.pool;
      final inFlight = _OmlxInFlight();
      op = inFlight;
      admitted(inFlight);
      admittedRun.inFlight.add(inFlight);
      unlisten = cancellation?.listen(
        () => inFlight.cancel(
          const OmlxRequestException(OmlxRequestKind.cancelled, '请求已取消'),
        ),
      );
      nativeRequest = await pool.client.postUrl(
        pool.uri('/v1/chat/completions'),
      );
      nativeRequest.headers.set('authorization', 'Bearer ${pool.apiKey}');
      nativeRequest.headers.contentType = ContentType.json;
      inFlight.abort = () => nativeRequest?.abort();
      if (inFlight.cancelled) nativeRequest.abort();
      nativeRequest.write(
        jsonEncode(request.toChat(model: admittedRun.modelId, stream: true)),
      );
      final response = await nativeRequest.close().timeout(timeout);
      if (inFlight.cancelled) throw inFlight.terminal!;
      if (response.statusCode != 200) {
        final text = await _readBounded(response, timeout);
        throw OmlxRequestException(
          OmlxRequestKind.serviceFailed,
          'oMLX 服务拒绝请求：${pool.redact(text)}',
        );
      }
      final decoder = TextStreamDecoder(expectedModel: admittedRun.modelId);
      var done = false;
      var buffer = '';
      // The timeout is an idle limit between chunks, so a stalled stream ends
      // while a long but live generation continues.
      await for (final chunk
          in utf8.decoder
              .bind(response)
              .timeout(
                timeout,
                onTimeout: (sink) {
                  // Abort the stalled socket so cancelling the iterator never
                  // hangs waiting for a peer that stopped sending.
                  nativeRequest?.abort();
                  sink.addError(TimeoutException('oMLX stream idle'));
                  sink.close();
                },
              )) {
        if (inFlight.cancelled) break;
        buffer += chunk;
        if (buffer.length > _maxStreamBufferChars) {
          throw const OmlxRequestException(
            OmlxRequestKind.invalidResponse,
            'oMLX 流事件超过大小上限',
          );
        }
        int boundary;
        while ((boundary = buffer.indexOf('\n\n')) >= 0) {
          final block = buffer.substring(0, boundary);
          buffer = buffer.substring(boundary + 2);
          for (final line in block.split('\n')) {
            if (!line.startsWith('data:')) continue;
            final data = line.substring(5).trim();
            if (data.isEmpty) continue;
            TextStreamEvent? event;
            try {
              event = decoder.add(data);
            } on TextProtocolException catch (error) {
              throw OmlxRequestException(
                OmlxRequestKind.invalidResponse,
                'oMLX 流无效：${error.message}',
              );
            }
            if (data == '[DONE]') {
              done = true;
            } else if (event != null && !controller.isClosed) {
              controller.add(event);
            }
          }
        }
      }
      if (inFlight.cancelled) throw inFlight.terminal!;
      if (!done) {
        throw const OmlxRequestException(
          OmlxRequestKind.invalidResponse,
          'oMLX 流缺少终止帧',
        );
      }
      if (!controller.isClosed) {
        controller.add(TextStreamEvent.complete(decoder.finish()));
      }
    } on OmlxRequestException catch (error) {
      fail(error);
    } on TimeoutException {
      nativeRequest?.abort();
      fail(
        op?.terminal ??
            const OmlxRequestException(OmlxRequestKind.timeout, 'oMLX 请求超时'),
      );
    } catch (_) {
      fail(
        op?.terminal ??
            const OmlxRequestException(
              OmlxRequestKind.serviceFailed,
              'oMLX 流连接失败',
            ),
      );
    } finally {
      op?.abort = null;
      unlisten?.call();
      if (run != null && op != null) _release(run, op);
      if (!controller.isClosed) unawaited(controller.close());
    }
  }

  @override
  Future<void> stop(String instanceId) {
    final owner = _configuredOwner(instanceId);
    if (owner != null) return _stopConfigured(owner, instanceId);
    _OmlxRun? target;
    for (final run in _runs) {
      if (run.id == instanceId) target = run;
    }
    if (target == null) {
      return Future.error(
        const OmlxRequestException(OmlxRequestKind.notReady, '未知 oMLX 实例'),
      );
    }
    // Seal admission synchronously: late work is rejected immediately, before
    // the drain of already-admitted work completes.
    target.acceptingRequests = false;
    if (target.status == RuntimeInstanceStatus.ready) {
      target.status = RuntimeInstanceStatus.stopping;
    }
    return _poolSerial(() => _stopRun(target!));
  }

  Future<void> _stopConfigured(OmlxEngine owner, String instanceId) async {
    // The owned process must end even when the model refuses to unload: the
    // child shutdown always runs, and the first failure is the one reported.
    Object? failure;
    StackTrace? trace;
    try {
      await owner.stop(instanceId);
    } catch (error, stack) {
      failure = error;
      trace = stack;
    }
    try {
      await owner.shutdown();
    } catch (error, stack) {
      if (failure == null) {
        failure = error;
        trace = stack;
      }
    }
    if (owner._temporaryTest && !owner.hasLiveInstances) {
      for (final entry in _configured.entries.toList()) {
        if (identical(entry.value, owner)) {
          await _disposeConfigured(entry.key, owner);
        }
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, trace!);
  }

  Future<void> _stopRun(_OmlxRun run) async {
    if (run.status == RuntimeInstanceStatus.stopped) return;
    for (final op in run.inFlight.toList()) {
      op.cancel(
        const OmlxRequestException(OmlxRequestKind.cancelled, 'oMLX 实例已停止'),
      );
    }
    while (run.inFlight.isNotEmpty) {
      await Future.wait(run.inFlight.map((op) => op.done.future));
    }
    if (run.status == RuntimeInstanceStatus.failed && !run.hasLiveProcess) {
      run.status = RuntimeInstanceStatus.stopped;
      await _syncUseRegistration();
      return;
    }
    final pool = _pool;
    if (pool == null ||
        pool.dead ||
        !identical(pool, run.pool) ||
        pool.retired) {
      run.status = RuntimeInstanceStatus.stopped;
      run.hasLiveProcess = false;
      run.unloadPending = false;
      await _syncUseRegistration();
      return;
    }
    try {
      await _unload(pool, run.modelId);
      run.status = RuntimeInstanceStatus.stopped;
      run.hasLiveProcess = false;
      run.unloadPending = false;
      run.error = null;
    } on OmlxException catch (error) {
      run.status = RuntimeInstanceStatus.failed;
      run.hasLiveProcess = true;
      run.unloadPending = true;
      run.error = error.message;
      await _syncUseRegistration();
      rethrow;
    }
    await _syncUseRegistration();
  }

  Future<void> _recyclePool() async {
    final live = <_OmlxRun>[];
    for (final run in _runs) {
      if (run.status == RuntimeInstanceStatus.ready ||
          run.status == RuntimeInstanceStatus.starting) {
        run.acceptingRequests = false;
        run.status = RuntimeInstanceStatus.stopping;
      }
      if (run.status == RuntimeInstanceStatus.stopping ||
          (run.status == RuntimeInstanceStatus.failed && run.hasLiveProcess)) {
        live.add(run);
      }
    }
    for (final run in live) {
      for (final op in run.inFlight.toList()) {
        op.cancel(
          const OmlxRequestException(OmlxRequestKind.cancelled, 'oMLX 池正在回收'),
        );
      }
    }
    await _poolSerial(() => _recyclePoolNative(live));
  }

  Future<void> _recyclePoolNative(List<_OmlxRun> live) async {
    final pool = _pool;
    for (final run in live) {
      while (run.inFlight.isNotEmpty) {
        await Future.wait(run.inFlight.map((op) => op.done.future));
      }
    }
    if (pool == null) {
      for (final run in live) {
        run.status = RuntimeInstanceStatus.stopped;
        run.hasLiveProcess = false;
        run.unloadPending = false;
      }
      await _syncUseRegistration();
      return;
    }
    if (!pool.dead) {
      for (final run in live) {
        if (!identical(run.pool, pool)) continue;
        try {
          await _unload(pool, run.modelId);
        } catch (_) {
          // The unload is best effort here: the process is ended below, which
          // releases whatever the model still held.
          run.status = RuntimeInstanceStatus.failed;
          run.hasLiveProcess = true;
          run.unloadPending = true;
          run.error = 'oMLX 池回收未完成：模型仍可能驻留';
        }
      }
    }
    var exited = pool.dead;
    if (!pool.dead) {
      pool.child.kill(ProcessSignal.sigterm);
      exited = await _awaitExit(pool, _poolStopTimeout);
      if (!exited) {
        pool.child.kill(ProcessSignal.sigkill);
        exited = await _awaitExit(pool, _poolStopTimeout);
      }
    }
    if (!exited) {
      // Failed-live residue stays visible and retryable; the owned process
      // and its base are kept as evidence for the next stopManaged.
      for (final run in live) {
        run.status = RuntimeInstanceStatus.failed;
        run.hasLiveProcess = true;
        run.error = 'oMLX 池回收未完成，请重试';
      }
      await _syncUseRegistration();
      throw const OmlxException('oMLX 池回收未完成，请重试');
    }
    pool.retired = true;
    _pool = null;
    pool.client.close(force: true);
    await _retirePoolBase(pool);
    for (final run in live) {
      run.status = RuntimeInstanceStatus.stopped;
      run.hasLiveProcess = false;
      run.unloadPending = false;
    }
    await _syncUseRegistration();
  }

  Future<bool> _awaitExit(_OmlxPool pool, Duration timeout) async {
    try {
      await pool.child.exitCode.timeout(timeout);
      return true;
    } on TimeoutException {
      return false;
    }
  }

  Future<void> _retirePoolBase(_OmlxPool pool) async {
    try {
      final base = pool.base;
      if (await base.resolveSymbolicLinks() != base.path) return;
      final parent = await base.parent.resolveSymbolicLinks();
      if (parent != await installationDirectory.resolveSymbolicLinks()) {
        return;
      }
      await base.delete(recursive: true);
    } catch (_) {
      // An owned residual base is safe; the next spawn uses a fresh one.
    }
  }

  Future<void> _syncUseRegistration() async {
    final registry = _useRegistry;
    if (registry == null) return;
    final paths = <String>{};
    for (final run in _runs) {
      final inUse =
          run.status == RuntimeInstanceStatus.starting ||
          run.status == RuntimeInstanceStatus.ready ||
          run.status == RuntimeInstanceStatus.stopping ||
          (run.status == RuntimeInstanceStatus.failed && run.hasLiveProcess);
      if (inUse) paths.addAll(run.filePaths);
    }
    await registry.update(this, paths);
  }

  void beginShutdown() {
    for (final child in _configured.values) {
      child.beginShutdown();
    }
    cancelInstallation();
    _closed = true;
    _epoch++;
    _abortPendingStarts();
  }

  /// Interrupts pool spawns and model loads that are still in flight. A live
  /// pool keeps its shared client: the recycle that follows still needs it
  /// to unload the models that are already resident.
  void _abortPendingStarts() {
    _startingPool?.client.close(force: true);
    _pool?.abortLoads();
  }

  Future<void>? _shutdownOperation;
  Future<void>? _stopOperation;

  @override
  Future<void> shutdown() {
    final running = _shutdownOperation;
    if (running != null) return running;
    late final Future<void> attempt;
    attempt = _shutdownNow().whenComplete(() {
      // Only an in-flight call is shared; a later call retries any residue.
      if (identical(_shutdownOperation, attempt)) _shutdownOperation = null;
    });
    return _shutdownOperation = attempt;
  }

  Future<void> _shutdownNow() async {
    beginShutdown();
    try {
      await Future.wait(
        _configuredStarts.values.map(
          (start) => start.then<void>((_) {}, onError: (Object _) {}),
        ),
      );
      await Future.wait(
        _configured.values.toList().map((child) => child.shutdown()),
      );
      await _recyclePool();
      await _disposeFinishedTests();
    } finally {
      await _operations;
      await _retryResidualCleanup();
    }
  }

  @override
  Future<void> stopManaged() {
    final running = _stopOperation;
    if (running != null) return running;
    late final Future<void> attempt;
    attempt = _stopManagedNow().whenComplete(() {
      if (identical(_stopOperation, attempt)) _stopOperation = null;
    });
    return _stopOperation = attempt;
  }

  Future<void> _stopManagedNow() async {
    _held = true;
    _epoch++;
    _abortPendingStarts();
    Object? failure;
    StackTrace? trace;
    try {
      for (final child in _configured.values) {
        child.beginShutdown();
      }
      await Future.wait(
        _configuredStarts.values.map(
          (start) => start.then<void>((_) {}, onError: (Object _) {}),
        ),
      );
      await Future.wait(
        _configured.values.toList().map((child) => child.shutdown()),
      );
      await _recyclePool();
      await _disposeFinishedTests();
    } catch (error, stack) {
      failure = error;
      trace = stack;
    }
    try {
      await _operations;
      await _retryResidualCleanup();
    } catch (error, stack) {
      if (failure == null) {
        failure = error;
        trace = stack;
      }
    } finally {
      _held = false;
    }
    if (failure != null) Error.throwWithStackTrace(failure, trace!);
  }

  Future<void> _disposeConfigured(String key, OmlxEngine child) async {
    if (!identical(_configured[key], child)) return;
    _configured.remove(key);
    await _configuredSubscriptions.remove(key)?.cancel();
    child.close();
  }

  /// Temporary launch checks have a unique id each time, so their finished
  /// children are released here. Ordinary configured instances stay listed as
  /// stopped until the same instance is started again.
  Future<void> _disposeFinishedTests() async {
    for (final entry in _configured.entries.toList()) {
      final child = entry.value;
      if (child._temporaryTest && !child.hasLiveInstances) {
        await _disposeConfigured(entry.key, child);
      }
    }
  }

  void close() {
    beginShutdown();
    for (final subscription in _configuredSubscriptions.values) {
      unawaited(subscription.cancel());
    }
    for (final child in _configured.values) {
      child.close();
    }
    if (_ownsLogs) unawaited(engineLogs.close());
    _changes.close();
  }
}

/// One enabled model instance inside the owned pool generation.
final class _OmlxRun {
  _OmlxRun({
    required this.id,
    required this.artifactId,
    required this.modelId,
    required this.directory,
    required this.filePaths,
    required this.pool,
    this.launchInstanceId,
    this.launchRevision,
    this.temporaryTest = false,
  });

  final String? launchInstanceId;
  final int? launchRevision;
  final bool temporaryTest;
  final String id;
  final String artifactId;
  final String modelId;
  final String directory;
  final Set<String> filePaths;
  final _OmlxPool pool;
  final Set<_OmlxInFlight> inFlight = <_OmlxInFlight>{};
  RuntimeInstanceStatus status = RuntimeInstanceStatus.starting;
  bool acceptingRequests = false;
  bool hasLiveProcess = true;
  bool unloadPending = false;
  String? error;

  RuntimeInstance snapshot() => RuntimeInstance(
    id: id,
    artifactId: artifactId,
    status: status,
    generation: pool.generation,
    launchInstanceId: launchInstanceId,
    launchRevision: launchRevision,
    temporaryTest: temporaryTest,
    activeRequests: inFlight.length,
    acceptingRequests: acceptingRequests,
    hasLiveProcess: hasLiveProcess,
    capabilities: status == RuntimeInstanceStatus.ready
        ? const {RuntimeCapability.textGeneration}
        : const {},
    error: error,
  );
}

/// One owned front-end serve process plus its admin session. The
/// [redact] projection is applied before any service text reaches an
/// error message so credentials never leak.
final class _OmlxPool {
  _OmlxPool({
    required this.generation,
    required this.command,
    required this.child,
    required this.base,
    required this.port,
    required this.apiKey,
    required this.signingSecret,
    required this.client,
  });

  final int generation;
  final EngineLaunchCommand command;
  final OmlxPoolChild child;
  final Directory base;
  final int port;
  final String apiKey;
  final String signingSecret;
  final HttpClient client;
  final Set<HttpClientRequest> loadRequests = <HttpClientRequest>{};
  String? cookie;
  bool dead = false;
  bool retired = false;

  /// Aborts only the model loads in flight; the client stays usable for the
  /// unloads that the recycle performs next.
  void abortLoads() {
    for (final request in loadRequests.toList()) {
      try {
        request.abort();
      } catch (_) {
        // Aborting an already finished request is harmless.
      }
    }
  }

  Uri uri(String path) => Uri.parse('http://127.0.0.1:$port$path');

  String redact(String text) =>
      text.replaceAll(apiKey, '***').replaceAll(signingSecret, '***');
}

/// In-flight request handle: stop/recycle cancellation and admission
/// cancellation both flow through [cancel]; [abort] is wired to the live
/// HTTP request as soon as it exists.
final class _OmlxInFlight {
  void Function()? abort;
  OmlxRequestException? terminal;
  final Completer<void> done = Completer<void>();

  bool get cancelled => terminal != null;

  void cancel(OmlxRequestException reason) {
    if (terminal != null) return;
    terminal = reason;
    try {
      abort?.call();
    } catch (_) {
      // Aborting a closed request is harmless.
    }
  }
}
