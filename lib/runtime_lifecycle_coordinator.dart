import 'dart:async';

import 'engine_runtime.dart';

class SerialOperationQueue {
  Future<void> _tail = Future<void>.value();

  Future<void> get idle => _tail;

  Future<T> run<T>(
    Future<T> Function() work, {
    void Function()? checkAdmission,
  }) {
    final next = _tail.then((_) {
      checkAdmission?.call();
      return work();
    });
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Chains onto the current queue tail without blocking subsequent callers.
  Future<T> runAfterCurrent<T>(Future<T> Function() work) =>
      _tail.then((_) => work());
}

class AdmissionHoldGate {
  int _count = 0;

  int get count => _count;
  bool get isHeld => _count > 0;

  void Function() acquire() {
    _count++;
    var released = false;
    return () {
      if (released) return;
      released = true;
      _count--;
    };
  }
}

class SingleFlightOperation {
  SingleFlightOperation({this.cacheSuccess = false});

  final bool cacheSuccess;
  Future<void>? _inFlight;
  bool _succeeded = false;

  bool get isRunning => _inFlight != null;

  Future<void> run(Future<void> Function() action) {
    if (cacheSuccess && _succeeded) return Future<void>.value();
    final existing = _inFlight;
    if (existing != null) return existing;
    late final Future<void> attempt;
    attempt = Future.sync(action)
        .then((_) {
          if (cacheSuccess) _succeeded = true;
        })
        .whenComplete(() {
          if (identical(_inFlight, attempt)) {
            _inFlight = null;
          }
        });
    return _inFlight = attempt;
  }
}

class TrackedJobSet<K, T> {
  final _jobs = <Future<T>>{};
  final _byKey = <K, Future<void>>{};

  bool get hasActiveJobs => _jobs.isNotEmpty;
  bool get isEmpty => _jobs.isEmpty && _byKey.isEmpty;
  bool get isNotEmpty => !isEmpty;

  Future<void>? forKey(K key) => _byKey[key];

  Future<T> track(Future<T> job, {K? key}) {
    _jobs.add(job);
    late final Future<void> settled;
    settled = job.then<void>(
      (_) {
        _jobs.remove(job);
        if (key != null && identical(_byKey[key], settled)) _byKey.remove(key);
      },
      onError: (Object _, StackTrace _) {
        _jobs.remove(job);
        if (key != null && identical(_byKey[key], settled)) _byKey.remove(key);
      },
    );
    if (key != null) {
      _byKey[key] = settled;
    }
    return job;
  }

  void trackDone(K key, Future<void> done) {
    late final Future<void> settled;
    settled = done.then<void>(
      (_) {
        if (identical(_byKey[key], settled)) _byKey.remove(key);
      },
      onError: (Object _, StackTrace _) {
        if (identical(_byKey[key], settled)) _byKey.remove(key);
      },
    );
    _byKey[key] = settled;
  }

  Future<void> drainAll() async {
    await Future.wait([
      for (final job in _jobs.toList())
        job.then<void>((_) {}, onError: (Object _) {}),
      for (final done in _byKey.values.toList())
        done.then<void>((_) {}, onError: (Object _) {}),
    ]);
  }

  Future<void> drainKey(K key) async {
    final pending = _byKey[key];
    if (pending == null) return;
    await pending.then<void>((_) {}, onError: (Object _) {});
  }
}

class RuntimeLifecycleCoordinator {
  RuntimeLifecycleCoordinator({
    bool cacheShutdownSuccess = true,
    bool cacheRecycleSuccess = false,
  }) : _shutdown = SingleFlightOperation(cacheSuccess: cacheShutdownSuccess),
       _recycle = SingleFlightOperation(cacheSuccess: cacheRecycleSuccess);

  final AdmissionHoldGate _startHolds = AdmissionHoldGate();
  final SingleFlightOperation _shutdown;
  final SingleFlightOperation _recycle;
  final DecisionCancellation shutdownCancellation = DecisionCancellation();

  bool _shuttingDown = false;
  bool _recycling = false;
  int _epoch = 0;

  bool get isShuttingDown => _shuttingDown;
  bool get isRecycling => _recycling;
  int get epoch => _epoch;
  bool get isStartAdmissionHeld => _startHolds.isHeld;
  bool get isStartAdmitted =>
      !_shuttingDown && !_recycling && !_startHolds.isHeld;

  int bumpEpoch() => ++_epoch;

  void Function() holdStartAdmission({
    bool throwIfShuttingDown = false,
    Object Function()? shutdownError,
  }) {
    if (throwIfShuttingDown && _shuttingDown) {
      throw shutdownError?.call() ?? StateError('实例正在退出');
    }
    return _startHolds.acquire();
  }

  void beginShutdown({
    bool bumpEpochOnShutdown = true,
    void Function()? onBegin,
  }) {
    _shuttingDown = true;
    if (bumpEpochOnShutdown) _epoch++;
    shutdownCancellation.cancel();
    onBegin?.call();
  }

  Future<void> runRecycle(Future<void> Function() action) => _recycle.run(() {
    _recycling = true;
    _epoch++;
    return action().whenComplete(() {
      _recycling = false;
    });
  });

  Future<void> runShutdown(Future<void> Function() action) =>
      _shutdown.run(action);
}

class RequestPermit {
  RequestPermit(DecisionCancellation? external)
    : cancellation = DecisionCancellation() {
    _removeExternal = external?.listen(cancellation.cancel);
  }

  final DecisionCancellation cancellation;
  final Completer<void> drained = Completer<void>();
  void Function()? _removeExternal;

  void dispose() {
    _removeExternal?.call();
    _removeExternal = null;
    if (!drained.isCompleted) drained.complete();
  }
}

class RequestPermitPool<P> {
  final _permits = <P>[];

  int get length => _permits.length;
  bool get isEmpty => _permits.isEmpty;

  List<P> snapshot() => List<P>.of(_permits);

  void add(P permit) => _permits.add(permit);

  bool remove(P permit) => _permits.remove(permit);

  Future<void> cancelAndDrainAll(
    void Function(P permit) cancel,
    Future<void> Function(P permit) drained,
  ) async {
    final active = snapshot();
    for (final permit in active) {
      cancel(permit);
    }
    for (final permit in active) {
      await drained(permit);
    }
  }
}
