import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

Future<String> engineArchiveDigest(String path) => Isolate.run(() async {
  return (await sha256.bind(File(path).openRead()).first).toString();
});

class EngineInstallTiming {
  EngineInstallTiming(this.engine);
  final String engine;
  final _clock = Stopwatch();
  String? _stage;

  void enter(String stage) {
    if (_stage == stage) return;
    if (_stage != null) {
      try {
        stderr.writeln(
          '[engine-install] $engine $_stage ${_clock.elapsedMilliseconds}ms -> $stage',
        );
      } on IOException {
        // Diagnostics must not change installation results.
      }
    }
    _stage = stage;
    _clock
      ..reset()
      ..start();
  }
}

enum EngineInstallPhase {
  downloading,
  verifying,
  unpacking,
  complete,
  cancelled,
  failed,
}

class EngineInstallProgress {
  const EngineInstallProgress(
    this.phase, {
    this.received = 0,
    required this.total,
    this.bytesPerSecond = 0,
    this.error,
  });
  final EngineInstallPhase phase;
  final int received;
  final int total;

  /// Average network transfer rate for the current download, excluding retries.
  final double bytesPerSecond;
  final String? error;
  bool get active => [
    EngineInstallPhase.downloading,
    EngineInstallPhase.verifying,
    EngineInstallPhase.unpacking,
  ].contains(phase);
}
