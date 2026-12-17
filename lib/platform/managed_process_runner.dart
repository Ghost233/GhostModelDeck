import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../engines/engine_runtime.dart';

class ManagedProcessCancelled implements Exception {
  const ManagedProcessCancelled([this.message = '子进程已取消']);
  final String message;

  @override
  String toString() => message;
}

class ManagedProcessOutputLimitExceeded implements Exception {
  const ManagedProcessOutputLimitExceeded(this.streamName, this.maxBytes);
  final String streamName;
  final int maxBytes;

  @override
  String toString() => '$streamName 输出超过 $maxBytes 字节上限';
}

enum OutputOverflowPolicy { truncateTail, truncateHead, fail }

class ManagedProcessResult {
  const ManagedProcessResult({
    required this.pid,
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.stdoutTruncated = false,
    this.stderrTruncated = false,
  });

  final int pid;
  final int exitCode;
  final String stdout;
  final String stderr;
  final bool stdoutTruncated;
  final bool stderrTruncated;
}

class ManagedProcessHandle {
  ManagedProcessHandle(
    this.process, {
    required Map<String, String> environment,
    this.ownsProcessGroup = false,
  }) : environment = Map<String, String>.unmodifiable(environment);

  final Process process;
  final Map<String, String> environment;
  final bool ownsProcessGroup;

  int get pid => process.pid;
  Future<int> get exitCode => process.exitCode;
  Stream<List<int>> get stdout => process.stdout;
  Stream<List<int>> get stderr => process.stderr;
  IOSink get stdin => process.stdin;

  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      process.kill(signal);
}

typedef ManagedProcessStarter =
    Future<
      ({
        int pid,
        Future<int> exitCode,
        Stream<List<int>> stdout,
        Stream<List<int>> stderr,
        IOSink? stdin,
        bool Function(ProcessSignal signal) kill,
      })
    >
    Function();

class OwnedProcessGroupRegistry {
  final _groups = <int>{};

  void track(int pid) => _groups.add(pid);

  bool contains(int pid) => _groups.contains(pid);

  void forget(int pid) => _groups.remove(pid);

  Future<bool> isAlive(
    int ownedParentPid, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (!_groups.contains(ownedParentPid)) {
      throw StateError('不是本模块创建的Splash进程组：$ownedParentPid');
    }
    final result = await runManagedProcess(
      '/bin/kill',
      ['-0', '--', '-$ownedParentPid'],
      timeout: timeout,
      includeParentEnvironment: false,
      environment: restrictedEngineEnvironment(),
    );
    if (result.exitCode == 0) return true;
    final lower = result.stderr.toLowerCase();
    if (lower.contains('no such process') || lower.contains('esrch')) {
      _groups.remove(ownedParentPid);
      return false;
    }
    throw StateError('无法确认Splash进程组状态：${result.stderr.trim()}');
  }

  Future<void> signal(
    int ownedParentPid,
    ProcessSignal signal, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (!_groups.contains(ownedParentPid)) {
      throw StateError('不是本模块创建的Splash进程组：$ownedParentPid');
    }
    final result = await runManagedProcess(
      '/bin/kill',
      ['-${signal.signalNumber}', '--', '-$ownedParentPid'],
      timeout: timeout,
      includeParentEnvironment: false,
      environment: restrictedEngineEnvironment(),
    );
    if (result.exitCode == 0) return;
    final lower = result.stderr.toLowerCase();
    if (lower.contains('no such process') || lower.contains('esrch')) {
      return;
    }
    throw StateError('无法向Splash进程组发送${signal.name}：${result.stderr.trim()}');
  }
}

Map<String, String> restrictedEngineEnvironment([Map<String, String>? extra]) =>
    {
      'PATH': '/usr/bin:/bin:/usr/sbin:/sbin',
      'HOME': ?Platform.environment['HOME'],
      'TMPDIR': ?Platform.environment['TMPDIR'],
      ...?extra,
    };

List<String> wrapPythonInNewSession(
  List<String> pythonArgs, {
  String headerComment = '',
  List<String> bootstrapFlags = const ['-I', '-B'],
}) => [
  ...bootstrapFlags,
  '-c',
  '${headerComment}import os,sys;os.setsid();os.execv(sys.executable,[sys.executable,*sys.argv[1:]])',
  ...pythonArgs,
];

bool isAddressInUseLog(String text) {
  final lower = text.toLowerCase();
  return lower.contains('address already in use') ||
      lower.contains('eaddrinuse');
}

Future<bool> isProcessDead(
  int targetPid, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  try {
    final result = await runManagedProcess(
      '/bin/kill',
      ['-0', '$targetPid'],
      timeout: timeout,
      includeParentEnvironment: false,
      environment: restrictedEngineEnvironment(),
    );
    if (result.exitCode == 0) return false;
    final combined = '${result.stderr}\n${result.stdout}';
    return combined.contains('No such process') || combined.contains('ESRCH');
  } on Object {
    return false;
  }
}

({
  Future<({String text, bool truncated})> future,
  Future<void> Function() cancel,
})
_startBoundedTextDrain(
  Stream<List<int>> stream, {
  int maxBytes = 8 * 1024 * 1024,
  bool allowMalformed = true,
  OutputOverflowPolicy overflow = OutputOverflowPolicy.truncateTail,
  String streamName = 'output',
}) {
  final builder = BytesBuilder(copy: false);
  var totalBytes = 0;
  var truncated = false;
  final completer = Completer<({String text, bool truncated})>();
  late final StreamSubscription<List<int>> subscription;

  void finish() {
    if (completer.isCompleted) return;
    try {
      final bytes = builder.takeBytes();
      final text = Utf8Decoder(allowMalformed: allowMalformed).convert(bytes);
      completer.complete((text: text, truncated: truncated));
    } catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
    }
  }

  subscription = stream.listen(
    (chunk) {
      if (completer.isCompleted) return;
      if (chunk.isEmpty) return;
      totalBytes += chunk.length;
      if (maxBytes <= 0) {
        if (overflow == OutputOverflowPolicy.fail) {
          unawaited(subscription.cancel());
          completer.completeError(
            ManagedProcessOutputLimitExceeded(streamName, maxBytes),
          );
          return;
        }
        truncated = true;
        return;
      }
      if (overflow == OutputOverflowPolicy.truncateTail) {
        final remaining = maxBytes - builder.length;
        if (remaining <= 0) {
          truncated = true;
          return;
        }
        if (chunk.length <= remaining) {
          builder.add(chunk);
        } else {
          builder.add(chunk.sublist(0, remaining));
          truncated = true;
        }
      } else if (overflow == OutputOverflowPolicy.truncateHead) {
        if (chunk.length >= maxBytes) {
          builder.clear();
          builder.add(chunk.sublist(chunk.length - maxBytes));
          truncated = true;
        } else if (builder.length + chunk.length > maxBytes) {
          final current = builder.takeBytes();
          final keep = maxBytes - chunk.length;
          builder.add(current.sublist(current.length - keep));
          builder.add(chunk);
          truncated = true;
        } else {
          builder.add(chunk);
        }
      } else {
        if (totalBytes > maxBytes) {
          unawaited(subscription.cancel());
          completer.completeError(
            ManagedProcessOutputLimitExceeded(streamName, maxBytes),
          );
          return;
        }
        builder.add(chunk);
      }
    },
    onError: (Object error, StackTrace stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    },
    onDone: finish,
    cancelOnError: true,
  );

  return (
    future: completer.future,
    cancel: () async {
      await subscription.cancel();
      finish();
    },
  );
}

Future<({String text, bool truncated})> drainBoundedTextStream(
  Stream<List<int>> stream, {
  int maxBytes = 8 * 1024 * 1024,
  bool allowMalformed = true,
  OutputOverflowPolicy overflow = OutputOverflowPolicy.truncateTail,
  String streamName = 'output',
}) => _startBoundedTextDrain(
  stream,
  maxBytes: maxBytes,
  allowMalformed: allowMalformed,
  overflow: overflow,
  streamName: streamName,
).future;

Future<bool> terminateProcess({
  required Future<int> exitCode,
  required FutureOr<void> Function(ProcessSignal signal) sendSignal,
  Duration gracePeriod = const Duration(seconds: 5),
  Duration? killTimeout = const Duration(seconds: 5),
  bool rethrowSignalErrors = false,
}) async {
  if (gracePeriod > Duration.zero) {
    if (rethrowSignalErrors) {
      await sendSignal(ProcessSignal.sigterm);
      try {
        await exitCode.timeout(gracePeriod);
        return true;
      } on TimeoutException {
        // Escalate to SIGKILL below.
      }
    } else {
      try {
        await sendSignal(ProcessSignal.sigterm);
        await exitCode.timeout(gracePeriod);
        return true;
      } on TimeoutException {
        // Escalate to SIGKILL below.
      } on Object {
        // Best-effort escalation to SIGKILL if SIGTERM delivery or wait failed.
      }
    }
  }
  if (rethrowSignalErrors) {
    await sendSignal(ProcessSignal.sigkill);
  } else {
    try {
      await sendSignal(ProcessSignal.sigkill);
    } on Object {
      // Process may have exited concurrently.
    }
  }
  if (killTimeout == null) {
    try {
      await exitCode;
      return true;
    } on Object {
      return false;
    }
  }
  try {
    await exitCode.timeout(killTimeout);
    return true;
  } on TimeoutException {
    return false;
  } on Object {
    return false;
  }
}

Future<ManagedProcessHandle> startManagedProcess(
  String executable,
  List<String> arguments, {
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment = false,
  bool runInShell = false,
  bool ownsProcessGroup = false,
}) async {
  final effectiveEnv = environment == null
      ? const <String, String>{}
      : Map<String, String>.from(environment);
  final process = await Process.start(
    executable,
    arguments,
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: includeParentEnvironment,
    runInShell: runInShell,
  );
  return ManagedProcessHandle(
    process,
    environment: effectiveEnv,
    ownsProcessGroup: ownsProcessGroup,
  );
}

Future<ManagedProcessResult> runManagedProcess(
  String executable,
  List<String> arguments, {
  required Duration timeout,
  String? workingDirectory,
  Map<String, String>? environment,
  bool includeParentEnvironment = false,
  bool runInShell = false,
  String? stdinText,
  DecisionCancellation? cancellation,
  Duration gracePeriod = const Duration(seconds: 2),
  Duration? killTimeout = const Duration(seconds: 5),
  Duration drainTimeout = const Duration(seconds: 2),
  int maxOutputBytes = 16 * 1024 * 1024,
  OutputOverflowPolicy overflow = OutputOverflowPolicy.truncateTail,
  bool allowMalformedUtf8 = true,
  FutureOr<void> Function(int pid, ProcessSignal signal)? signalProcess,
}) => runManagedProcessWithStarter(
  () async {
    final handle = await startManagedProcess(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: environment,
      includeParentEnvironment: includeParentEnvironment,
      runInShell: runInShell,
    );
    return (
      pid: handle.pid,
      exitCode: handle.exitCode,
      stdout: handle.stdout,
      stderr: handle.stderr,
      stdin: handle.stdin,
      kill: handle.kill,
    );
  },
  timeout: timeout,
  stdinText: stdinText,
  cancellation: cancellation,
  gracePeriod: gracePeriod,
  killTimeout: killTimeout,
  drainTimeout: drainTimeout,
  maxOutputBytes: maxOutputBytes,
  overflow: overflow,
  allowMalformedUtf8: allowMalformedUtf8,
  signalProcess: signalProcess,
);

Future<ManagedProcessResult> runManagedProcessWithStarter(
  ManagedProcessStarter start, {
  required Duration timeout,
  String? stdinText,
  DecisionCancellation? cancellation,
  Duration gracePeriod = const Duration(seconds: 2),
  Duration? killTimeout = const Duration(seconds: 5),
  Duration drainTimeout = const Duration(seconds: 2),
  int maxOutputBytes = 16 * 1024 * 1024,
  OutputOverflowPolicy overflow = OutputOverflowPolicy.truncateTail,
  bool allowMalformedUtf8 = true,
  FutureOr<void> Function(int pid, ProcessSignal signal)? signalProcess,
}) async {
  if (cancellation?.isCancelled == true) {
    throw const ManagedProcessCancelled();
  }
  final child = await start();
  final stdoutDrain = _startBoundedTextDrain(
    child.stdout,
    maxBytes: maxOutputBytes,
    allowMalformed: allowMalformedUtf8,
    overflow: overflow,
    streamName: 'stdout',
  );
  final stderrDrain = _startBoundedTextDrain(
    child.stderr,
    maxBytes: maxOutputBytes,
    allowMalformed: allowMalformedUtf8,
    overflow: overflow,
    streamName: 'stderr',
  );
  stdoutDrain.future.ignore();
  stderrDrain.future.ignore();
  child.exitCode.ignore();

  Future<void>? terminating;
  Future<void> terminate() {
    return terminating ??= () async {
      await terminateProcess(
        exitCode: child.exitCode,
        gracePeriod: gracePeriod,
        killTimeout: killTimeout,
        sendSignal: (signal) async {
          if (signalProcess != null) {
            await signalProcess(child.pid, signal);
          } else {
            child.kill(signal);
          }
        },
      );
      await Future.wait([
        stdoutDrain.cancel().timeout(drainTimeout, onTimeout: () {}),
        stderrDrain.cancel().timeout(drainTimeout, onTimeout: () {}),
      ]);
    }();
  }

  final unlisten = cancellation?.listen(() => unawaited(terminate()));
  try {
    if (cancellation?.isCancelled == true) {
      await terminate();
      throw const ManagedProcessCancelled();
    }
    if (stdinText != null) {
      final sink = child.stdin;
      if (sink != null) {
        sink.write(stdinText);
        await sink.flush().timeout(timeout);
        await sink.close().timeout(timeout);
      }
    }
    final exitCode = await (cancellation == null
        ? child.exitCode.timeout(timeout)
        : Future.any<int>([
            child.exitCode.timeout(timeout),
            cancellation.whenCancelled.then<int>(
              (_) => throw const ManagedProcessCancelled(),
            ),
          ]));
    final out = await stdoutDrain.future.timeout(
      drainTimeout,
      onTimeout: () async {
        await stdoutDrain.cancel();
        return await stdoutDrain.future;
      },
    );
    final err = await stderrDrain.future.timeout(
      drainTimeout,
      onTimeout: () async {
        await stderrDrain.cancel();
        return await stderrDrain.future;
      },
    );
    return ManagedProcessResult(
      pid: child.pid,
      exitCode: exitCode,
      stdout: out.text,
      stderr: err.text,
      stdoutTruncated: out.truncated,
      stderrTruncated: err.truncated,
    );
  } catch (_) {
    await terminate();
    rethrow;
  } finally {
    unlisten?.call();
  }
}

class BoundedTailBuffer {
  BoundedTailBuffer(this.maxChars);

  final int maxChars;
  final StringBuffer _buffer = StringBuffer();

  bool get isEmpty => _buffer.isEmpty;

  void addBytes(List<int> bytes) {
    if (bytes.isEmpty) return;
    addText(const Utf8Decoder(allowMalformed: true).convert(bytes));
  }

  void addText(String text) {
    if (text.isEmpty) return;
    _buffer.write(text);
    if (_buffer.length > maxChars) {
      final kept = _buffer.toString();
      _buffer
        ..clear()
        ..write(kept.substring(kept.length - maxChars));
    }
  }

  String tail([int? maxTailChars]) {
    final text = _buffer.toString().trim();
    if (maxTailChars == null || text.length <= maxTailChars) return text;
    return text.substring(text.length - maxTailChars);
  }

  @override
  String toString() => _buffer.toString();
}
