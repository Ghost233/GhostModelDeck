import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'engine_runtime.dart';

enum LocalHttpFailureKind {
  cancelled,
  timedOut,
  responseTooLarge,
  invalidUtf8,
  invalidContentType,
  transport,
}

class LocalHttpException implements Exception {
  const LocalHttpException(this.kind, this.message, {this.cause});

  final LocalHttpFailureKind kind;
  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

class LocalHttpResponse {
  const LocalHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });

  final int statusCode;
  final HttpHeaders headers;
  final String body;
}

class RequestBudget {
  RequestBudget(this.limit, {DecisionCancellation? cancellation})
    : cancellation = cancellation ?? DecisionCancellation() {
    _watch.start();
    _timer = Timer(limit, () {
      _timedOut = true;
      this.cancellation.cancel();
    });
  }

  final Duration limit;
  final DecisionCancellation cancellation;
  final Stopwatch _watch = Stopwatch();
  late final Timer _timer;
  bool _timedOut = false;

  bool get timedOut => _timedOut;

  Duration get remaining {
    if (_timedOut || _watch.elapsed >= limit) {
      _timedOut = true;
      throw const LocalHttpException(
        LocalHttpFailureKind.timedOut,
        '请求已超过预设超时时间',
      );
    }
    if (cancellation.isCancelled) {
      throw const LocalHttpException(LocalHttpFailureKind.cancelled, '请求已取消');
    }
    return limit - _watch.elapsed;
  }

  Future<T> wait<T>(Future<T> Function() operation) async {
    final limit = remaining;
    try {
      return await Future.any<T>([
        operation(),
        cancellation.whenCancelled.then<T>((_) {
          throw LocalHttpException(
            _timedOut
                ? LocalHttpFailureKind.timedOut
                : LocalHttpFailureKind.cancelled,
            _timedOut ? '请求已超过预设超时时间' : '请求已取消',
          );
        }),
      ]).timeout(limit);
    } on TimeoutException catch (error) {
      _timedOut = true;
      throw LocalHttpException(
        LocalHttpFailureKind.timedOut,
        '请求已超过预设超时时间',
        cause: error,
      );
    }
  }

  void close() {
    _timer.cancel();
  }
}

Future<String> readBoundedHttpBody(
  Stream<List<int>> response, {
  int? maxBytes,
  Duration? totalTimeout,
  Duration? idleTimeout,
  bool allowMalformedUtf8 = false,
  void Function()? onAbort,
  void Function(String chunk)? onDecodedChunk,
}) async {
  final watch = totalTimeout == null ? null : (Stopwatch()..start());
  final chunks = BytesBuilder(copy: false);
  var size = 0;

  Stream<List<int>> stream = response;
  if (idleTimeout != null) {
    stream = stream.timeout(
      idleTimeout,
      onTimeout: (sink) {
        onAbort?.call();
        sink.addError(
          const LocalHttpException(LocalHttpFailureKind.timedOut, '响应流空闲超时'),
        );
      },
    );
  }

  Future<void> consume() async {
    await for (final chunk in stream) {
      size += chunk.length;
      if (maxBytes != null && size > maxBytes) {
        onAbort?.call();
        throw const LocalHttpException(
          LocalHttpFailureKind.responseTooLarge,
          '响应体超过大小上限',
        );
      }
      chunks.add(chunk);
      if (onDecodedChunk != null) {
        onDecodedChunk(
          Utf8Decoder(allowMalformed: allowMalformedUtf8).convert(chunk),
        );
      }
    }
  }

  if (watch != null && totalTimeout != null) {
    final left = totalTimeout - watch.elapsed;
    if (left <= Duration.zero) {
      onAbort?.call();
      throw const LocalHttpException(LocalHttpFailureKind.timedOut, '响应读取超时');
    }
    try {
      await consume().timeout(left);
    } on TimeoutException catch (error) {
      onAbort?.call();
      throw LocalHttpException(
        LocalHttpFailureKind.timedOut,
        '响应读取超时',
        cause: error,
      );
    }
  } else {
    await consume();
  }

  try {
    return Utf8Decoder(allowMalformed: allowMalformedUtf8)
        .convert(chunks.takeBytes());
  } on FormatException catch (error) {
    throw LocalHttpException(
      LocalHttpFailureKind.invalidUtf8,
      '响应不是有效的 UTF-8',
      cause: error,
    );
  }
}

Future<LocalHttpResponse> sendLocalHttpRequest({
  required String method,
  required Uri uri,
  HttpClient? sharedClient,
  Map<String, String> headers = const {},
  String? encodedJsonBody,
  ContentType? contentType,
  bool followRedirects = false,
  Duration? connectTimeout,
  required Duration timeout,
  Duration? idleTimeout,
  int? maxResponseBytes,
  bool allowMalformedUtf8 = false,
  List<DecisionCancellation?> cancellations = const [],
  Set<HttpClientRequest>? trackRequest,
  bool Function()? shouldAbortBeforeSend,
  void Function(void Function() abort)? onAbortReady,
}) async {
  final ownedClient = sharedClient == null
      ? (HttpClient()..connectionTimeout = connectTimeout ?? timeout)
      : null;
  final client = sharedClient ?? ownedClient!;
  HttpClientRequest? activeRequest;
  var aborted = false;
  var timedOut = false;

  void abort() {
    if (aborted) return;
    aborted = true;
    try {
      activeRequest?.abort();
    } catch (_) {}
    ownedClient?.close(force: true);
  }

  onAbortReady?.call(abort);
  final unlisteners = <void Function()>[
    for (final cancellation in cancellations)
      if (cancellation != null) cancellation.listen(abort),
  ];

  bool isCancelled() =>
      aborted || cancellations.any((c) => c != null && c.isCancelled);

  try {
    if (isCancelled() || shouldAbortBeforeSend?.call() == true) {
      abort();
      throw const LocalHttpException(LocalHttpFailureKind.cancelled, '请求已取消');
    }
    final watch = Stopwatch()..start();
    Duration remaining() {
      final left = timeout - watch.elapsed;
      if (left <= Duration.zero) {
        abort();
        throw const LocalHttpException(LocalHttpFailureKind.timedOut, '请求超时');
      }
      return left;
    }

    final request = await client
        .openUrl(method, uri)
        .timeout(
          remaining(),
          onTimeout: () {
            abort();
            throw const LocalHttpException(
              LocalHttpFailureKind.timedOut,
              '建立连接超时',
            );
          },
        );
    activeRequest = request;
    trackRequest?.add(request);
    request.followRedirects = followRedirects;
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    if (encodedJsonBody != null) {
      request.headers.contentType = contentType ?? ContentType.json;
      final bytes = utf8.encode(encodedJsonBody);
      request.contentLength = bytes.length;
      request.add(bytes);
    }
    if (isCancelled() || shouldAbortBeforeSend?.call() == true) {
      abort();
      throw const LocalHttpException(LocalHttpFailureKind.cancelled, '请求已取消');
    }

    final response = await request.close().timeout(
      remaining(),
      onTimeout: () {
        abort();
        throw const LocalHttpException(
          LocalHttpFailureKind.timedOut,
          '等待响应头超时',
        );
      },
    );
    final body = await readBoundedHttpBody(
      response,
      maxBytes: maxResponseBytes,
      totalTimeout: remaining(),
      idleTimeout: idleTimeout,
      allowMalformedUtf8: allowMalformedUtf8,
      onAbort: abort,
    );
    if (isCancelled()) {
      throw const LocalHttpException(LocalHttpFailureKind.cancelled, '请求已取消');
    }
    return LocalHttpResponse(
      statusCode: response.statusCode,
      headers: response.headers,
      body: body,
    );
  } on LocalHttpException {
    rethrow;
  } on TimeoutException catch (error) {
    abort();
    throw LocalHttpException(
      LocalHttpFailureKind.timedOut,
      '请求超时',
      cause: error,
    );
  } catch (error) {
    if (isCancelled()) {
      throw LocalHttpException(
        LocalHttpFailureKind.cancelled,
        '请求已取消',
        cause: error,
      );
    }
    rethrow;
  } finally {
    if (activeRequest != null) {
      trackRequest?.remove(activeRequest);
    }
    for (final remove in unlisteners) {
      remove();
    }
    ownedClient?.close(force: true);
  }
}

Future<void> streamLocalSse({
  required Uri uri,
  String method = 'POST',
  HttpClient? sharedClient,
  Map<String, String> headers = const {},
  required String encodedJsonBody,
  bool followRedirects = false,
  Duration? connectTimeout,
  Duration? headerTimeout,
  Duration? totalTimeout,
  Duration? idleTimeout,
  int? maxTotalBytes,
  int? maxEventChars,
  bool requireEventStream = false,
  bool allowTrailingEventWithoutBlankLine = false,
  bool allowMalformedUtf8 = false,
  int maxErrorBodyBytes = 1024 * 1024,
  List<DecisionCancellation?> cancellations = const [],
  void Function(void Function() abort)? onAbortReady,
  void Function(int statusCode, String body)? onHttpError,
  void Function(String rawChunk)? onRawChunk,
  required FutureOr<void> Function(String data) onEvent,
}) async {
  final effectiveConnect = connectTimeout ?? headerTimeout ?? totalTimeout;
  final ownedClient = sharedClient == null
      ? (HttpClient()..connectionTimeout = effectiveConnect)
      : null;
  final client = sharedClient ?? ownedClient!;
  HttpClientRequest? activeRequest;
  var aborted = false;
  var timedOut = false;

  void abort() {
    if (aborted) return;
    aborted = true;
    try {
      activeRequest?.abort();
    } catch (_) {}
    ownedClient?.close(force: true);
  }

  onAbortReady?.call(abort);
  final unlisteners = <void Function()>[
    for (final cancellation in cancellations)
      if (cancellation != null) cancellation.listen(abort),
  ];

  bool isCancelled() =>
      aborted || cancellations.any((c) => c != null && c.isCancelled);

  final watch = totalTimeout == null ? null : (Stopwatch()..start());
  Duration? remainingTotal() {
    if (watch == null || totalTimeout == null) return null;
    final left = totalTimeout - watch.elapsed;
    if (left <= Duration.zero) {
      abort();
      throw const LocalHttpException(LocalHttpFailureKind.timedOut, '流式请求超时');
    }
    return left;
  }

  try {
    if (isCancelled()) {
      abort();
      throw const LocalHttpException(LocalHttpFailureKind.cancelled, '流式请求已取消');
    }
    final openTimeout = headerTimeout ?? remainingTotal();
    final openFuture = client.openUrl(method, uri);
    final request = openTimeout == null
        ? await openFuture
        : await openFuture.timeout(
            openTimeout,
            onTimeout: () {
              abort();
              throw const LocalHttpException(
                LocalHttpFailureKind.timedOut,
                '流式连接超时',
              );
            },
          );
    activeRequest = request;
    request.followRedirects = followRedirects;
    request.headers.contentType = ContentType.json;
    for (final entry in headers.entries) {
      request.headers.set(entry.key, entry.value);
    }
    final bodyBytes = utf8.encode(encodedJsonBody);
    request.contentLength = bodyBytes.length;
    request.add(bodyBytes);

    if (isCancelled()) {
      abort();
      throw const LocalHttpException(LocalHttpFailureKind.cancelled, '流式请求已取消');
    }

    final closeTimeout = headerTimeout ?? remainingTotal();
    final closeFuture = request.close();
    final response = closeTimeout == null
        ? await closeFuture
        : await closeFuture.timeout(
            closeTimeout,
            onTimeout: () {
              abort();
              throw const LocalHttpException(
                LocalHttpFailureKind.timedOut,
                '等待流式响应头超时',
              );
            },
          );

    if (response.statusCode != HttpStatus.ok) {
      final errorBody = await readBoundedHttpBody(
        response,
        maxBytes: maxErrorBodyBytes,
        totalTimeout: remainingTotal() ?? idleTimeout ?? headerTimeout,
        allowMalformedUtf8: true,
        onAbort: abort,
      );
      if (onHttpError != null) {
        onHttpError(response.statusCode, errorBody);
        return;
      }
      throw HttpException('HTTP ${response.statusCode}: $errorBody', uri: uri);
    }

    if (requireEventStream &&
        response.headers.contentType?.mimeType != 'text/event-stream') {
      abort();
      throw const LocalHttpException(
        LocalHttpFailureKind.invalidContentType,
        '上游未返回 text/event-stream 响应',
      );
    }

    var totalBytes = 0;
    Stream<List<int>> byteStream = response.map((chunk) {
      totalBytes += chunk.length;
      if (maxTotalBytes != null && totalBytes > maxTotalBytes) {
        abort();
        throw const LocalHttpException(
          LocalHttpFailureKind.responseTooLarge,
          '流式响应超过字节上限',
        );
      }
      return chunk;
    });

    if (idleTimeout != null) {
      byteStream = byteStream.timeout(
        idleTimeout,
        onTimeout: (sink) {
          timedOut = true;
          abort();
          sink.addError(
            const LocalHttpException(LocalHttpFailureKind.timedOut, '流式响应空闲超时'),
          );
        },
      );
    }

    var decodedStream = byteStream.transform(
      Utf8Decoder(allowMalformed: allowMalformedUtf8),
    );
    if (onRawChunk != null) {
      decodedStream = decodedStream.map((chunk) {
        onRawChunk(chunk);
        return chunk;
      });
    }

    final dataLines = <String>[];
    var dataChars = 0;
    Future<void> dispatch() async {
      if (dataLines.isEmpty) return;
      final payload = dataLines.join('\n');
      dataLines.clear();
      dataChars = 0;
      await onEvent(payload);
    }

    Future<void> pumpLines() async {
      await for (final line in decodedStream.transform(const LineSplitter())) {
        if (isCancelled()) {
          throw const LocalHttpException(
            LocalHttpFailureKind.cancelled,
            '流式请求已取消',
          );
        }
        if (line.isEmpty) {
          await dispatch();
        } else if (line == 'data') {
          dataLines.add('');
        } else if (line.startsWith('data:')) {
          var value = line.substring(5);
          if (value.startsWith(' ')) value = value.substring(1);
          dataChars += value.length;
          if (maxEventChars != null && dataChars > maxEventChars) {
            abort();
            throw const LocalHttpException(
              LocalHttpFailureKind.responseTooLarge,
              '单条 SSE 事件超过大小上限',
            );
          }
          dataLines.add(value);
        }
      }
      if (dataLines.isNotEmpty) {
        if (allowTrailingEventWithoutBlankLine) {
          await dispatch();
        } else {
          throw const FormatException('SSE 流在未完整结束的 data 事件后中断');
        }
      }
    }

    final left = remainingTotal();
    if (left != null) {
      await pumpLines().timeout(
        left,
        onTimeout: () {
          abort();
          throw const LocalHttpException(
            LocalHttpFailureKind.timedOut,
            '流式请求超时',
          );
        },
      );
    } else {
      await pumpLines();
    }
  } on LocalHttpException {
    rethrow;
  } on TimeoutException catch (error) {
    abort();
    throw LocalHttpException(
      LocalHttpFailureKind.timedOut,
      '流式请求超时',
      cause: error,
    );
  } on FormatException catch (error) {
    if (timedOut) {
      throw LocalHttpException(
        LocalHttpFailureKind.timedOut,
        '流式请求超时',
        cause: error,
      );
    }
    if (isCancelled()) {
      throw LocalHttpException(
        LocalHttpFailureKind.cancelled,
        '流式请求已取消',
        cause: error,
      );
    }
    throw LocalHttpException(
      LocalHttpFailureKind.invalidUtf8,
      error.message,
      cause: error,
    );
  } catch (error) {
    if (timedOut) {
      throw LocalHttpException(
        LocalHttpFailureKind.timedOut,
        '流式请求超时',
        cause: error,
      );
    }
    if (isCancelled()) {
      throw LocalHttpException(
        LocalHttpFailureKind.cancelled,
        '流式请求已取消',
        cause: error,
      );
    }
    rethrow;
  } finally {
    for (final remove in unlisteners) {
      remove();
    }
    ownedClient?.close(force: true);
  }
}

Stream<T> createCancellableEventStream<T>({
  DecisionCancellation? externalCancellation,
  required Future<void> Function(
    void Function(T event) emit,
    DecisionCancellation cancellation,
    bool Function() isListenerCancelled,
  )
  pump,
}) {
  late final StreamController<T> controller;
  final cancellation = DecisionCancellation();
  final removeExternal = externalCancellation?.listen(cancellation.cancel);
  final done = Completer<void>();
  var listenerCancelled = false;

  controller = StreamController<T>(
    onListen: () {
      unawaited(() async {
        try {
          await pump(
            (event) {
              if (!controller.isClosed && !listenerCancelled) {
                controller.add(event);
              }
            },
            cancellation,
            () => listenerCancelled,
          );
        } catch (error, stackTrace) {
          if (!controller.isClosed && !listenerCancelled) {
            controller.addError(error, stackTrace);
          }
        } finally {
          removeExternal?.call();
          if (!done.isCompleted) done.complete();
          if (!controller.isClosed) {
            await controller.close();
          }
        }
      }());
    },
    onCancel: () {
      listenerCancelled = true;
      cancellation.cancel();
      return done.future;
    },
  );
  return controller.stream;
}
