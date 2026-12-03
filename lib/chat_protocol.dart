import 'dart:convert';

import 'generation_configuration.dart';
import 'generation_seed.dart';

/// One typed message of a public chat request. Roles are closed.
class TextMessage {
  TextMessage({required this.role, required this.content}) {
    if (!_roles.contains(role)) {
      throw const TextProtocolException('消息角色仅支持 system/user/assistant');
    }
    if (content.trim().isEmpty) {
      throw const TextProtocolException('消息内容不能为空');
    }
  }
  static const _roles = {'system', 'user', 'assistant'};
  final String role;
  final String content;
}

/// Text chat, optionally streamed. Never implicitly loads a model.
class TextRequest {
  factory TextRequest({required String prompt, int maxTokens = 32}) {
    if (prompt.trim().isEmpty || maxTokens < 1) {
      throw const TextProtocolException('需要非空文本与正整数生成 token 上限');
    }
    return TextRequest.messages(
      messages: [TextMessage(role: 'user', content: prompt)],
      maxTokens: maxTokens,
      temperature: 0,
    );
  }

  TextRequest.messages({
    required List<TextMessage> messages,
    int? maxTokens,
    double? temperature,
    double? topP,
    GenerationConfiguration? parameters,
  }) : messages = List.unmodifiable(messages) {
    if (messages.isEmpty) {
      throw const TextProtocolException('需要至少一条消息');
    }
    try {
      this.parameters = GenerationConfiguration({
        ...?parameters?.values,
        'max_tokens': ?maxTokens,
        'temperature': ?temperature,
        'top_p': ?topP,
      });
    } on FormatException catch (error) {
      throw TextProtocolException(error.message);
    }
  }

  final List<TextMessage> messages;
  late final GenerationConfiguration parameters;
  int? get maxTokens => parameters.values['max_tokens'] as int?;
  double? get temperature =>
      (parameters.values['temperature'] as num?)?.toDouble();
  double? get topP => (parameters.values['top_p'] as num?)?.toDouble();

  TextRequest withDefaults(GenerationConfiguration defaults) =>
      TextRequest.messages(
        messages: messages,
        parameters: defaults.withOverrides(parameters),
      );

  String encodeChat({
    required String model,
    bool stream = false,
    bool splash = false,
    bool unlimitedAsNegativeOne = false,
  }) => encodeGenerationRequest(
    toChat(
      model: model,
      stream: stream,
      splash: splash,
      unlimitedAsNegativeOne: unlimitedAsNegativeOne,
    ),
  );

  Map<String, Object> toChat({
    required String model,
    bool stream = false,
    bool splash = false,
    bool unlimitedAsNegativeOne = false,
  }) {
    return {
      'model': model,
      'messages': [
        for (final message in messages)
          {'role': message.role, 'content': message.content},
      ],
      'stream': stream,
      if (stream) 'stream_options': {'include_usage': true},
      ...parameters.nativeValues(
        splash: splash,
        unlimitedAsNegativeOne: unlimitedAsNegativeOne,
      ),
    };
  }
}

class TextResult {
  const TextResult._({
    required this.model,
    required this.text,
    required this.finishReason,
    required this.outputTokens,
    required this.usage,
    required this.rawResponse,
  });
  final String model;
  final String text;
  final String finishReason;
  final int outputTokens;
  final Map<String, Object?> usage;
  final String rawResponse;

  static TextResult parse(String raw, {String? expectedModel}) {
    try {
      final value = jsonDecode(raw);
      if (value is! Map ||
          value['model'] is! String ||
          (expectedModel != null && value['model'] != expectedModel)) {
        throw const TextProtocolException('文本响应无法绑定到所选实例');
      }
      final choices = value['choices'];
      final usage = value['usage'];
      if (choices is! List ||
          choices.length != 1 ||
          choices.single is! Map ||
          usage is! Map) {
        throw const TextProtocolException('文本响应需要单个生成结果与实际用量');
      }
      final choice = choices.single as Map;
      final message = choice['message'];
      final finish = choice['finish_reason'];
      final tokens = usage['completion_tokens'];
      if (choice['index'] != 0 ||
          message is! Map ||
          message['role'] != 'assistant' ||
          !['stop', 'length'].contains(finish) ||
          tokens is! int ||
          tokens <= 0) {
        throw const TextProtocolException('响应不是已完成的非空文本生成');
      }
      final content = message['content'];
      if (content == null || content is String && content.trim().isEmpty) {
        throw const TextProtocolException(
          TextProtocolException.emptyTextMessage,
        );
      }
      if (content is! String) {
        throw const TextProtocolException('文本响应的正文需要是字符串');
      }
      return TextResult._(
        model: value['model'] as String,
        text: content,
        finishReason: finish as String,
        outputTokens: tokens,
        usage: Map<String, Object?>.from(usage),
        rawResponse: raw,
      );
    } on FormatException {
      throw const TextProtocolException('文本响应不是有效 JSON');
    }
  }
}

/// A delta is provisional; only a terminal result represents completed work.
class TextStreamEvent {
  const TextStreamEvent.delta(this.delta) : result = null;
  const TextStreamEvent.complete(this.result) : delta = '';
  final String delta;
  final TextResult? result;
}

/// Production incremental codec. Each SSE data event must bind to the alias.
class TextStreamDecoder {
  TextStreamDecoder({String? expectedModel, this.requireUsage = true})
    : _model = expectedModel;
  final bool requireUsage;
  String? _model;
  final _text = StringBuffer();
  final _raw = StringBuffer();
  String? _finish;
  int? _tokens;
  Map<String, Object?>? _usage;
  bool _hasReasoning = false;
  bool _done = false;
  String get rawResponse => _raw.toString();

  TextStreamEvent? add(String data) {
    if (_done) throw const TextProtocolException('文本流在 DONE 后仍有数据');
    _raw.writeln('data: $data\n');
    if (data.trim() == '[DONE]') {
      if (_finish == null ||
          (requireUsage && _tokens == null) ||
          (!_hasReasoning && _text.toString().trim().isEmpty)) {
        throw const TextProtocolException('文本流缺少实际生成、结束原因或用量');
      }
      _done = true;
      return null;
    }
    final dynamic value;
    try {
      value = jsonDecode(data);
    } on FormatException {
      throw const TextProtocolException('文本流数据不是有效 JSON');
    }
    final error = value is Map ? value['error'] : null;
    if (error is Map) {
      throw const TextProtocolException('上游引擎报告生成失败');
    }
    if (value is! Map ||
        value['model'] is! String ||
        (_model != null && value['model'] != _model)) {
      throw const TextProtocolException('文本流响应无法绑定到所选实例');
    }
    _model ??= value['model'] as String;
    final choices = value['choices'];
    if (choices is! List || choices.length > 1) {
      throw const TextProtocolException('文本流需要单个生成结果');
    }
    String? content;
    if (choices.isNotEmpty) {
      final choice = choices.single;
      if (choice is! Map ||
          choice['index'] != 0 ||
          choice['delta'] is! Map ||
          _finish != null) {
        throw const TextProtocolException('文本流生成帧不合法或重复结束');
      }
      final delta = choice['delta'] as Map;
      final role = delta['role'];
      final text = delta['content'];
      final thought = delta['reasoning_content'] ?? delta['reasoning'];
      if ((role != null && role != 'assistant') ||
          (text != null && text is! String) ||
          (thought != null && thought is! String)) {
        throw const TextProtocolException('文本流不是 assistant 文本');
      }
      content = text as String?;
      if (thought is String && thought.trim().isNotEmpty) {
        _hasReasoning = true;
      }
      final finish = choice['finish_reason'];
      if (finish != null) {
        if (!['stop', 'length'].contains(finish)) {
          throw const TextProtocolException('文本流结束原因不合法');
        }
        _finish = finish as String;
      }
      if (content != null) _text.write(content);
    }
    final usage = value['usage'];
    if (usage != null) {
      if (usage is! Map ||
          usage['completion_tokens'] is! int ||
          (usage['completion_tokens'] as int) <= 0 ||
          _tokens != null ||
          _finish == null) {
        throw const TextProtocolException('文本流缺少正整数实际用量或重复用量');
      }
      _tokens = usage['completion_tokens'] as int;
      _usage = Map<String, Object?>.from(usage);
    } else if (choices.isEmpty) {
      throw const TextProtocolException('文本流空结果帧缺少实际用量');
    }
    return content == null || content.isEmpty
        ? null
        : TextStreamEvent.delta(content);
  }

  TextResult finish() {
    if (!_done) throw const TextProtocolException('文本流未完整结束，缺少上游 DONE');
    return TextResult._(
      model: _model!,
      text: _text.toString(),
      finishReason: _finish!,
      outputTokens: _tokens ?? 0,
      usage: _usage ?? const {},
      rawResponse: rawResponse,
    );
  }
}

class TextProtocolException implements Exception {
  const TextProtocolException(this.message);
  static const emptyTextMessage = '响应未包含非空正文';
  final String message;
  @override
  String toString() => message;
}
