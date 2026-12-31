import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'omni_engine_models.dart';

/// Per-instance, loopback-only bridge to OpenBMB's single native WS session.
class OmniRelay {
  OmniRelay({
    required this.upstream,
    required this.options,
    required this.onEvent,
  });
  final Uri upstream;
  final OmniLaunchOptions options;
  final void Function(Map<String, Object?> event) onEvent;
  HttpServer? _server;
  final _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..findProxy = (_) => 'DIRECT';
  Future<void>? _session;
  Completer<void>? _stop;
  bool _closed = false;

  Future<Uri> start() async {
    if (_closed || _server != null) throw StateError('Omni 转发已启动或关闭');
    if (upstream.host != '127.0.0.1' || upstream.port == 0) {
      throw ArgumentError('Omni 引擎地址必须为本机回环端口');
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed || _server != null) {
      await server.close(force: true);
      throw StateError('Omni 转发已启动或关闭');
    }
    _server = server;
    server.listen(_accept, onError: (Object _) => _stopSession());
    return Uri(
      scheme: 'ws',
      host: server.address.address,
      port: server.port,
      path: '/backend',
    );
  }

  void _accept(HttpRequest request) {
    final origin = request.headers['origin']?.join(',');
    if (request.uri.path != '/backend' ||
        !WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = HttpStatus.notFound;
    } else if (origin != null &&
        origin != 'http://127.0.0.1:${_server?.port}') {
      request.response.statusCode = HttpStatus.forbidden;
    } else if (_closed || _session != null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
    } else {
      _stop = Completer<void>();
      _session = _bridge(request).whenComplete(() {
        _session = null;
        _stop = null;
      });
      return;
    }
    unawaited(
      request.response.close().then<void>((_) {}, onError: (Object _) {}),
    );
  }

  void _stopSession() {
    final stop = _stop;
    if (stop != null && !stop.isCompleted) stop.complete();
  }

  Future<void> _bridge(HttpRequest request) async {
    WebSocket? engine;
    WebSocket? client;
    StreamSubscription<dynamic>? input;
    StreamSubscription<dynamic>? output;
    var failed = false;
    void fail(Object _) {
      failed = true;
      _stopSession();
    }

    try {
      client = await WebSocketTransformer.upgrade(request);
      engine = await WebSocket.connect(
        upstream.replace(scheme: 'ws', path: '/backend').toString(),
        customClient: _http,
        compression: CompressionOptions.compressionOff,
      );
      if (_closed) return;
      var first = true;
      final outbound = client.map((message) {
        if (!first) return message;
        first = false;
        return _initialize(message);
      });
      final inbound = engine.map((message) {
        _observe(message);
        return message;
      });
      input = outbound.listen(engine.add, onDone: _stopSession, onError: fail);
      output = inbound.listen(client.add, onDone: _stopSession, onError: fail);
      await _stop!.future;
    } on Exception {
      failed = true;
    } finally {
      final code = failed ? 1011 : WebSocketStatus.normalClosure;
      await Future.wait<void>([
        if (client != null) _finish(client.close(code)),
        if (engine != null) _finish(engine.close(code)),
      ]);
      await input?.cancel();
      await output?.cancel();
      _emit({'type': 'session.closed'});
    }
  }

  Future<void> _finish(Future<void> closing) async {
    try {
      await closing.timeout(const Duration(seconds: 2));
    } on Exception {
      /* Peer gone. */
    }
  }

  Object? _initialize(Object? message) {
    final event = _decode(message);
    final payload = event?['payload'];
    if (event == null ||
        event['type'] != 'session.init' ||
        payload is! Map<String, Object?>) {
      return message;
    }
    payload.putIfAbsent(
      'mode',
      () => options.duplexMode ? 'full_duplex' : 'turn_based',
    );
    payload.putIfAbsent('use_tts', () => options.useTts);
    payload.putIfAbsent('fc_duplex', () => options.fcMode);
    final config = payload['config'];
    if (options.sessionConfig.isNotEmpty &&
        (config == null || config is Map<String, Object?>)) {
      payload['config'] = {
        ...options.sessionConfig,
        if (config is Map<String, Object?>) ...config,
      };
    }
    _emit({
      'type': 'session.init',
      'payload': {
        for (final key in ['mode', 'use_tts', 'fc_duplex']) key: payload[key],
      },
    });
    return jsonEncode(event);
  }

  Map<String, Object?>? _decode(Object? message) {
    if (message is! String) return null;
    try {
      final Object? decoded = jsonDecode(message);
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }

  void _observe(Object? message) {
    final event = _decode(message);
    if (event == null) return;
    _emit({
      for (final key in ['type', 'session_id', 'mode', 'kind', 'response_id', 'metrics'])
        if (event.containsKey(key)) key: event[key],
    });
  }

  void _emit(Map<String, Object?> event) {
    try {
      onEvent(event);
    } catch (_) {
      /* Telemetry must not interrupt streaming. */
    }
  }

  Future<void> close() async {
    _closed = true;
    _stopSession();
    _http.close(force: true);
    await _server?.close(force: true);
    await _session;
  }
}
