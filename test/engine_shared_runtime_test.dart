import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/local_inference_http_client.dart';
import 'package:ghost_model_deck/platform/managed_process_runner.dart';
import 'package:ghost_model_deck/engines/runtime_lifecycle_coordinator.dart';

void main() {
  group('managed_process_runner', () {
    test('decodes malformed UTF-8 and truncates tail cleanly', () async {
      final result = await runManagedProcess(
        '/bin/sh',
        ['-c', r"printf 'hello\377world-0123456789'"],
        timeout: const Duration(seconds: 5),
        maxOutputBytes: 12,
        overflow: OutputOverflowPolicy.truncateTail,
        allowMalformedUtf8: true,
      );
      expect(result.exitCode, 0);
      expect(result.stdoutTruncated, isTrue);
      expect(result.stdout, startsWith('hello'));
      expect(result.stdout.length, lessThanOrEqualTo(12));
    });

    test(
      'OutputOverflowPolicy.fail throws ManagedProcessOutputLimitExceeded',
      () async {
        await expectLater(
          runManagedProcess(
            '/bin/sh',
            ['-c', r"printf '0123456789abcdef'"],
            timeout: const Duration(seconds: 5),
            maxOutputBytes: 8,
            overflow: OutputOverflowPolicy.fail,
          ),
          throwsA(isA<ManagedProcessOutputLimitExceeded>()),
        );
      },
    );

    test(
      'cancellation escalates to kill and throws ManagedProcessCancelled',
      () async {
        final cancellation = DecisionCancellation();
        Timer(const Duration(milliseconds: 80), cancellation.cancel);
        await expectLater(
          runManagedProcess(
            '/bin/sh',
            ['-c', 'sleep 30'],
            timeout: const Duration(seconds: 10),
            cancellation: cancellation,
            gracePeriod: const Duration(milliseconds: 50),
            killTimeout: const Duration(seconds: 2),
          ),
          throwsA(isA<ManagedProcessCancelled>()),
        );
      },
    );

    test('timeout escalates and throws TimeoutException', () async {
      await expectLater(
        runManagedProcess(
          '/bin/sh',
          ['-c', 'sleep 30'],
          timeout: const Duration(milliseconds: 100),
          gracePeriod: const Duration(milliseconds: 50),
          killTimeout: const Duration(seconds: 2),
        ),
        throwsA(isA<TimeoutException>()),
      );
    });

    test(
      'drainTimeout does not hang when a grandchild holds stdout open',
      () async {
        final watch = Stopwatch()..start();
        final result = await runManagedProcess(
          '/bin/sh',
          ['-c', '(sleep 5) >/dev/null 2>&1 & printf "fast"; exec >&-'],
          timeout: const Duration(seconds: 5),
          drainTimeout: const Duration(milliseconds: 150),
        );
        expect(result.exitCode, 0);
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      },
    );

    test('terminateProcess respects rethrowSignalErrors', () async {
      final exit = Completer<int>();
      await expectLater(
        terminateProcess(
          exitCode: exit.future,
          sendSignal: (_) => throw StateError('denied'),
          gracePeriod: const Duration(milliseconds: 50),
          killTimeout: const Duration(milliseconds: 50),
          rethrowSignalErrors: true,
        ),
        throwsA(isA<StateError>()),
      );

      final signals = <ProcessSignal>[];
      final ok = await terminateProcess(
        exitCode: Future<int>.value(0),
        sendSignal: (signal) {
          signals.add(signal);
          if (signal == ProcessSignal.sigterm) throw StateError('ignored');
        },
        gracePeriod: const Duration(milliseconds: 50),
        killTimeout: const Duration(milliseconds: 50),
        rethrowSignalErrors: false,
      );
      expect(ok, isTrue);
      expect(signals, [ProcessSignal.sigterm, ProcessSignal.sigkill]);
    });

    test('BoundedTailBuffer keeps rolling tail and detects address-in-use', () {
      final buffer = BoundedTailBuffer(10);
      buffer.addText('12345');
      buffer.addText('67890abcdef');
      expect(buffer.toString(), '7890abcdef');
      expect(buffer.tail(4), 'cdef');
      expect(isAddressInUseLog('bind: Address already in use'), isTrue);
      expect(isAddressInUseLog('EADDRINUSE'), isTrue);
      expect(isAddressInUseLog('ok'), isFalse);
    });
  });

  group('runtime_lifecycle_coordinator', () {
    test('SerialOperationQueue preserves FIFO order and runAfterCurrent parallelism', () async {
      final queue = SerialOperationQueue();
      final order = <String>[];
      final gate = Completer<void>();
      final first = queue.run(() async {
        order.add('first-start');
        await gate.future;
        order.add('first-end');
      });
      final parallelA = queue.runAfterCurrent(() async {
        order.add('parallelA');
      });
      final parallelB = queue.runAfterCurrent(() async {
        order.add('parallelB');
      });
      await Future<void>.delayed(Duration.zero);
      expect(order, ['first-start']);
      gate.complete();
      await Future.wait([first, parallelA, parallelB]);
      expect(order.first, 'first-start');
      expect(order[1], 'first-end');
      expect(order.sublist(2), containsAll(['parallelA', 'parallelB']));
    });

    test('AdmissionHoldGate release is idempotent', () {
      final gate = AdmissionHoldGate();
      final release = gate.acquire();
      expect(gate.isHeld, isTrue);
      release();
      release();
      expect(gate.isHeld, isFalse);
      expect(gate.count, 0);
    });

    test(
      'SingleFlightOperation caches success and clears isRunning properly',
      () async {
        var calls = 0;
        final cached = SingleFlightOperation(cacheSuccess: true);
        await expectLater(
          cached.run(() async {
            calls++;
            throw StateError('boom');
          }),
          throwsA(isA<StateError>()),
        );
        expect(cached.isRunning, isFalse);
        await cached.run(() async => calls++);
        expect(cached.isRunning, isFalse);
        await cached.run(() async => calls++);
        expect(calls, 2);

        var uncachedCalls = 0;
        final uncached = SingleFlightOperation(cacheSuccess: false);
        await uncached.run(() async => uncachedCalls++);
        await uncached.run(() async => uncachedCalls++);
        expect(uncachedCalls, 2);
      },
    );

    test(
      'TrackedJobSet handles drainAll, hasActiveJobs, and stale-key safety',
      () async {
        final set = TrackedJobSet<String, int>();
        final c1 = Completer<void>();
        final c2 = Completer<void>();
        set.trackDone('k', c1.future);
        expect(set.forKey('k'), isNotNull);
        set.trackDone('k', c2.future);
        c1.complete();
        await Future<void>.delayed(Duration.zero);
        expect(set.forKey('k'), isNotNull);
        c2.complete();
        await Future<void>.delayed(Duration.zero);
        expect(set.forKey('k'), isNull);

        final failing = set.track(Future<int>.error(StateError('x')));
        expect(set.hasActiveJobs, isTrue);
        await expectLater(failing, throwsA(isA<StateError>()));
        expect(set.hasActiveJobs, isFalse);
        await set.drainAll();
      },
    );

    test('RuntimeLifecycleCoordinator holdStartAdmission throws when shutting down', () async {
      final coordinator = RuntimeLifecycleCoordinator();
      coordinator.beginShutdown();
      expect(
        () => coordinator.holdStartAdmission(
          throwIfShuttingDown: true,
          shutdownError: () => StateError('closing'),
        ),
        throwsA(isA<StateError>()),
      );

      final pool = RequestPermitPool<RequestPermit>();
      final permit = RequestPermit(null);
      pool.add(permit);
      Timer(const Duration(milliseconds: 20), permit.dispose);
      await pool.cancelAndDrainAll(
        (p) => p.cancellation.cancel(),
        (p) => p.drained.future,
      );
      expect(permit.cancellation.isCancelled, isTrue);
    });
  });

  group('local_inference_http_client', () {
    test('sendLocalHttpRequest sets UTF-8 contentLength, caps response, and preserves sharedClient', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      int? seenContentLength;
      String? seenTransferEncoding;
      Completer<void>? releaseSlow;

      server.listen((request) async {
        if (request.uri.path == '/echo') {
          seenContentLength = request.headers.contentLength;
          seenTransferEncoding = request.headers.value(
            HttpHeaders.transferEncodingHeader,
          );
          await request.drain<void>();
          request.response.write('ok-中文');
          await request.response.close();
        } else if (request.uri.path == '/large') {
          request.response.write('0123456789abcdef');
          await request.response.close();
        } else if (request.uri.path == '/slow') {
          releaseSlow = Completer<void>();
          await releaseSlow!.future;
          try {
            request.response.write('late');
            await request.response.close();
          } catch (_) {}
        }
      });

      final shared = HttpClient();
      addTearDown(() => shared.close(force: true));

      final bodyText = jsonEncode({'msg': '你好'});
      final ok = await sendLocalHttpRequest(
        method: 'POST',
        uri: Uri.parse('http://127.0.0.1:${server.port}/echo'),
        sharedClient: shared,
        encodedJsonBody: bodyText,
        timeout: const Duration(seconds: 5),
      );
      expect(ok.body, 'ok-中文');
      expect(seenContentLength, utf8.encode(bodyText).length);
      expect(seenTransferEncoding, isNull);

      await expectLater(
        sendLocalHttpRequest(
          method: 'GET',
          uri: Uri.parse('http://127.0.0.1:${server.port}/large'),
          sharedClient: shared,
          timeout: const Duration(seconds: 5),
          maxResponseBytes: 8,
        ),
        throwsA(
          isA<LocalHttpException>().having(
            (e) => e.kind,
            'kind',
            LocalHttpFailureKind.responseTooLarge,
          ),
        ),
      );

      final cancel = DecisionCancellation();
      Timer(const Duration(milliseconds: 50), cancel.cancel);
      await expectLater(
        sendLocalHttpRequest(
          method: 'GET',
          uri: Uri.parse('http://127.0.0.1:${server.port}/slow'),
          sharedClient: shared,
          timeout: const Duration(seconds: 5),
          cancellations: [cancel],
        ),
        throwsA(
          isA<LocalHttpException>().having(
            (e) => e.kind,
            'kind',
            LocalHttpFailureKind.cancelled,
          ),
        ),
      );
      releaseSlow?.complete();

      // Shared client remains usable after cancelling an individual request.
      final after = await sendLocalHttpRequest(
        method: 'POST',
        uri: Uri.parse('http://127.0.0.1:${server.port}/echo'),
        sharedClient: shared,
        encodedJsonBody: bodyText,
        timeout: const Duration(seconds: 5),
      );
      expect(after.body, 'ok-中文');
    });

    test(
      'streamLocalSse handles LF/CRLF, idle timeout, and content-type check',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        Completer<void>? releaseStall;

        server.listen((request) async {
          if (request.uri.path == '/sse') {
            request.response.headers.contentType = ContentType(
              'text',
              'event-stream',
            );
            request.response.write('data: one\n\ndata: two\r\n\r\n');
            await request.response.close();
          } else if (request.uri.path == '/json') {
            request.response.headers.contentType = ContentType.json;
            request.response.write('{"ok":true}');
            await request.response.close();
          } else if (request.uri.path == '/stall') {
            request.response.headers.contentType = ContentType(
              'text',
              'event-stream',
            );
            request.response.bufferOutput = false;
            request.response.write('data: start\n\n');
            await request.response.flush();
            releaseStall = Completer<void>();
            await releaseStall!.future;
            try {
              await request.response.close();
            } catch (_) {}
          }
        });

        final events = <String>[];
        await streamLocalSse(
          uri: Uri.parse('http://127.0.0.1:${server.port}/sse'),
          encodedJsonBody: '{}',
          requireEventStream: true,
          onEvent: events.add,
        );
        expect(events, ['one', 'two']);

        await expectLater(
          streamLocalSse(
            uri: Uri.parse('http://127.0.0.1:${server.port}/json'),
            encodedJsonBody: '{}',
            requireEventStream: true,
            onEvent: (_) {},
          ),
          throwsA(
            isA<LocalHttpException>().having(
              (e) => e.kind,
              'kind',
              LocalHttpFailureKind.invalidContentType,
            ),
          ),
        );

        await expectLater(
          streamLocalSse(
            uri: Uri.parse('http://127.0.0.1:${server.port}/stall'),
            encodedJsonBody: '{}',
            idleTimeout: const Duration(milliseconds: 80),
            onEvent: (_) {},
          ),
          throwsA(
            isA<LocalHttpException>().having(
              (e) => e.kind,
              'kind',
              LocalHttpFailureKind.timedOut,
            ),
          ),
        );
        releaseStall?.complete();
      },
    );

    test('createCancellableEventStream awaits pump cleanup and RequestBudget expires', () async {
      var cleaned = false;
      final stream = createCancellableEventStream<int>(
        pump: (emit, cancel, _) async {
          try {
            emit(1);
            await cancel.whenCancelled;
            await Future<void>.delayed(const Duration(milliseconds: 40));
          } finally {
            cleaned = true;
          }
        },
      );
      final first = Completer<void>();
      final sub = stream.listen((value) {
        if (value == 1 && !first.isCompleted) first.complete();
      });
      await first.future;
      await sub.cancel();
      expect(cleaned, isTrue);

      final budget = RequestBudget(const Duration(milliseconds: 40));
      addTearDown(budget.close);
      await expectLater(
        budget.wait(() => Future<void>.delayed(const Duration(seconds: 2))),
        throwsA(
          isA<LocalHttpException>().having(
            (e) => e.kind,
            'kind',
            LocalHttpFailureKind.timedOut,
          ),
        ),
      );
    });
  });
}
