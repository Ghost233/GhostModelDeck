import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mcp_dart/mcp_dart.dart';

import 'council.dart';
import 'decision_protocol.dart';
import 'jev_models.dart';

enum CouncilMcpStatus { stopped, starting, running, stopping, failed }

class CouncilMcpState {
  const CouncilMcpState({
    required this.status,
    this.endpoint,
    this.error,
    this.activeRequests = 0,
  });
  final CouncilMcpStatus status;
  final Uri? endpoint;
  final String? error;
  final int activeRequests;
}

/// HTTP/session routing belongs here; the SDK owns the MCP protocol itself.
class CouncilMcpServer {
  CouncilMcpServer({
    required this.controller,
    this.port = 54842,
    this.observer,
    this.sessionIdleTtl = const Duration(minutes: 30),
    this.maxSessions = 64,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;
  static const toolName = 'decide_jev';
  static const batchToolName = 'decide_jev_batch';
  static const discoveryToolName = 'list_jev_models';
  final CouncilController controller;
  final int port;
  final void Function(Map<String, Object?> event)? observer;
  final Duration sessionIdleTtl;
  final int maxSessions;
  final DateTime Function() _clock;
  final _changes = StreamController<CouncilMcpState>.broadcast();
  final _sessions = <String, StreamableHTTPServerTransport>{};
  final _sessionLastUsed = <String, DateTime>{};
  final _transports = <StreamableHTTPServerTransport>{};
  final _refreshTools = <StreamableHTTPServerTransport, void Function()>{};
  final _inflight = <DecisionCancellation, Future<CallToolResult>>{};
  final _activeRequests = <Future<void>>{};
  HttpServer? _listener;
  CouncilMcpStatus _status = CouncilMcpStatus.stopped;
  String? _error;
  Future<void> _operations = Future.value();
  static final _protocolKey = Object();
  Uri? get endpoint => _listener == null
      ? null
      : Uri.parse('http://127.0.0.1:${_listener!.port}/mcp');
  Stream<CouncilMcpState> get changes => _changes.stream;
  CouncilMcpState get state => CouncilMcpState(
    status: _status,
    endpoint: endpoint,
    error: _error,
    activeRequests: _inflight.length,
  );
  String get codexConfig {
    final address = endpoint;
    if (address == null) return '';
    final timeoutSeconds = controller.models.allDefinitions.fold<int>(
      20,
      (budget, model) => max(
        budget,
        (model.timeout.inMicroseconds / Duration.microsecondsPerSecond).ceil() +
            10,
      ),
    );
    return '[mcp_servers.ghostmodeldeck]\nurl = "$address"\nenabled = true\nenabled_tools = ["$toolName", "$batchToolName", "$discoveryToolName"]\nstartup_timeout_sec = 10\ntool_timeout_sec = $timeoutSeconds';
  }

  Future<void> _serial(Future<void> Function() action) {
    final result = _operations.then((_) => action());
    _operations = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> start() {
    if (controller.isShuttingDown) return Future.error(StateError('应用正在退出'));
    return _serial(() async {
      if (controller.isShuttingDown) throw StateError('应用正在退出');
      if (_listener != null) return;
      _status = CouncilMcpStatus.starting;
      _error = null;
      _publish();
      try {
        await controller.models.load();
        _listener = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
        _status = CouncilMcpStatus.running;
        _listener!.listen((request) {
          late final Future<void> tracked;
          tracked = _handle(request).whenComplete(() {
            _activeRequests.remove(tracked);
          });
          _activeRequests.add(tracked);
        });
        _publish();
      } catch (error) {
        _status = CouncilMcpStatus.failed;
        _error = error.toString();
        _publish();
        rethrow;
      }
    });
  }

  Future<void> stop() => _serial(() async {
    _status = CouncilMcpStatus.stopping;
    _publish();
    final drain = _inflight.values.toList();
    for (final token in _inflight.keys.toList()) {
      token.cancel();
    }
    final listener = _listener;
    _listener = null;
    await listener?.close(force: true);
    for (final transport in _transports.toList()) {
      await transport.close();
    }
    await Future.wait([
      ...drain.map(
        (future) =>
            future.then<void>((_) {}, onError: (Object _, StackTrace _) {}),
      ),
      ..._activeRequests,
    ]);
    _transports.clear();
    _refreshTools.clear();
    _sessions.clear();
    _sessionLastUsed.clear();
    _status = CouncilMcpStatus.stopped;
    _publish();
  });

  Future<void> _evictSessions({bool reserveSlot = false}) async {
    final now = _clock();
    final expired = _sessionLastUsed.entries
        .where((e) => now.difference(e.value) >= sessionIdleTtl)
        .map((e) => e.key)
        .toList();
    for (final id in expired) {
      _sessionLastUsed.remove(id);
      final transport = _sessions.remove(id);
      if (transport != null) {
        await transport.close();
      }
    }
    if (reserveSlot && _sessions.length >= maxSessions && maxSessions > 0) {
      final candidates = _sessionLastUsed.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      while (_sessions.length >= maxSessions && candidates.isNotEmpty) {
        final oldest = candidates.removeAt(0).key;
        _sessionLastUsed.remove(oldest);
        final transport = _sessions.remove(oldest);
        if (transport != null) {
          await transport.close();
        }
      }
    }
  }

  Future<void> close() async {
    await stop();
    await _changes.close();
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      final uri = endpoint;
      final host = request.headers.value(HttpHeaders.hostHeader);
      final origin = request.headers.value('origin');
      final allowedHosts = uri == null
          ? const <String>{}
          : {'127.0.0.1:${uri.port}', 'localhost:${uri.port}'};
      final allowedOrigins = uri == null
          ? const <String>{}
          : {'http://127.0.0.1:${uri.port}', 'http://localhost:${uri.port}'};
      if (uri == null ||
          !allowedHosts.contains(host) ||
          origin != null && !allowedOrigins.contains(origin)) {
        request.response.statusCode = HttpStatus.forbidden;
        await request.response.close();
        return;
      }
      if (request.uri.path != '/mcp') {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      if (request.method == 'OPTIONS') {
        request.response.headers.set(
          'Access-Control-Allow-Origin',
          origin ?? 'http://${uri.authority}',
        );
        request.response.headers.set(
          'Access-Control-Allow-Methods',
          'POST, GET, DELETE, OPTIONS',
        );
        request.response.headers.set(
          'Access-Control-Allow-Headers',
          'Content-Type, MCP-Protocol-Version, MCP-Session-Id, Mcp-Method, Mcp-Name',
        );
        request.response.statusCode = HttpStatus.noContent;
        await request.response.close();
        return;
      }
      dynamic body;
      if (request.method == 'POST') {
        final bytes = BytesBuilder(copy: false);
        var received = 0;
        try {
          await for (final chunk in request.timeout(
            const Duration(seconds: 30),
          )) {
            received += chunk.length;
            if (received > 1024 * 1024) {
              request.response.statusCode = HttpStatus.requestEntityTooLarge;
              request.response.persistentConnection = false;
              await request.response.close();
              return;
            }
            bytes.add(chunk);
          }
        } on TimeoutException {
          request.response.statusCode = HttpStatus.requestTimeout;
          request.response.persistentConnection = false;
          await request.response.close();
          return;
        }
        try {
          body = jsonDecode(utf8.decode(bytes.takeBytes()));
        } on FormatException {
          await _rpcError(request, -32700, 'Invalid JSON');
          return;
        }
      }
      final headerVersion = request.headers.value('mcp-protocol-version');
      final meta = body is Map
          ? ((body['params'] is Map ? body['params']['_meta'] : null) ??
                body['_meta'])
          : null;
      final metaVersion = meta is Map ? meta[McpMetaKey.protocolVersion] : null;
      final version =
          headerVersion ?? (metaVersion is String ? metaVersion : null);
      _observe({
        'kind': 'rpc',
        'method': body is Map && body['method'] is String
            ? body['method']
            : null,
        'protocol_version': version,
        'rpc_id': body is Map && (body['id'] is String || body['id'] is num)
            ? body['id']
            : null,
        'tool':
            body is Map &&
                body['params'] is Map &&
                body['params']['name'] is String
            ? body['params']['name']
            : null,
      });
      final modern = version != null && isStatelessProtocolVersion(version);
      final sessionId = request.headers.value('mcp-session-id');
      final initialize = body is Map && body['method'] == 'initialize';
      await _evictSessions(reserveSlot: !modern && sessionId == null);
      StreamableHTTPServerTransport transport;
      var transient = false;
      if (!modern && sessionId != null) {
        final existing = _sessions[sessionId];
        if (existing == null) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          return;
        }
        _sessionLastUsed[sessionId] = _clock();
        transport = existing;
      } else {
        if (!modern && !initialize) {
          await _rpcError(request, -32600, 'Initialize a session first');
          return;
        }
        transient = modern;
        late StreamableHTTPServerTransport created;
        created = StreamableHTTPServerTransport(
          options: StreamableHTTPServerTransportOptions(
            sessionIdGenerator: modern ? () => null : _newId,
            onsessioninitialized: modern
                ? null
                : (id) {
                    _sessions[id] = created;
                    _sessionLastUsed[id] = _clock();
                  },
            enableJsonResponse: true,
            enableDnsRebindingProtection: true,
            allowedHosts: const {'127.0.0.1', 'localhost'},
            allowedOrigins: {
              'http://127.0.0.1:${uri.port}',
              'http://localhost:${uri.port}',
            },
          ),
        );
        final mcp = _createProtocol(created);
        final protocolClose = mcp.server.onclose;
        mcp.server.onclose = () {
          _transports.remove(created);
          _refreshTools.remove(created);
          final removedIds = _sessions.entries
              .where((e) => identical(e.value, created))
              .map((e) => e.key)
              .toList();
          for (final id in removedIds) {
            _sessions.remove(id);
            _sessionLastUsed.remove(id);
          }
          protocolClose?.call();
        };
        transport = created;
        _transports.add(transport);
        await mcp.connect(created);
      }
      if (_status != CouncilMcpStatus.running) {
        await transport.close();
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
        return;
      }
      try {
        await runZoned(
          () => transport.handleRequest(request, body),
          zoneValues: {_protocolKey: version},
        );
      } finally {
        if (transient || transport.sessionId == null) {
          await transport.close();
          _transports.remove(transport);
          _refreshTools.remove(transport);
        }
      }
    } catch (_) {
      try {
        await _rpcError(request, -32603, 'MCP request failed');
      } catch (_) {
        /* A disconnected client has no response socket. */
      }
    }
  }

  McpServer _createProtocol(StreamableHTTPServerTransport transport) {
    final mcp = McpServer(
      const Implementation(name: 'ghostmodeldeck', version: '0.1.0'),
      options: McpServerOptions(
        protocol: McpProtocol.stable,
        instructions:
            '''
本服务提供用于程序内部的局部语义判断。

当调用者已有明确状态和有限候选项，需要进行分类、语义匹配、
路由或下一步动作选择时，优先使用本服务。
确定性的计算、精确匹配和排序使用代码；复杂规划和开放式生成由主模型完成。

单个选择使用 decide_jev；共享同一 state 的多个独立判断
使用 decide_jev_batch。model 必填，使用已配置的调用名称；
已有有效模型名称时直接复用，无需每步重新列出模型。

当宿主允许从 JavaScript 编排环境调用相关工具时，
可以在同一循环中连续观察、判断、执行和验证。
Kev 返回结构化判断，实际操作由宿主工具执行。

调用端应设置步数和时间上限。缺少有效候选、连续操作无进展、
执行失败或需要重新规划时，携带当前状态和操作记录交回主模型。
若需要 Kev 主动选择交回，应在候选项中显式提供 handoff。

confidence 描述分布形状，不代表正确率。
任务完成应依据实际状态和验收条件验证。
${controller.models.scenarioInstructions}
''',
      ),
    );
    final singleTool = mcp.registerTool(
      toolName,
      description: '''
根据已有状态，从有限候选项中完成一次局部语义选择，
适用于分类、匹配、路由和下一步动作选择。
model 必填，state 提供判断依据，options 提供候选项，
instructions 指定本次判断目标。
返回 choice、probabilities 和 confidence。
共享同一状态的多个判断使用 decide_jev_batch。
''',
      inputSchema: JsonObject.fromJson(_inputSchema),
      outputSchema: JsonObject.fromJson(_outputSchema),
      annotations: const ToolAnnotations(
        readOnlyHint: true,
        openWorldHint: false,
      ),
      callback: _call,
    );
    final batchTool = mcp.registerTool(
      batchToolName,
      description: '''
针对共享同一 state 的多个独立问题，在一次请求中返回结构化判断。
支持的题型包括 choice、score、noul，具体以所选模型的能力验证为准。
适用于同时进行多个分类、评分或条件判断，减少重复请求。
各问题独立判断；有前后依赖的问题应分步调用。
confidence 描述分布形状，不代表正确率。
''',
      inputSchema: JsonObject.fromJson(_batchInputSchema),
      outputSchema: JsonObject.fromJson(_batchOutputSchema),
      annotations: const ToolAnnotations(
        readOnlyHint: true,
        openWorldHint: false,
      ),
      callback: (args, extra) => _call(args, extra, typed: true),
    );
    final discoveryTool = mcp.registerTool(
      discoveryToolName,
      description: '''
列出当前具有唯一可用绑定的模型调用名称及来源类型。
在首次选择模型、模型名称未知或调用提示模型不可用时使用；
已有有效名称时直接复用。
列出模型不代表该模型支持所有题型，实际请求仍需能力验证。
''',
      inputSchema: JsonObject.fromJson(const {
        'type': 'object',
        'additionalProperties': false,
      }),
      annotations: const ToolAnnotations(
        readOnlyHint: true,
        openWorldHint: false,
      ),
      callback: (args, extra) => _discover(args),
    );
    final descriptions = {
      for (final tool in [singleTool, batchTool, discoveryTool])
        tool: tool.description ?? '',
    };
    void refreshTools() {
      final summary = controller.models.scenarioInstructions;
      for (final entry in descriptions.entries) {
        final description = '${entry.value}\n$summary';
        if (entry.key.description != description) {
          entry.key.update(description: description);
        }
      }
    }

    refreshTools();
    _refreshTools[transport] = refreshTools;
    final sub = controller.models.changes.listen((_) => refreshTools());
    final prevClose = mcp.server.onclose;
    mcp.server.onclose = () {
      unawaited(sub.cancel());
      prevClose?.call();
    };
    // Application validation preserves structured failures, including bad input.
    mcp.server.setRequestHandler<JsonRpcCallToolRequest>(
      'tools/call',
      (request, extra) async {
        final call = request.callParams;
        if (call.name == discoveryToolName) return _discover(call.arguments);
        if (call.name != toolName && call.name != batchToolName) {
          throw McpError(
            ErrorCode.invalidParams.value,
            'Unknown tool: ${call.name}',
          );
        }
        if (request.params?['task'] != null) {
          throw McpError(
            ErrorCode.invalidParams.value,
            'Task augmentation is not supported',
          );
        }
        return _call(call.arguments, extra, typed: call.name == batchToolName);
      },
      (id, params, meta) =>
          JsonRpcCallToolRequest(id: id, params: params!, meta: meta),
    );
    return mcp;
  }

  Future<CallToolResult> _call(
    Map<String, dynamic> args,
    RequestHandlerExtra extra, {
    bool typed = false,
  }) async {
    final protocol =
        extra.protocolVersion ?? Zone.current[_protocolKey] as String?;
    final cancellation = DecisionCancellation();
    final subscription = extra.signal.onAbort.listen(
      (_) => cancellation.cancel(),
    );
    if (extra.signal.aborted) cancellation.cancel();
    final future = _consult(args, cancellation, typed: typed);
    _inflight[cancellation] = future;
    _publish();
    try {
      final result = await future;
      final payload = result.structuredContent!;
      _observe({
        'kind': 'consultation',
        'method': 'tools/call',
        'protocol_version': protocol,
        'rpc_id': extra.requestId,
        'tool': typed ? batchToolName : toolName,
        'model': payload['model'],
        'status': result.isError == true ? 'failed' : 'ok',
      });
      return result;
    } finally {
      unawaited(_inflight.remove(cancellation));
      await subscription.cancel();
      _publish();
    }
  }

  Future<CallToolResult> _consult(
    Map<String, dynamic> args,
    DecisionCancellation cancellation, {
    bool typed = false,
  }) async {
    Map<String, dynamic> payload;
    var failed = false;
    try {
      final parsed = typed
          ? JevModelRequest.parse(args)
          : JevModelRequest.single(args);
      if (_status != CouncilMcpStatus.running) {
        throw const JevRequestException(503, 'service_stopping', 'MCP 服务正在停止');
      }
      payload = Map<String, dynamic>.from(
        await controller.models.decide(
          parsed.model,
          parsed.request,
          cancellation: cancellation,
          debug: parsed.debug,
        ),
      );
    } on JevRequestException catch (error) {
      failed = true;
      payload = Map<String, dynamic>.from(error.toJson());
    } on DecisionProtocolException catch (error) {
      failed = true;
      payload = {
        'error': {'code': 'invalid_input', 'message': error.message},
      };
    } catch (error) {
      failed = true;
      payload = {
        'error': {'code': 'internal_error', 'message': '$error'},
      };
    }
    return CallToolResult(
      content: [TextContent(text: jsonEncode(payload))],
      structuredContent: payload,
      isError: failed,
    );
  }

  Future<CallToolResult> _discover(Map<String, dynamic> args) async {
    try {
      if (args.isNotEmpty) {
        final payload = {
          'error': {'code': 'invalid_input', 'message': '模型发现不接受参数'},
        };
        return CallToolResult(
          content: [TextContent(text: jsonEncode(payload))],
          structuredContent: payload,
          isError: true,
        );
      }
      await controller.models.load();
      await controller.modelRouters?.load().catchError((Object _) {});
      final payload = {
        'object': 'list',
        'data': [
          for (final m in controller.models.discoverableModels) m.toJson(),
        ],
      };
      return CallToolResult(
        content: [TextContent(text: jsonEncode(payload))],
        structuredContent: payload,
      );
    } catch (error) {
      final payload = {
        'error': {'code': 'internal_error', 'message': '$error'},
      };
      return CallToolResult(
        content: [TextContent(text: jsonEncode(payload))],
        structuredContent: payload,
        isError: true,
      );
    }
  }

  Future<void> _rpcError(HttpRequest request, int code, String message) async {
    request.response.statusCode = HttpStatus.badRequest;
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode(
        JsonRpcError(
          id: null,
          error: JsonRpcErrorData(code: code, message: message),
        ).toJson(),
      ),
    );
    await request.response.close();
  }

  void _observe(Map<String, Object?> event) {
    try {
      observer?.call(Map.unmodifiable(event));
    } catch (_) {
      /* Observation cannot change the consultation. */
    }
  }

  void _publish() {
    if (!_changes.isClosed) _changes.add(state);
  }
}

String _newId() => List.generate(
  16,
  (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

const _nonNullJson = <String, dynamic>{
  'type': ['string', 'number', 'boolean', 'object', 'array'],
};
const _batchInputSchema = <String, dynamic>{
  'type': 'object',
  'required': ['model', 'state', 'questions'],
  'additionalProperties': false,
  'properties': {
    'model': {'type': 'string', 'minLength': 1},
    'state': _nonNullJson,
    'images': {
      'type': ['array', 'null'],
      'maxItems': 0,
    },
    'stream': {'type': 'boolean', 'const': false},
    'debug': {'type': 'boolean', 'default': false},
    'questions': {
      'type': 'object',
      'minProperties': 1,
      'maxProperties': 32,
      'propertyNames': {'type': 'string', 'pattern': r'\S'},
      'additionalProperties': {
        'type': 'object',
        'required': ['type', 'instructions'],
        'additionalProperties': false,
        'properties': {
          'type': {
            'type': 'string',
            'enum': ['choice', 'score', 'noul'],
          },
          'instructions': _nonNullJson,
          'criteria': {},
        },
        'oneOf': [
          {
            'required': ['criteria'],
            'properties': {
              'type': {'const': 'choice'},
              'criteria': {
                'type': 'object',
                'minProperties': 1,
                'maxProperties': 255,
                'propertyNames': {'type': 'string', 'pattern': r'\S'},
                'additionalProperties': {},
              },
            },
          },
          {
            'required': ['criteria'],
            'properties': {
              'type': {'const': 'score'},
              'criteria': {
                'type': 'array',
                'minItems': 2,
                'maxItems': 10,
                'items': {},
              },
            },
          },
          {
            'properties': {
              'type': {'const': 'noul'},
              'criteria': {
                'type': ['object', 'null'],
                'additionalProperties': {},
              },
            },
          },
        ],
      },
    },
  },
};
const _inputSchema = <String, dynamic>{
  'type': 'object',
  'required': ['model', 'state', 'options'],
  'additionalProperties': false,
  'properties': {
    'model': {'type': 'string', 'minLength': 1},
    'state': _nonNullJson,
    'instructions': _nonNullJson,
    'debug': {'type': 'boolean', 'default': false},
    'options': {
      'type': 'array',
      'minItems': 1,
      'maxItems': 255,
      'items': {
        'type': 'object',
        'required': ['id', 'text'],
        'additionalProperties': false,
        'properties': {
          'id': {'type': 'string', 'pattern': r'\S'},
          'text': {},
        },
      },
    },
  },
};
const _outputSchema = <String, dynamic>{
  'type': 'object',
  'anyOf': [
    {
      'required': ['model', 'answers', 'usage'],
    },
    {
      'required': ['error'],
    },
  ],
  'properties': {
    'model': {'type': 'string'},
    'answers': {
      'type': 'object',
      'additionalProperties': {'type': 'object'},
    },
    'usage': {
      'type': 'object',
      'required': ['input_tokens', 'output_tokens'],
      'properties': {
        'input_tokens': {'type': 'integer', 'minimum': 0},
        'output_tokens': {'type': 'integer', 'const': 0},
      },
    },
    'debug': {'type': 'object'},
    'error': {
      'type': 'object',
      'required': ['code', 'message'],
      'properties': {
        'code': {'type': 'string'},
        'message': {'type': 'string'},
      },
    },
  },
};
const _batchOutputSchema = _outputSchema;
