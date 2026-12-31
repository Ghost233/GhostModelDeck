import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

// Darwin sys/resource.h, rusage_info_v4 (16-byte UUID and 35 uint64_t).
final _usage = DynamicLibrary.process()
    .lookupFunction<
      Int32 Function(Int32, Int32, Pointer<Uint64>),
      int Function(int, int, Pointer<Uint64>)
    >('proc_pid_rusage');

final _errno = DynamicLibrary.process()
    .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
      '__error',
    );

/// Sampling leaves headroom for Metal bursts but cannot bound allocations.
class OmniMemoryGuard {
  OmniMemoryGuard(this.pid, this.onStop);
  final int pid;
  final void Function(String) onStop;
  static const stopBytes = 4000000000;
  int peakFootprint = 0;
  int peakRss = 0;
  int? _started;
  Timer? _timer;
  Pointer<Uint64>? _buffer;

  void start() {
    if (!Platform.isMacOS || _timer != null) return;
    _buffer = calloc<Uint64>(37);
    _timer = Timer.periodic(const Duration(milliseconds: 20), (_) => _sample());
    _sample();
  }

  void _sample() {
    final p = _buffer;
    if (p == null) return;
    final error = _errno();
    final ok = _usage(pid, 4, p) == 0;
    // ESRCH or a different ri_proc_start_abstime means this child exited.
    // Leave its diagnosis to exitCode and never signal the replacement.
    if ((!ok && error.value == 3) ||
        (ok && _started != null && p[10] != _started)) {
      close();
      return;
    }
    // ri_resident_size, ri_phys_footprint and ri_lifetime_max_phys_footprint.
    if (ok) {
      _started ??= p[10];
      if (p[8] > peakRss) peakRss = p[8];
      if (p[9] > peakFootprint) peakFootprint = p[9];
      if (p[30] > peakFootprint) peakFootprint = p[30];
    }
    final reason = check(ok ? peakRss : null, ok ? peakFootprint : null);
    if (reason == null) return;
    close();
    onStop(reason);
  }

  static String? check(int? rss, int? footprint) {
    if (rss == null || footprint == null) return '无法确认 Omni 进程内存，已中止低内存运行';
    if (rss < stopBytes && footprint < stopBytes) return null;
    return 'Omni 触发 5 GB 目标的提前停机保护（驻留 $rss 字节，物理占用 $footprint 字节）';
  }

  void close() {
    _timer?.cancel();
    _timer = null;
    final p = _buffer;
    _buffer = null;
    if (p != null) calloc.free(p);
  }
}
