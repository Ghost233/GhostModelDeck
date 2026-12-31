import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'llama_engine.dart';
import 'engine_runtime.dart';
import 'omni_engine_models.dart';
import '../storage/model_io_worker.dart';

enum EngineSourceBuildPhase {
  validating,
  cloning,
  checkout,
  configuring,
  building,
  inspecting,
  complete,
  failed,
  cancelled,
}

class EngineSourceBuildRequest {
  EngineSourceBuildRequest({
    required this.source,
    required this.name,
    this.ref,
    this.cmakePath,
    this.supportsSystemone = true,
    this.target = 'llama-server',
    this.family = EngineFamily.llamaCpp,
  }) {
    if (name.trim().isEmpty ||
        source.trim().isEmpty ||
        source.startsWith('-') ||
        source.contains('\u0000')) {
      throw const FormatException('源码位置与引擎名称需要有效非空值');
    }
    final uri = Uri.tryParse(source);
    final githubHttps =
        uri?.scheme == 'https' &&
        uri?.host == 'github.com' &&
        uri!.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        RegExp(r'^/[^/]+/[^/]+/?$').hasMatch(uri.path);
    final githubSsh = RegExp(
      r'^git@github\.com:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:\.git)?$',
    ).hasMatch(source);
    if (!source.startsWith('/') && !githubHttps && !githubSsh) {
      throw const FormatException('请输入本地 Git 仓库绝对路径或无凭据的 GitHub 地址');
    }
    if (ref != null &&
        (ref!.trim().isEmpty ||
            ref!.startsWith('-') ||
            ref!.contains('\u0000') ||
            ref!.contains('\n'))) {
      throw const FormatException('Git ref 不能为空、包含换行或以选项前缀开始');
    }
    if (cmakePath != null &&
        (cmakePath!.trim().isEmpty ||
            cmakePath!.startsWith('-') ||
            cmakePath!.contains('\u0000'))) {
      throw const FormatException('CMake 可执行路径无效');
    }
    if (target.trim().isEmpty ||
        target.startsWith('-') ||
        target.contains('\u0000') ||
        target.contains('/') ||
        target.contains('\\')) {
      throw const FormatException('构建目标需要有效非空值且不能包含路径分隔符');
    }
  }
  final String source;
  final String name;
  final String? ref;
  final String? cmakePath;
  final bool supportsSystemone;
  final String target;
  final EngineFamily family;
}

class EngineSourceToolchain {
  EngineSourceToolchain(
    Map<String, String> executables,
    Map<String, String> versions,
    List<String> missing,
  ) : executables = Map.unmodifiable(executables),
      versions = Map.unmodifiable(versions),
      missing = List.unmodifiable(missing);
  final Map<String, String> executables;
  final Map<String, String> versions;
  final List<String> missing;
  bool get available => missing.isEmpty;
  Map<String, Object?> toJson() => {
    'executables': executables,
    'versions': versions,
    'missing': missing,
  };
}

class EngineSourceBuildProgress {
  const EngineSourceBuildProgress(this.phase, this.logText);
  final EngineSourceBuildPhase phase;
  final String logText;
}

class EngineSourceBuildResult {
  EngineSourceBuildResult({
    required this.executablePath,
    required this.buildDirectory,
    required this.checkoutDirectory,
    required this.commit,
    required this.logPath,
    required this.installation,
    required Map<String, Object?> provenance,
  }) : provenance = Map.unmodifiable(provenance);
  final String executablePath;
  final LinkedLlamaInstallation installation;
  final Directory buildDirectory;

  /// The original clone location, retained for provenance after cleanup.
  final Directory checkoutDirectory;
  final String commit;
  final String logPath;
  final Map<String, Object?> provenance;
}

class EngineSourceBuildCancelled implements Exception {
  const EngineSourceBuildCancelled([this.diagnostic]);
  final String? diagnostic;
  @override
  String toString() =>
      diagnostic == null ? '源码引擎构建已取消' : '源码引擎构建已取消；$diagnostic';
}

class EngineSourceBuildException implements Exception {
  const EngineSourceBuildException(this.message, {this.exitCode, this.logPath});
  final String message;
  final int? exitCode;
  final String? logPath;
  @override
  String toString() => '$message${logPath == null ? '' : '；日志：$logPath'}';
}

abstract interface class EngineSourceProcess {
  int get pid;
  Future<int> get exited;
  Stream<List<int>> get stdout;
  Stream<List<int>> get stderr;
  bool get groupAlive;
  bool killGroup(ProcessSignal signal);
}

abstract interface class EngineSourceProcessIO {
  Future<EngineSourceProcess> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  });
}

/// A fixed, app-owned C launcher establishes the session before exec. The
/// command remains a normal Dart child, so exitCode is the real monitored code.
class NativeEngineSourceProcessIO implements EngineSourceProcessIO {
  NativeEngineSourceProcessIO({this.toolsDirectory});
  final Directory? toolsDirectory;
  Directory? _ownedTools;
  Process? _bootstrap;
  Future<void>? _bootstrapStopping;
  final _bootstrapChildren = <int>{};
  final _starting = <DecisionCancellation>{};
  final _done = <Completer<void>>{};
  Future<String>? _runner;
  String? _runnerSha;
  bool _closed = false;
  static const _readyLine = 'GMD_SOURCE_PROCESS_READY\n';
  static const _runnerCode = r"""
#include <unistd.h>
#include <stdio.h>
int main(int argc,char **argv) {
  if(argc<2) return 64;
  if(setsid()<0) { perror("setsid"); return 70; }
  static const char ready[]="GMD_SOURCE_PROCESS_READY\n";
  if(write(2,ready,sizeof(ready)-1)<0) return 74;
  execvp(argv[1],argv+1);
  perror("execvp"); return 127;
}
""";
  @override
  Future<EngineSourceProcess> start(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
  }) => startScoped(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    cancellation: DecisionCancellation(),
  );

  Future<EngineSourceProcess> startScoped(
    String executable,
    List<String> arguments, {
    required String workingDirectory,
    required DecisionCancellation cancellation,
  }) async {
    if (!Platform.isMacOS) {
      throw const EngineSourceBuildException('源码构建仅支持 macOS arm64');
    }
    if (_closed || cancellation.isCancelled) {
      throw const EngineSourceBuildCancelled();
    }
    final done = Completer<void>();
    _done.add(done);
    _starting.add(cancellation);
    try {
      final runner = await (_runner ??= _compileRunner(cancellation));
      if (_closed || cancellation.isCancelled) {
        throw const EngineSourceBuildCancelled();
      }
      if (await sha256FileInIsolate(runner) != _runnerSha) {
        throw const EngineSourceBuildException('自有进程启动器内容发生改变');
      }
      final environment = Map<String, String>.of(Platform.environment)
        ..['PATH'] = {
          ...(Platform.environment['PATH'] ?? '/usr/bin:/bin:/usr/sbin:/sbin')
              .split(':')
              .where((dir) => dir.isNotEmpty),
          '/opt/homebrew/bin',
          '/usr/local/bin',
        }.join(':')
        ..remove('GIT_DIR')
        ..remove('GIT_WORK_TREE')
        ..remove('GIT_INDEX_FILE')
        ..remove('GIT_OBJECT_DIRECTORY')
        ..remove('GIT_ALTERNATE_OBJECT_DIRECTORIES')
        ..['GIT_TERMINAL_PROMPT'] = '0'
        ..['GCM_INTERACTIVE'] = 'never';
      final process = await Process.start(
        runner,
        [executable, ...arguments],
        workingDirectory: workingDirectory,
        environment: environment,
        includeParentEnvironment: false,
      );
      final stderr = StreamController<List<int>>();
      final ready = Completer<void>();
      final pending = <int>[];
      final prefix = utf8.encode(_readyLine);
      final subscription = process.stderr.listen(
        (bytes) {
          if (ready.isCompleted) {
            stderr.add(bytes);
            return;
          }
          pending.addAll(bytes);
          if (pending.length < prefix.length) return;
          if (!List<int>.generate(
            prefix.length,
            (i) => i,
          ).every((i) => pending[i] == prefix[i])) {
            ready.completeError(
              EngineSourceBuildException(
                '自有启动器未建立进程组：${utf8.decode(pending, allowMalformed: true)}',
              ),
            );
            return;
          }
          ready.complete();
          if (pending.length > prefix.length) {
            stderr.add(pending.sublist(prefix.length));
          }
        },
        onError: (Object error, StackTrace stack) {
          if (!ready.isCompleted) {
            ready.completeError(error, stack);
          } else {
            stderr.addError(error, stack);
          }
        },
        onDone: () {
          if (!ready.isCompleted) {
            ready.completeError(
              EngineSourceBuildException(
                '自有启动器在握手前退出：${utf8.decode(pending, allowMalformed: true)}',
              ),
            );
          }
          unawaited(stderr.close());
        },
      );
      void terminate() {
        if (_sourceGroupOf(process.pid) == process.pid) {
          Process.killPid(-process.pid, ProcessSignal.sigterm);
        } else {
          process.kill(ProcessSignal.sigterm);
        }
      }

      final unlink = cancellation.listen(terminate);
      try {
        await process.stdin.close();
        // A very short command may have exited already. Only consume the real
        // readiness bytes; never race its exit against delivery of those bytes.
        await ready.future.timeout(const Duration(seconds: 5));
        if (_closed || cancellation.isCancelled) {
          throw const EngineSourceBuildCancelled();
        }
        return _NativeSourceProcess(process, stderr.stream);
      } catch (error, stack) {
        terminate();
        try {
          await process.exitCode.timeout(const Duration(seconds: 5));
        } on TimeoutException {
          if (_sourceGroupOf(process.pid) == process.pid) {
            Process.killPid(-process.pid, ProcessSignal.sigkill);
          }
          process.kill(ProcessSignal.sigkill);
          await process.exitCode.timeout(const Duration(seconds: 5));
        }
        await subscription.cancel();
        await process.stdout.drain<void>().timeout(
          const Duration(seconds: 2),
          onTimeout: () {},
        );
        unawaited(stderr.close());
        Error.throwWithStackTrace(error, stack);
      } finally {
        unlink();
      }
    } finally {
      _starting.remove(cancellation);
      _done.remove(done);
      done.complete();
    }
  }

  Future<String> _compileRunner(DecisionCancellation cancellation) async {
    Directory? createdDir;
    try {
      final root =
          toolsDirectory ??
          Directory(await Directory.systemTemp.resolveSymbolicLinks());
      await _realRoot(root);
      final directory = await root.createTemp('.source-process-');
      createdDir = directory;
      _ownedTools = directory;
      final source = File('${directory.path}/session.c');
      await source.writeAsString(_runnerCode);
      final output = '${directory.path}/session';
      final compiler = await Process.start('/usr/bin/xcrun', [
        'clang',
        source.path,
        '-o',
        output,
      ]);
      _bootstrap = compiler;
      final stdout = compiler.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(const Duration(seconds: 2), onTimeout: () => '')
          .catchError((_) => '');
      final stderr = compiler.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(const Duration(seconds: 2), onTimeout: () => '')
          .catchError((_) => '');
      final unlink = cancellation.listen(
        () => compiler.kill(ProcessSignal.sigstop),
      );
      try {
        final result = await Future.any<Object>([
          compiler.exitCode,
          cancellation.whenCancelled.then(
            (_) => const EngineSourceBuildCancelled(),
          ),
        ]).timeout(const Duration(seconds: 60));
        if (cancellation.isCancelled || _closed) {
          throw const EngineSourceBuildCancelled();
        }
        final out = await stdout;
        final err = await stderr;
        if (result != 0) {
          throw EngineSourceBuildException(
            'Clang 无法准备自有进程启动器：$out $err',
            exitCode: result as int,
          );
        }
        _runnerSha = await sha256FileInIsolate(output);
        _bootstrap = null;
        return output;
      } catch (error, stack) {
        try {
          await _stopBootstrap(compiler);
          _bootstrap = null;
        } catch (cleanup) {
          Error.throwWithStackTrace(
            EngineSourceBuildException('$error；启动器编译收尾失败：$cleanup'),
            stack,
          );
        }
        await Future.wait([stdout, stderr]);
        rethrow;
      } finally {
        unlink();
      }
    } catch (_) {
      _runner = null;
      if (createdDir != null && identical(_ownedTools, createdDir)) {
        _ownedTools = null;
        try {
          await createdDir.delete(recursive: true);
        } on FileSystemException {
          // Best-effort cleanup of failed launcher compilation dir.
        }
      }
      rethrow;
    }
  }

  Future<void> _stopBootstrap(Process process) {
    if (_bootstrapStopping != null) return _bootstrapStopping!;
    final operation = _stopBootstrapOwned(process);
    _bootstrapStopping = operation;
    unawaited(
      operation.then<void>(
        (_) {
          _bootstrapStopping = null;
        },
        onError: (Object _, StackTrace _) {
          _bootstrapStopping = null;
        },
      ),
    );
    return operation;
  }

  Future<void> _stopBootstrapOwned(Process process) async {
    process.kill(ProcessSignal.sigstop);
    Future<void> collect(int parent) async {
      final found = await Process.run('/usr/bin/pgrep', [
        '-P',
        '$parent',
      ]).timeout(const Duration(seconds: 10));
      if (found.exitCode != 0 && found.exitCode != 1) {
        throw const EngineSourceBuildException('无法读取自有编译子进程');
      }
      for (final text in (found.stdout as String).split(RegExp(r'\s+'))) {
        final child = int.tryParse(text);
        if (child == null || child <= 0 || child == pid) continue;
        if (_bootstrapChildren.add(child)) {
          Process.killPid(child, ProcessSignal.sigstop);
          await collect(child);
        }
      }
    }

    await collect(process.pid);
    for (final child in _bootstrapChildren.toList().reversed) {
      Process.killPid(child, ProcessSignal.sigterm);
      Process.killPid(child, ProcessSignal.sigcont);
    }
    process.kill(ProcessSignal.sigterm);
    process.kill(ProcessSignal.sigcont);
    try {
      await process.exitCode.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      for (final child in _bootstrapChildren) {
        Process.killPid(child, ProcessSignal.sigkill);
      }
      process.kill(ProcessSignal.sigkill);
      await process.exitCode.timeout(const Duration(seconds: 5));
    }
    for (final child in _bootstrapChildren) {
      if (_sourceKill(child, 0) == 0) {
        Process.killPid(child, ProcessSignal.sigkill);
      }
    }
    final watch = Stopwatch()..start();
    while (_bootstrapChildren.any((child) => _sourceKill(child, 0) == 0) &&
        watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    if (_bootstrapChildren.any((child) => _sourceKill(child, 0) == 0)) {
      throw const EngineSourceBuildException('启动器编译子进程尚未完全退出');
    }
    _bootstrapChildren.clear();
  }

  Future<void> close() async {
    _closed = true;
    for (final token in _starting.toList()) {
      token.cancel();
    }
    final bootstrap = _bootstrap;
    if (bootstrap != null) {
      await _stopBootstrap(bootstrap);
      _bootstrap = null;
    }
    await Future.wait(_done.map((done) => done.future).toList());
    final directory = _ownedTools;
    if (directory != null) {
      await directory.delete(recursive: true);
      _ownedTools = null;
    }
  }
}

class _NativeSourceProcess implements EngineSourceProcess {
  const _NativeSourceProcess(this.process, this.stderr);
  final Process process;
  @override
  int get pid => process.pid;
  @override
  Future<int> get exited => process.exitCode;
  @override
  Stream<List<int>> get stdout => process.stdout;
  @override
  final Stream<List<int>> stderr;
  @override
  bool get groupAlive {
    if (_sourceKill(-pid, 0) == 0) return true;
    return _sourceErrno() != 3;
  }

  @override
  bool killGroup(ProcessSignal signal) => Process.killPid(-pid, signal);
}

final _sourceKill = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
      'kill',
    );
final _sourceGroupOf = DynamicLibrary.process()
    .lookupFunction<Int32 Function(Int32), int Function(int)>('getpgid');
final _sourceErrnoPtr = DynamicLibrary.process()
    .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
      '__error',
    );
int _sourceErrno() => _sourceErrnoPtr().value;

class EngineSourceBuilder {
  EngineSourceBuilder(
    this.managedRoot, {
    this.cmakePath,
    EngineSourceProcessIO? io,
  }) : io = io ?? NativeEngineSourceProcessIO(),
       _ownsIO = io == null;
  final Directory managedRoot;
  final String? cmakePath;
  final EngineSourceProcessIO io;
  final bool _ownsIO;
  final _changes = StreamController<EngineSourceBuildProgress>.broadcast();
  Stream<EngineSourceBuildProgress> get changes => _changes.stream;
  final _tokens = <DecisionCancellation>{};
  final _operations = <Completer<void>>{};
  final _children = <EngineSourceProcess>{};
  DecisionCancellation? _building;
  bool _closed = false;
  Future<void>? _closing;
  final _logChunks = <String>[];
  int _logLength = 0;
  static const _maxLogChars = 256 * 1024;
  Timer? _emitTimer;
  bool _hasPendingEmit = false;
  DateTime? _lastEmit;
  File? _logFile;
  RandomAccessFile? _logHandle;
  Future<void> _logWrites = Future.value();
  EngineSourceBuildPhase _phase = EngineSourceBuildPhase.validating;
  void Function(EngineSourceBuildProgress)? _progress;
  final _commands = <Map<String, Object?>>[];
  void cancelBuild() => _building?.cancel();

  Future<EngineSourceToolchain> preflight({
    String? cmakePath,
    DecisionCancellation? cancellation,
  }) async {
    if (_closed) throw StateError('源码构建器已关闭');
    final token = DecisionCancellation();
    final unlink = cancellation?.listen(token.cancel);
    final done = Completer<void>();
    _operations.add(done);
    _tokens.add(token);
    final executables = <String, String>{};
    final versions = <String, String>{};
    final missing = <String>[];
    try {
      if (!Platform.isMacOS) missing.add('仅支持 macOS arm64');
      try {
        if ((await _command(
              '/usr/bin/uname',
              ['-m'],
              token,
              timeout: const Duration(seconds: 15),
            )).trim() !=
            'arm64') {
          missing.add('宿主架构需要 arm64');
        }
      } on EngineSourceBuildCancelled {
        rethrow;
      } catch (error) {
        missing.add('宿主架构检查失败：$error');
      }
      Future<void> probe(
        String key,
        String executable,
        List<String> arguments, {
        bool optional = false,
      }) async {
        try {
          final version = await _command(
            executable,
            arguments,
            token,
            timeout: const Duration(seconds: 15),
          );
          if (version.trim().isEmpty) throw const FormatException('工具版本为空');
          executables[key] = executable;
          versions[key] = version.trim();
        } on EngineSourceBuildCancelled {
          rethrow;
        } catch (error) {
          if (!optional) missing.add('$key 不可用：$error');
        }
      }

      await probe('git', '/usr/bin/git', ['--version']);
      for (final compiler in ['clang', 'clang++']) {
        try {
          final path = (await _command(
            '/usr/bin/xcrun',
            ['--find', compiler],
            token,
            timeout: const Duration(seconds: 15),
          )).trim();
          if (!path.startsWith('/')) throw const FormatException('编译器需要绝对路径');
          await probe(compiler, path, ['--version']);
        } on EngineSourceBuildCancelled {
          rethrow;
        } catch (error) {
          missing.add('$compiler 不可用：$error');
        }
      }
      final requested = cmakePath ?? this.cmakePath;
      final cmake = await _findCmake(requested);
      await probe('cmake', cmake, ['--version']);
      if (!executables.containsKey('cmake')) {
        missing.add('请指定已安装的 CMake 可执行路径；不会自动安装');
      }
      // Probe with the same PATH as the build and pin the resolved launcher.
      // Upstream otherwise invokes ccache by name after CMake discovers it.
      try {
        final path = (await _command(
          '/usr/bin/which',
          ['ccache'],
          token,
          timeout: const Duration(seconds: 15),
        )).trim();
        if (path.startsWith('/') && !path.contains(';')) {
          await probe('ccache', path, ['--version'], optional: true);
        }
      } on EngineSourceBuildCancelled {
        rethrow;
      } on EngineSourceBuildException {
        // A missing optional cache must not prevent compilation.
      }
      return EngineSourceToolchain(executables, versions, missing);
    } finally {
      unlink?.call();
      _tokens.remove(token);
      _operations.remove(done);
      done.complete();
    }
  }

  Future<EngineSourceBuildResult> build(
    EngineSourceBuildRequest request,
    DecisionCancellation cancellation, {
    void Function(EngineSourceBuildProgress)? onProgress,
  }) async {
    if (_closed) throw StateError('源码构建器已关闭');
    if (_building != null) throw StateError('已有源码构建正在执行');
    final token = DecisionCancellation();
    final unlink = cancellation.listen(token.cancel);
    final done = Completer<void>();
    _building = token;
    _tokens.add(token);
    _operations.add(done);
    _logChunks.clear();
    _logLength = 0;
    _logWrites = Future.value();
    _commands.clear();
    _progress = onProgress;
    _SourceBuildPaths? paths;
    try {
      _check(token);
      _emit(EngineSourceBuildPhase.validating);
      final tools = await preflight(
        cmakePath: request.cmakePath,
        cancellation: token,
      );
      if (!tools.available) {
        throw EngineSourceBuildException(tools.missing.join('\n'));
      }
      final root = managedRoot.absolute;
      await _realRoot(root);
      _check(token);
      final rootIdentity = await _directoryIdentity(root);
      final job = await root.createTemp('llama-source-');
      paths = await _SourceBuildPaths.create(root, rootIdentity, job);
      await paths.verifyJob();
      _logFile = File('${job.path}/build.log');
      await _logFile!.create(exclusive: true);
      final logIdentity = await _pathIdentity(_logFile!);
      _logHandle = await _logFile!.open(mode: FileMode.append);
      final initialLog = _logText();
      if (initialLog.isNotEmpty) {
        await _logHandle!.writeString(initialLog);
      }
      final source = paths.source;
      final build = Directory('${job.path}/build');
      _emit(EngineSourceBuildPhase.cloning);
      await paths.verifyJob();
      final objectCache = await _objectCache(
        request.source,
        tools.executables['git']!,
        token,
      );
      await paths.verifyJob();
      // Git accepts an empty destination. Record its identity before handing
      // it to Git so a replacement during cloning can never become our source.
      if (await FileSystemEntity.type(source.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const EngineSourceBuildException('源码克隆目录已存在');
      }
      await source.create();
      final sourceIdentity = await _directoryIdentity(source);
      await _command(tools.executables['git']!, [
        'clone',
        '--no-hardlinks',
        '--progress',
        if (objectCache != null) ...[
          '--reference-if-able',
          objectCache,
          '--dissociate',
        ],
        '--',
        request.source,
        source.path,
      ], token);
      await paths.verifyDirectory(source, sourceIdentity);
      final alternates = File('${source.path}/.git/objects/info/alternates');
      if (await alternates.exists() &&
          (await alternates.readAsString()).trim().isNotEmpty) {
        throw const EngineSourceBuildException('新源码克隆仍依赖旧Git对象库');
      }
      _emit(EngineSourceBuildPhase.checkout);
      await paths.verifyDirectory(source, sourceIdentity);
      String commit;
      try {
        commit = (await _command(tools.executables['git']!, [
          '-C',
          source.path,
          'rev-parse',
          '--verify',
          '${request.ref ?? 'HEAD'}^{commit}',
        ], token)).trim();
      } on EngineSourceBuildException {
        final ref = request.ref;
        if (token.isCancelled ||
            ref == null ||
            ref.startsWith('origin/') ||
            ref.startsWith('refs/') ||
            !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._/-]*$').hasMatch(ref)) {
          rethrow;
        }
        await paths.verifyDirectory(source, sourceIdentity);
        // Clone creates only its default local branch. An explicitly selected
        // ordinary branch may exist solely as refs/remotes/origin/<branch>.
        commit = (await _command(tools.executables['git']!, [
          '-C',
          source.path,
          'rev-parse',
          '--verify',
          'refs/remotes/origin/$ref^{commit}',
        ], token)).trim();
      }
      if (!RegExp(r'^[a-f0-9]{40}$').hasMatch(commit)) {
        throw const EngineSourceBuildException('Git 未返回完整40位 commit');
      }
      await paths.verifyDirectory(source, sourceIdentity);
      await _command(tools.executables['git']!, [
        '-C',
        source.path,
        'checkout',
        '--detach',
        commit,
      ], token);
      await paths.verifyDirectory(source, sourceIdentity);
      await _command(tools.executables['git']!, [
        '-C',
        source.path,
        'submodule',
        'update',
        '--init',
        '--recursive',
      ], token);
      final git = tools.executables['git']!;
      final refs = await _checkoutRefs(git, source, token);
      final configure = [
        '-S',
        source.path,
        '-B',
        build.path,
        '-DCMAKE_BUILD_TYPE=Release',
        '-DCMAKE_OSX_ARCHITECTURES=arm64',
        '-DLLAMA_BUILD_SERVER=ON',
        '-DGGML_METAL=ON',
        '-DGGML_METAL_EMBED_LIBRARY=ON',
        if (tools.executables['ccache'] case final cache?) ...[
          '-DCMAKE_C_COMPILER_LAUNCHER=$cache',
          '-DCMAKE_CXX_COMPILER_LAUNCHER=$cache',
        ] else
          '-DGGML_CCACHE=OFF',
        '-DCMAKE_C_COMPILER=${tools.executables['clang']}',
        '-DCMAKE_CXX_COMPILER=${tools.executables['clang++']}',
      ];
      _emit(EngineSourceBuildPhase.configuring);
      await paths.verifyDirectory(source, sourceIdentity);
      if (await FileSystemEntity.type(build.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw _buildError('任务的编译目录已存在');
      }
      await build.create();
      final buildIdentity = await _directoryIdentity(build);
      await _command(tools.executables['cmake']!, configure, token);
      _emit(EngineSourceBuildPhase.building);
      await paths.verifyDirectory(source, sourceIdentity);
      await paths.verifyDirectory(build, buildIdentity);
      await _command(
        tools.executables['cmake']!,
        [
          '--build',
          build.path,
          '--config',
          'Release',
          '--target',
          request.target,
          '--parallel',
          '${min(8, Platform.numberOfProcessors)}',
        ],
        token,
        timeout: const Duration(hours: 1),
      );
      _check(token);
      _emit(EngineSourceBuildPhase.inspecting);
      _check(token);
      await paths.verifyDirectory(build, buildIdentity);
      final staged = await paths.stageSource(sourceIdentity);
      var deletionStarted = false;
      try {
        final result = await _inspectAndRecord(
          request,
          token,
          tools,
          paths,
          staged,
          sourceIdentity,
          build,
          commit,
          refs,
          objectCache,
          configure,
          logIdentity,
        );
        _check(token);
        await paths.verifyStaged(staged, sourceIdentity);
        deletionStarted = true;
        try {
          // dart:io recursive deletion unlinks directory entries that are
          // symbolic links instead of descending through their targets.
          await staged.delete(recursive: true);
          await paths.verifyJob();
          if (await FileSystemEntity.type(staged.path, followLinks: false) !=
                  FileSystemEntityType.notFound ||
              await FileSystemEntity.type(source.path, followLinks: false) !=
                  FileSystemEntityType.notFound) {
            throw const EngineSourceBuildException('源码路径发生变化');
          }
        } catch (error) {
          throw EngineSourceBuildException(
            '构建完成，但源码清理失败：$error',
            logPath: _logFile?.path,
          );
        }
        if (token.isCancelled || _closed) {
          throw const EngineSourceBuildCancelled('源码清理已完成，引擎登记已取消');
        }
        _emit(EngineSourceBuildPhase.complete);
        return result;
      } catch (error, stack) {
        if (!deletionStarted) {
          try {
            await paths.restoreSource(staged, sourceIdentity);
          } catch (restoreError) {
            Error.throwWithStackTrace(
              _withDiagnostic(error, '源码目录恢复失败：$restoreError'),
              stack,
            );
          }
        }
        rethrow;
      }
    } catch (error, stack) {
      _emit(
        error is EngineSourceBuildCancelled
            ? EngineSourceBuildPhase.cancelled
            : EngineSourceBuildPhase.failed,
      );
      try {
        if (paths != null) {
          await paths.verifyJob();
          await _closeLog();
          await paths.verifyJob();
          final failureFile = File('${paths.job.path}/failure.json');
          await failureFile.create(exclusive: true);
          await failureFile.writeAsString(
            jsonEncode({
              'error': error.toString(),
              'commands': _commands,
              'log_path': _logFile?.path,
            }),
            flush: true,
          );
          final buildDir = Directory('${paths.job.path}/build');
          if (await FileSystemEntity.type(buildDir.path, followLinks: false) ==
              FileSystemEntityType.directory) {
            try {
              await buildDir.delete(recursive: true);
            } on FileSystemException {
              // Best-effort cleanup of failed/cancelled build artifacts.
            }
          }
        }
      } catch (recordError) {
        Error.throwWithStackTrace(
          _withDiagnostic(error, '失败记录写入失败：$recordError'),
          stack,
        );
      }
      rethrow;
    } finally {
      _emitTimer?.cancel();
      _emitTimer = null;
      _hasPendingEmit = false;
      try {
        await _closeLog();
      } finally {
        _logHandle = null;
        _logFile = null;
        _progress = null;
        unlink();
        _tokens.remove(token);
        _operations.remove(done);
        _building = null;
        done.complete();
      }
    }
  }

  EngineSourceBuildException _buildError(String message) =>
      EngineSourceBuildException(message, logPath: _logFile?.path);

  Object _withDiagnostic(Object error, String diagnostic) =>
      error is EngineSourceBuildCancelled
      ? EngineSourceBuildCancelled(
          [error.diagnostic, diagnostic].whereType<String>().join('；'),
        )
      : EngineSourceBuildException(
          '$error；$diagnostic',
          exitCode: error is EngineSourceBuildException ? error.exitCode : null,
          logPath: _logFile?.path,
        );

  Future<EngineSourceBuildResult> _inspectAndRecord(
    EngineSourceBuildRequest request,
    DecisionCancellation token,
    EngineSourceToolchain tools,
    _SourceBuildPaths paths,
    Directory staged,
    String sourceIdentity,
    Directory build,
    String commit,
    String refs,
    String? objectCache,
    List<String> configure,
    String logIdentity,
  ) async {
    final bin = Directory('${build.path}/bin');
    final binIdentity = await _directoryIdentity(bin);
    final executable = File('${build.path}/bin/${request.target}');
    if (await FileSystemEntity.type(executable.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw EngineSourceBuildException('构建未生成 build/bin/${request.target}');
    }
    final binaryIdentity = await _pathIdentity(executable);
    await _verifyArm64(executable.path, token);
    final runtime = await _inspectRuntimeFiles(bin, token);
    final cacheFile = File('${build.path}/CMakeCache.txt');
    if (await FileSystemEntity.type(cacheFile.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw _buildError('无法读取构建任务的 CMakeCache.txt');
    }
    final cmakeCache = await cacheFile.readAsLines();
    if (!cmakeCache.contains('GGML_METAL:BOOL=ON')) {
      throw _buildError('无法确认构建已启用 Metal，已保留源码');
    }
    if (!runtime.hashes.containsKey('default.metallib') &&
        (!cmakeCache.contains('GGML_METAL_EMBED_LIBRARY:BOOL=ON') ||
            !await _hasEmbeddedMetal([
              executable.path,
              ...runtime.libraries,
            ], token))) {
      throw _buildError('无法确认构建产物内嵌非空 Metal 库或带有 default.metallib，已保留源码');
    }
    final inspection = _BuildInspectionIO(this, token);
    final installation = request.family == EngineFamily.llamaCppOmni
        ? await inspectLinkedOmni(executable, inspection)
        : await inspectLinkedLlama(executable, inspection);
    if (inspection.probeFailure case final error?) throw error;
    _check(token);
    final hash = await sha256FileInIsolate(executable.path);
    await paths.verifyStaged(staged, sourceIdentity);
    await _verifyUnchangedCheckout(
      tools.executables['git']!,
      staged,
      commit,
      refs,
      token,
    );
    final provenance = <String, Object?>{
      'source': request.source,
      'requested_ref': request.ref,
      'target': request.target,
      'family': request.family.name,
      'supports_systemone': request.supportsSystemone,
      'object_cache': objectCache,
      'commit': commit,
      'platform': 'macOS arm64',
      'name': request.name,
      'checkout': paths.source.path,
      'build_directory': build.path,
      'executable': executable.path,
      'binary_sha256': hash,
      'runtime_sha256': runtime.hashes,
      'binary_version': installation.version,
      'toolchain': tools.toJson(),
      'configure_arguments': configure,
      'commands': List<Map<String, Object?>>.of(_commands),
      'log_path': _logFile!.path,
    };
    await _closeLog();
    _check(token);
    await paths.verifyStaged(staged, sourceIdentity);
    if (await _directoryIdentity(bin) != binIdentity ||
        await _pathIdentity(executable) != binaryIdentity) {
      throw _buildError('构建产物路径发生变化');
    }
    if (await _pathIdentity(_logFile!) != logIdentity) {
      throw _buildError('构建日志路径发生变化');
    }
    final receiptFile = File('${paths.job.path}/build-receipt.json');
    await receiptFile.create(exclusive: true);
    await receiptFile.writeAsString(jsonEncode(provenance), flush: true);
    return EngineSourceBuildResult(
      executablePath: executable.path,
      buildDirectory: build,
      checkoutDirectory: paths.source,
      commit: commit,
      logPath: _logFile!.path,
      installation: installation,
      provenance: provenance,
    );
  }

  Future<String> _checkoutRefs(
    String git,
    Directory source,
    DecisionCancellation token,
  ) => _command(git, [
    '-C',
    source.path,
    'for-each-ref',
    '--format=%(refname) %(objectname)',
  ], token);

  Future<void> _verifyUnchangedCheckout(
    String git,
    Directory source,
    String commit,
    String refs,
    DecisionCancellation token,
  ) async {
    final head = await _command(git, [
      '-C',
      source.path,
      'rev-parse',
      '--verify',
      'HEAD^{commit}',
    ], token);
    if (head.trim() != commit ||
        await _checkoutRefs(git, source, token) != refs) {
      throw _buildError('源码克隆的 Git 引用发生变化，已保留源码');
    }
    const status = [
      '--no-optional-locks',
      'status',
      '--porcelain=v1',
      '--untracked-files=all',
      '--ignored=matching',
      '--ignore-submodules=untracked',
      '-z',
    ];
    final worktree = await _command(
      git,
      ['-C', source.path, ...status],
      token,
      logOutput: false,
    );
    final submodules = await _command(
      git,
      [
        '-C',
        source.path,
        'submodule',
        'foreach',
        '--quiet',
        '--recursive',
        'git ${status.join(' ')}',
      ],
      token,
      logOutput: false,
    );
    if ('$worktree$submodules'.split('\u0000').any((entry) {
      if (entry.isEmpty) return false;
      final untracked = entry.startsWith('?? ') || entry.startsWith('!! ');
      return !untracked || entry.substring(3).split('/').last != '.DS_Store';
    })) {
      throw _buildError('源码克隆含新增或修改的文件，已保留源码');
    }
  }

  Future<({Map<String, String> hashes, Set<String> libraries})>
  _inspectRuntimeFiles(Directory bin, DecisionCancellation token) async {
    final hashes = <String, String>{};
    final canonicalHashes = <String, String>{};
    final inspectedLibraries = <String>{};
    await for (final entry in bin.list(recursive: true, followLinks: false)) {
      _check(token);
      final isLibrary = entry.path.endsWith('.dylib');
      final isMetal = entry.path.endsWith('.metallib');
      if (entry is! Link && !isLibrary && !isMetal) continue;
      final String canonical;
      try {
        canonical = await entry.resolveSymbolicLinks();
      } on FileSystemException {
        throw _buildError('构建运行依赖路径失效：${entry.path}');
      }
      if (!canonical.startsWith('${bin.path}/') ||
          ((isLibrary || isMetal) && !await File(canonical).exists())) {
        throw _buildError('构建运行依赖路径越界或失效：${entry.path}');
      }
      final cached = canonicalHashes[canonical];
      if (isLibrary && inspectedLibraries.add(canonical)) {
        await _verifyArm64(canonical, token);
      }
      if (isMetal) {
        final prefix = await File(canonical)
            .openRead(0, 4)
            .fold<List<int>>([], (bytes, chunk) => bytes..addAll(chunk));
        if (ascii.decode(prefix, allowInvalid: true) != 'MTLB') {
          throw _buildError('构建产物不是有效的 Metal 库：${entry.path}');
        }
      }
      if (isLibrary || isMetal) {
        final hash = cached ?? await sha256FileInIsolate(canonical);
        canonicalHashes[canonical] = hash;
        hashes[entry.path.substring(bin.path.length + 1)] = hash;
      }
    }
    return (hashes: hashes, libraries: inspectedLibraries);
  }

  Future<bool> _hasEmbeddedMetal(
    Iterable<String> artifacts,
    DecisionCancellation token,
  ) async {
    // Older llama.cpp builds use one blob, while newer builds suffix the
    // symbol with a library or kernel name. Both must define a data range.
    final symbol = RegExp(
      r'^([0-9a-fA-F]+)\s+[DdRrSs]\s+(_ggml_metallib(?:_[A-Za-z0-9_]+)?)_(start|end)$',
    );
    for (final artifact in artifacts) {
      final result = await _commandResult(
        '/usr/bin/nm',
        ['-n', '-U', artifact],
        token,
        timeout: const Duration(seconds: 30),
        logOutput: false,
      );
      if (result.exitCode != 0) continue;
      final starts = <String, int>{};
      for (final line in const LineSplitter().convert(result.stdout)) {
        final match = symbol.firstMatch(line.trim());
        if (match == null) continue;
        final address = int.tryParse(match[1]!, radix: 16);
        if (address == null) continue;
        final name = match[2]!;
        if (match[3] == 'start') {
          starts[name] = address;
        } else if (starts[name] case final int start when address > start) {
          return true;
        }
      }
    }
    return false;
  }

  Future<void> _verifyArm64(String path, DecisionCancellation token) async {
    final architectures = await _command('/usr/bin/lipo', [
      '-archs',
      path,
    ], token);
    if (architectures.trim() != 'arm64') {
      throw _buildError('构建产物需要仅包含 macOS arm64：$path');
    }
  }

  Future<void> _closeLog() async {
    final log = _logHandle;
    if (log == null) return;
    _logHandle = null;
    try {
      await _logWrites;
      await log.flush();
    } finally {
      await log.close();
    }
  }

  Future<String?> _objectCache(
    String origin,
    String git,
    DecisionCancellation token,
  ) async {
    String identity(String value) => value.startsWith('https://github.com/')
        ? value
              .replaceFirst(RegExp(r'/?$'), '')
              .replaceFirst(RegExp(r'\.git$'), '')
        : value;
    await for (final entry in managedRoot.list(followLinks: false)) {
      _check(token);
      if (entry is! Directory ||
          !entry.path.split('/').last.startsWith('llama-source-')) {
        continue;
      }
      final source = Directory('${entry.path}/source');
      if (await FileSystemEntity.type(source.path, followLinks: false) !=
              FileSystemEntityType.directory ||
          await FileSystemEntity.type(
                '${source.path}/.git',
                followLinks: false,
              ) !=
              FileSystemEntityType.directory ||
          await FileSystemEntity.type(
                '${source.path}/.git/objects',
                followLinks: false,
              ) !=
              FileSystemEntityType.directory ||
          await FileSystemEntity.type(
                '${source.path}/.git/HEAD',
                followLinks: false,
              ) !=
              FileSystemEntityType.file) {
        continue;
      }
      try {
        final remote = await _commandResult(
          git,
          ['-C', source.path, 'remote', 'get-url', 'origin'],
          token,
          logOutput: false,
        );
        if (remote.exitCode == 0 &&
            identity(remote.stdout.trim()) == identity(origin)) {
          return source.path;
        }
      } on EngineSourceBuildCancelled {
        rethrow;
      } on EngineSourceBuildException {
        continue;
      }
    }
    return null;
  }

  Future<String> _command(
    String executable,
    List<String> args,
    DecisionCancellation token, {
    Duration timeout = const Duration(minutes: 15),
    bool logOutput = true,
  }) async {
    final result = await _commandResult(
      executable,
      args,
      token,
      timeout: timeout,
      logOutput: logOutput,
    );
    if (result.exitCode != 0) {
      throw EngineSourceBuildException(
        '命令失败 (${result.exitCode})：${result.stderr}${result.stdout}',
        exitCode: result.exitCode,
        logPath: _logFile?.path,
      );
    }
    return result.stdout;
  }

  Future<String> _workingDirectory() async =>
      await managedRoot.exists() ? managedRoot.path : Directory.systemTemp.path;

  Future<EngineCommandResult> _commandResult(
    String executable,
    List<String> args,
    DecisionCancellation token, {
    Duration timeout = const Duration(minutes: 15),
    bool logOutput = true,
  }) async {
    _check(token);
    final child = await io.start(
      executable,
      args,
      workingDirectory: await _workingDirectory(),
    );
    _children.add(child);
    final release = token.listen(() {
      try {
        child.killGroup(ProcessSignal.sigterm);
      } catch (_) {
        /* _stop preserves cleanup errors. */
      }
    });
    final out = StringBuffer();
    final err = StringBuffer();
    Future<void> read(Stream<List<int>> stream, StringBuffer buffer) async {
      await for (final text in stream.transform(
        const Utf8Decoder(allowMalformed: true),
      )) {
        buffer.write(text);
        if (logOutput) {
          _appendLog(text);
          _emit(_phase, immediate: false);
          if (_logHandle case final log?) {
            _logWrites = _logWrites.then((_) async {
              await log.writeString(text);
            });
            await _logWrites;
          }
        }
      }
    }

    final stdout = read(child.stdout, out);
    final stderr = read(child.stderr, err);
    try {
      final result = await Future.any<Object>([
        child.exited,
        token.whenCancelled.then((_) => const EngineSourceBuildCancelled()),
      ]).timeout(timeout);
      if (result is EngineSourceBuildCancelled) throw result;
      if (child.groupAlive) {
        final grace = Stopwatch()..start();
        while (child.groupAlive &&
            grace.elapsed < const Duration(milliseconds: 250)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        if (child.groupAlive) {
          throw const EngineSourceBuildException('构建命令退出后仍有自有子进程');
        }
      }
      await Future.wait([stdout, stderr]);
      if (_hasPendingEmit) _emit(_phase);
      _commands.add({
        'executable': executable,
        'arguments': List.of(args),
        'pid': child.pid,
        'exit_code': result,
      });
      _check(token);
      return EngineCommandResult(result as int, out.toString(), err.toString());
    } catch (error) {
      try {
        await _stop(child);
      } catch (cleanup) {
        throw EngineSourceBuildException(
          '$error；构建进程收尾失败：$cleanup',
          logPath: _logFile?.path,
        );
      }
      await Future.wait([stdout, stderr])
          .timeout(const Duration(seconds: 2), onTimeout: () => const []);
      rethrow;
    } finally {
      release();
      if (!child.groupAlive) _children.remove(child);
    }
  }

  Future<void> _stop(EngineSourceProcess child) async {
    if (child.groupAlive) child.killGroup(ProcessSignal.sigterm);
    try {
      await child.exited.timeout(const Duration(seconds: 5));
    } on TimeoutException {
      child.killGroup(ProcessSignal.sigkill);
      await child.exited.timeout(const Duration(seconds: 5));
    }
    final watch = Stopwatch()..start();
    while (child.groupAlive && watch.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    if (child.groupAlive) {
      child.killGroup(ProcessSignal.sigkill);
      final forced = Stopwatch()..start();
      while (child.groupAlive && forced.elapsed < const Duration(seconds: 5)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      if (child.groupAlive) {
        throw const EngineSourceBuildException('自有构建进程组尚未完全退出');
      }
    }
  }

  void _check(DecisionCancellation token) {
    if (token.isCancelled || _closed) throw const EngineSourceBuildCancelled();
  }

  void _appendLog(String text) {
    if (text.isEmpty) return;
    _logChunks.add(text);
    _logLength += text.length;
    while (_logLength > _maxLogChars && _logChunks.isNotEmpty) {
      final excess = _logLength - _maxLogChars;
      final head = _logChunks.first;
      if (head.length <= excess) {
        _logChunks.removeAt(0);
        _logLength -= head.length;
      } else {
        _logChunks[0] = head.substring(excess);
        _logLength -= excess;
      }
    }
  }

  String _logText() => _logChunks.join();

  void _emit(EngineSourceBuildPhase phase, {bool immediate = true}) {
    final now = DateTime.now();
    final changed = phase != _phase;
    _phase = phase;
    if (!immediate &&
        !changed &&
        _lastEmit != null &&
        now.difference(_lastEmit!) < const Duration(milliseconds: 100)) {
      _hasPendingEmit = true;
      final remaining =
          const Duration(milliseconds: 100) - now.difference(_lastEmit!);
      _emitTimer ??= Timer(remaining, () => _emit(_phase));
      return;
    }
    _emitTimer?.cancel();
    _emitTimer = null;
    _hasPendingEmit = false;
    _lastEmit = now;
    final event = EngineSourceBuildProgress(phase, _logText());
    _progress?.call(event);
    if (!_changes.isClosed) _changes.add(event);
  }

  Future<void> removeManagedBuildDirectory(
    Map<String, Object?>? provenance,
  ) async {
    final buildPath = provenance?['build_directory'];
    if (buildPath is! String || buildPath.isEmpty) return;
    final buildDir = Directory(buildPath);
    if (buildDir.uri.pathSegments.where((s) => s.isNotEmpty).lastOrNull !=
        'build') {
      return;
    }
    final jobDir = buildDir.parent;
    final jobName = jobDir.uri.pathSegments
        .where((s) => s.isNotEmpty)
        .lastOrNull;
    if (jobName == null || !jobName.startsWith('llama-source-')) return;
    if (await FileSystemEntity.type(jobDir.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    final String rootCanonical;
    final String jobCanonical;
    try {
      rootCanonical = await managedRoot.resolveSymbolicLinks();
      jobCanonical = await jobDir.resolveSymbolicLinks();
    } on PathNotFoundException {
      return;
    }
    if (jobCanonical != '$rootCanonical/$jobName') return;
    try {
      await jobDir.delete(recursive: true);
    } on PathNotFoundException {
      // Already removed.
    }
  }

  Future<void> close() {
    if (_closing != null) return _closing!;
    final operation = _close();
    _closing = operation;
    unawaited(
      operation.then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {
          if (identical(_closing, operation)) _closing = null;
        },
      ),
    );
    return operation;
  }

  Future<void> _close() async {
    _closed = true;
    _emitTimer?.cancel();
    _emitTimer = null;
    _hasPendingEmit = false;
    for (final token in _tokens.toList()) {
      token.cancel();
    }
    await Future.wait(_operations.map((done) => done.future).toList());
    for (final child in _children.toList()) {
      await _stop(child);
      if (!child.groupAlive) _children.remove(child);
    }
    if (_ownsIO) {
      await (io as NativeEngineSourceProcessIO).close();
    }
    await _changes.close();
  }
}

Future<String> _findCmake(String? requested) async {
  if (requested != null && requested != 'cmake') return requested;
  final paths = [
    for (final folder in (Platform.environment['PATH'] ?? '').split(':'))
      if (folder.isNotEmpty) '$folder/cmake',
    '/opt/homebrew/bin/cmake',
    '/usr/local/bin/cmake',
    '/Applications/CMake.app/Contents/bin/cmake',
  ];
  for (final path in paths) {
    if (await File(path).exists()) return path;
  }
  return 'cmake';
}

Future<void> _realRoot(Directory root) async {
  final parent = root.absolute.parent;
  if (parent.path != root.absolute.path) await _realRoot(parent);
  final type = await FileSystemEntity.type(root.path, followLinks: false);
  if (type == FileSystemEntityType.notFound) {
    await root.create();
  } else if (type != FileSystemEntityType.directory) {
    throw const EngineSourceBuildException('受管源码目录不能是符号链接或外部文件');
  }
}

Future<String> _pathIdentity(FileSystemEntity entity) async {
  final identity = await statFileIdentity(entity.path, followLinks: false);
  if (identity == null || identity.device == null || identity.inode == null) {
    throw EngineSourceBuildException('无法确认路径身份：${entity.path}');
  }
  return '${identity.device}:${identity.inode}';
}

Future<String> _directoryIdentity(Directory directory) async {
  if (await FileSystemEntity.type(directory.path, followLinks: false) !=
          FileSystemEntityType.directory ||
      await directory.resolveSymbolicLinks() != directory.path) {
    throw EngineSourceBuildException('受管构建目录路径发生变化：${directory.path}');
  }
  return _pathIdentity(directory);
}

class _SourceBuildPaths {
  _SourceBuildPaths._(this.root, this.rootIdentity, this.job, this.jobIdentity)
    : source = Directory('${job.path}/source');

  static Future<_SourceBuildPaths> create(
    Directory root,
    String rootIdentity,
    Directory job,
  ) async => _SourceBuildPaths._(
    root,
    rootIdentity,
    job,
    await _directoryIdentity(job),
  );

  final Directory root;
  final String rootIdentity;
  final Directory job;
  final String jobIdentity;
  final Directory source;

  Future<void> verifyJob() async {
    if (await _directoryIdentity(root) != rootIdentity ||
        await _directoryIdentity(job) != jobIdentity) {
      throw const EngineSourceBuildException('受管根或构建任务目录的身份发生变化');
    }
  }

  Future<void> verifyDirectory(Directory directory, String identity) async {
    await verifyJob();
    if (await _directoryIdentity(directory) != identity) {
      throw EngineSourceBuildException('受管目录的身份发生变化：${directory.path}');
    }
  }

  Future<Directory> stageSource(String identity) async {
    await verifyDirectory(source, identity);
    final staged = Directory('${job.path}/.source-cleanup');
    await _requireAbsent(staged);
    return source.rename(staged.path);
  }

  Future<void> restoreSource(Directory staged, String identity) async {
    await verifyStaged(staged, identity);
    await staged.rename(source.path);
  }

  Future<void> verifyStaged(Directory staged, String identity) async {
    await verifyDirectory(staged, identity);
    await _requireAbsent(source);
  }

  Future<void> _requireAbsent(Directory directory) async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw EngineSourceBuildException('源码路径已被占用：${directory.path}');
    }
  }
}

class _BuildInspectionIO implements EngineProcessIO {
  _BuildInspectionIO(this.builder, this.cancellation);
  final EngineSourceBuilder builder;
  final DecisionCancellation cancellation;
  Object? probeFailure;
  @override
  Future<EngineChild> start(String executable, List<String> arguments) =>
      throw UnsupportedError('仅用于构建产物核验');
  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    try {
      final result = await builder._commandResult(
        executable,
        arguments,
        cancellation,
        timeout: timeout,
      );
      if ((executable.endsWith('/llama-server') ||
              executable.endsWith('/${OmniDefaults.binaryName}')) &&
          result.exitCode != 0) {
        probeFailure ??= EngineSourceBuildException(
          '构建产物探测失败 (${result.exitCode})：${result.stderr}${result.stdout}',
          exitCode: result.exitCode,
          logPath: builder._logFile?.path,
        );
      }
      return result;
    } catch (error) {
      // The shared linked-engine inspector permits failed metadata probes.
      // Removing a checkout requires successful execution of the new binary.
      probeFailure ??= error;
      rethrow;
    }
  }
}
