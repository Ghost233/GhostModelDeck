import 'engine_runtime.dart';
import 'engine_parameter_definitions.dart';

enum EngineHelpStatus { notRead, available, partial, unavailable }

class EngineParameterDescription {
  EngineParameterDescription({
    required List<String> names,
    this.valueHint = '',
    this.description = '',
  }) : names = List.unmodifiable(names);

  final List<String> names;
  final String valueHint;
  final String description;

  List<String> get explicitChoices {
    final match = RegExp(
      r'^\{([^}]+)\}$|^\[([^\]]+\|[^\]]+)\]$|^<([^>]+\|[^>]+)>$',
    ).firstMatch(valueHint);
    final values = match?.group(1) ?? match?.group(2) ?? match?.group(3);
    return values
            ?.split(RegExp(r'[,|]'))
            .map((value) => value.trim())
            .toList() ??
        <String>[];
  }
}

/// Observations for one current executable version; never persisted as rules.
class EngineParameterRecognition {
  EngineParameterRecognition._({
    required this.family,
    required this.version,
    required this.executablePath,
    required this.contentFingerprint,
    required this.hasObservedHelp,
    required this.status,
    required Map<String, EngineParameterDescription> parameters,
    required Map<String, String> aliases,
    required List<String> notices,
    Set<String> observedNames = const {},
  }) : parameters = Map.unmodifiable(parameters),
       _aliases = Map.unmodifiable(aliases),
       notices = List.unmodifiable(notices),
       _observedNames = Set.unmodifiable(observedNames);

  final EngineFamily family;
  final String? version;
  final String? executablePath;
  final String? contentFingerprint;
  final bool hasObservedHelp;
  final EngineHelpStatus status;
  final Map<String, EngineParameterDescription> parameters;
  final Map<String, String> _aliases;
  final List<String> notices;
  final Set<String> _observedNames;

  bool get supportsSplashActivations =>
      family == EngineFamily.splash && _observedNames.contains('--activations');

  bool get supportsSplashNvfp4Kv => supportsSplashKvFormatChoice('nvfp4');

  bool supportsSplashKvFormatChoice(String choice) =>
      supportsSplashOption('--kv-format') &&
      parameters['--kv-format']!.explicitChoices.contains(choice);

  /// A positive CLI anchor distinguishes the held-model interface from partial
  /// older help; built-in tokenizer rules remain for managed-input stripping.
  bool get usesSplashModelRootTokenizer =>
      family == EngineFamily.splash &&
      _splashModelRootTokenizer(_observedNames);

  bool supportsSplashOption(String name) =>
      family == EngineFamily.splash && _observedNames.contains(name);

  bool get supportsWebUiSwitch =>
      (family == EngineFamily.splash || family == EngineFamily.llamaCpp) &&
      (!hasObservedHelp || _observedNames.contains('--no-webui'));

  bool get usesSplashChatTemplateFile =>
      supportsSplashOption('--chat-template-file');

  static bool _splashModelRootTokenizer(Set<String> names) =>
      names.containsAll({'--model', '--binary'}) &&
      (names.contains('--chat-template') ||
          names.contains('--chat-template-file')) &&
      !names.contains('--tokenizer');

  /// The unified memory planner replaces these controls. Older custom engines
  /// that still advertise them keep receiving the user's original values.
  bool isRetiredSplashMemoryOption(String name) =>
      family == EngineFamily.splash &&
      _observedNames.contains('--sparse-kv-memory') &&
      _observedNames.contains('--verify-rows') &&
      const {'--moe-memory-pressure', '--host-memory-reserve'}.contains(name) &&
      !_observedNames.contains(name);

  static const _llamaAliases = {
    '-c': '--ctx-size',
    '-b': '--batch-size',
    '-ub': '--ubatch-size',
    '-np': '--parallel',
    '-ngl': '--n-gpu-layers',
    '--gpu-layers': '--n-gpu-layers',
    '-dev': '--device',
    '-m': '--model',
    '-a': '--alias',
    '-t': '--threads',
    '-tb': '--threads-batch',
    '-fa': '--flash-attn',
    '-ctk': '--cache-type-k',
    '-ctv': '--cache-type-v',
    '-mu': '--model-url',
    '-dr': '--docker-repo',
    '-hf': '--hf-repo',
    '-hfr': '--hf-repo',
    '-hff': '--hf-file',
    '-hft': '--hf-token',
    '-md': '--spec-draft-model',
    '--model-draft': '--spec-draft-model',
    '-hfd': '--spec-draft-hf',
    '-hfrd': '--spec-draft-hf',
    '--hf-repo-draft': '--spec-draft-hf',
    '-ngld': '--spec-draft-ngl',
    '--gpu-layers-draft': '--spec-draft-ngl',
    '--n-gpu-layers-draft': '--spec-draft-ngl',
    '-devd': '--spec-draft-device',
    '--device-draft': '--spec-draft-device',
    '-td': '--spec-draft-threads',
    '--threads-draft': '--spec-draft-threads',
    '-tbd': '--spec-draft-threads-batch',
    '--threads-batch-draft': '--spec-draft-threads-batch',
    '-ctkd': '--spec-draft-type-k',
    '--cache-type-k-draft': '--spec-draft-type-k',
    '-ctvd': '--spec-draft-type-v',
    '--cache-type-v-draft': '--spec-draft-type-v',
    '--draft-p-min': '--spec-draft-p-min',
  };
  static const _llamaDescriptions = {
    '--no-webui': '内置 Web UI',
    '--ctx-size': '上下文大小',
    '--batch-size': '批量大小',
    '--ubatch-size': '微批量大小',
    '--parallel': '并行数量',
    '--n-gpu-layers': 'GPU 层数',
    '--device': '设备',
    '--model': '软件管理的模型路径',
    '--alias': '软件管理的模型标识',
    '--host': '软件管理的监听地址',
    '--port': '软件管理的监听端口',
    '--spec-type': '软件管理的实际推测模式',
    '--spec-draft-model': '软件管理的本地草稿模型',
    '--spec-draft-hf': '草稿来源由本地模型配置管理',
  };
  static const _splashDescriptions = {
    '--model': '软件管理的 Splash 模型身份',
    '--tokenizer': '软件管理的本地 tokenizer 目录',
    '--binary': '软件管理的 Splash 原生程序',
    '--host': '软件管理的监听地址',
    '--port': '软件管理的监听端口',
    '--served-model-name': '软件管理的服务模型标识',
    '--max-context': '最大上下文；auto 或正整数，可用 K（1024）或 M（1000000）',
    '--max-memory': '最大内存；auto 或容量，带 K/M/G 单位时支持小数',
    '--kv-format': 'KV 缓存格式；可选值以当前引擎帮助为准',
    '--state-format': '循环状态格式，支持的取值以引擎帮助为准',
    '--activations': '激活精度，支持的取值以引擎帮助为准',
    '--queue-size': '同时接纳请求数，包含运行和等待的请求',
    '--help': '显示当前引擎帮助',
  };

  factory EngineParameterRecognition.builtIn({
    EngineFamily family = EngineFamily.llamaCpp,
    String? version,
    String? executablePath,
    String? contentFingerprint,
    String? notice,
  }) {
    final descriptions = family == EngineFamily.splash
        ? _splashDescriptions
        : family == EngineFamily.llamaCpp
        ? _llamaDescriptions
        : family == EngineFamily.llamaCppOmni
        ? {
            for (final field in EngineParameterDefinitions.omni)
              field.name: field.help.isEmpty ? field.label : field.help,
          }
        : family == EngineFamily.ghostAneEmbed
        ? {
            for (final field in EngineParameterDefinitions.ghostAneEmbed)
              field.name: field.help.isEmpty ? field.label : field.help,
          }
        : const {
            '--model-dir': '模型池目录',
            '--host': '监听地址',
            '--port': '监听端口',
            '--base-path': '私有数据目录',
            '--no-hf-cache': '关闭 HF 缓存发现',
            '--api-key': '软件管理的鉴权凭据',
            '--max-concurrent-requests': '最大并发请求数',
            '--memory-guard': '内存保护级别',
            '--hot-cache-max-size': '内存缓存上限',
          };
    final aliases = family == EngineFamily.splash
        ? const {'--alias': '--served-model-name'}
        : family == EngineFamily.llamaCpp
        ? _llamaAliases
        : family == EngineFamily.llamaCppOmni
        ? const {
            '-c': '--ctx-size',
            '-m': '--model',
            '--n-gpu-layers': '--gpu-layers',
            '-ctk': '--cache-type-k',
            '-ctv': '--cache-type-v',
            '-fa': '--flash-attn',
            '-ngl': '--gpu-layers',
            '-b': '--batch-size',
            '-ub': '--ubatch-size',
            '-t': '--threads',
            '-s': '--seed',
          }
        : family == EngineFamily.ghostAneEmbed
        ? const {
            '-m': '--model',
            '-a': '--alias',
            '-c': '--ctx-size',
            '-np': '--parallel',
            '-to': '--timeout',
            '-mm': '--mmproj',
            '--embeddings': '--embedding',
            '--preload-all': '--preload-modalities',
            '--idle-unload-seconds': '--modality-idle-timeout',
          }
        : const <String, String>{};
    final parameters = <String, EngineParameterDescription>{};
    for (final entry in descriptions.entries) {
      final description = EngineParameterDescription(
        names: [
          entry.key,
          ...aliases.keys.where((key) => aliases[key] == entry.key),
        ],
        description: entry.value,
      );
      for (final name in description.names) {
        parameters[name] = description;
      }
    }
    return EngineParameterRecognition._(
      family: family,
      version: version,
      executablePath: executablePath,
      contentFingerprint: contentFingerprint,
      hasObservedHelp: false,
      status: notice == null
          ? EngineHelpStatus.notRead
          : EngineHelpStatus.unavailable,
      parameters: parameters,
      aliases: aliases,
      notices: notice == null ? const [] : [notice],
    );
  }

  factory EngineParameterRecognition.fromHelp(
    String help, {
    required String version,
    String? executablePath,
    String? contentFingerprint,
    EngineFamily family = EngineFamily.llamaCpp,
    EngineParameterRecognition? previous,
  }) {
    final builtIn = EngineParameterRecognition.builtIn(
      family: family,
      version: version,
      executablePath: executablePath,
      contentFingerprint: contentFingerprint,
    );
    final retained =
        previous != null &&
            previous.hasObservedHelp &&
            executablePath != null &&
            previous.family == family &&
            previous.executablePath == executablePath &&
            previous.contentFingerprint == contentFingerprint &&
            (contentFingerprint != null || previous.version == version)
        ? previous
        : null;
    final parameters = {...builtIn.parameters, ...?retained?.parameters};
    final aliases = {...?retained?._aliases, ...builtIn._aliases};
    final rows = <EngineParameterDescription>[];
    List<String>? names;
    var valueHint = '';
    final description = <String>[];
    var unsupported = false;
    void finish() {
      if (names != null) {
        rows.add(
          EngineParameterDescription(
            names: names!,
            valueHint: valueHint,
            description: description.join(' '),
          ),
        );
      }
      names = null;
      valueHint = '';
      description.clear();
    }

    for (final rawLine in help.split('\n')) {
      final line = rawLine.endsWith('\r')
          ? rawLine.substring(0, rawLine.length - 1)
          : rawLine;
      final match = !line.startsWith('-----')
          ? _optionRow.firstMatch(line)
          : null;
      if (match != null) {
        finish();
        final parsed = _parseOptionRow(line.trimLeft());
        if (parsed == null) {
          unsupported = true;
          names = null;
          valueHint = '';
          continue;
        }
        names = parsed.names;
        valueHint = parsed.valueHint;
        description.addAll(parsed.description);
      } else if (names != null && RegExp(r'^\s{4,}\S').hasMatch(line)) {
        description.add(line.trim());
      } else {
        if (line.trimLeft().startsWith('-') && !line.startsWith('-----')) {
          unsupported = true;
        }
        finish();
      }
    }
    finish();
    final observedNames = <String>{};
    for (final row in rows) {
      observedNames.addAll(row.names);
      for (final name in row.names) {
        parameters[name] = row;
      }
      // Help lists positive and negative switches together. They are not aliases.
      if (row.names.any(
        (name) => name.startsWith('--no-') || name.startsWith('-no-'),
      )) {
        if (row.valueHint.isEmpty) {
          // Short spellings precede the long switch they control. Keep the
          // positive and negative destinations distinct.
          for (var index = 0; index < row.names.length; index++) {
            final name = row.names[index];
            if (name.startsWith('--') || builtIn.parameters.containsKey(name)) {
              continue;
            }
            final target = row.names
                .skip(index + 1)
                .where((option) => option.startsWith('--'))
                .firstOrNull;
            if (target != null) aliases[name] = aliases[target] ?? target;
          }
        }
        continue;
      }
      final known = row.names
          .map((name) => aliases[name] ?? name)
          .where(
            (name) =>
                builtIn.parameters.containsKey(name) ||
                (retained?.parameters.containsKey(name) ?? false),
          )
          .toSet();
      if (known.length > 1) {
        unsupported = true;
        continue;
      }
      final canonical =
          known.singleOrNull ??
          row.names.firstWhere(
            (name) => name.startsWith('--'),
            orElse: () => row.names.first,
          );
      for (final name in row.names) {
        if (!builtIn.parameters.containsKey(name)) aliases[name] = canonical;
      }
    }
    final missing =
        (family == EngineFamily.llamaCpp
                ? _llamaDescriptions.keys
                : family == EngineFamily.splash
                ? _splashDescriptions.keys
                : family == EngineFamily.llamaCppOmni
                ? [
                    for (final field in EngineParameterDefinitions.omni)
                      if (!field.name.startsWith('--omni-')) field.name,
                  ]
                : builtIn.parameters.keys)
            .where(
              (name) =>
                  !observedNames.contains(name) &&
                  !const {'--activations', '--state-format'}.contains(name) &&
                  !(family == EngineFamily.splash &&
                      name == '--tokenizer' &&
                      _splashModelRootTokenizer(observedNames)),
            )
            .toList();
    final notices = <String>[];
    final status = rows.isEmpty
        ? EngineHelpStatus.unavailable
        : unsupported || missing.isNotEmpty
        ? EngineHelpStatus.partial
        : EngineHelpStatus.available;
    if (rows.isEmpty) {
      notices.add('当前版本帮助信息无法解析，继续使用已有识别规则。');
    } else if (status == EngineHelpStatus.partial) {
      notices.add('当前版本帮助信息只能部分识别，未识别内容保留并交由引擎判断。');
    }
    if (missing.isNotEmpty) {
      notices.add('当前帮助未列出 ${missing.join('、')}；保留内置规则与原配置，请核对版本差异。');
    }
    if (retained != null && status != EngineHelpStatus.available) {
      notices.add('沿用同一路径与版本上次读取的可用帮助规则，不自动改写配置。');
    }
    return EngineParameterRecognition._(
      family: family,
      version: version,
      executablePath: executablePath,
      contentFingerprint: contentFingerprint,
      hasObservedHelp: rows.isNotEmpty || retained != null,
      status: status,
      parameters: parameters,
      aliases: aliases,
      notices: notices,
      observedNames: {...?retained?._observedNames, ...observedNames},
    );
  }

  static final _optionRow = RegExp(r'^\s{0,2}(-{1,2}[A-Za-z][A-Za-z0-9_-]*)');
  static final _optionSpec = RegExp(
    r'^(-{1,2}[A-Za-z][A-Za-z0-9_-]*)(?:(?:\s*=|\s+)(.+))?$',
  );
  static final _embeddedOption = RegExp(r'(?:^|\s)-{1,2}[A-Za-z]');

  static ({List<String> names, String valueHint, List<String> description})?
  _parseOptionRow(String trimmedLine) {
    final columns = trimmedLine.split(RegExp(r'\s{2,}'));
    final head = columns.first;
    final specs = _splitOptionSpecs(head);
    final names = <String>[];
    var valueHint = '';
    for (final spec in specs) {
      final match = _optionSpec.firstMatch(spec);
      if (match == null) return null;
      final optionName = match.group(1)!;
      final hint = match.group(2)?.trim() ?? '';
      if (hint.isNotEmpty && _containsUnbracketedOption(hint)) return null;
      names.add(optionName);
      if (hint.isNotEmpty) valueHint = hint;
    }
    if (names.isEmpty) return null;
    return (
      names: names,
      valueHint: valueHint,
      description: columns.skip(1).toList(),
    );
  }

  static List<String> _splitOptionSpecs(String head) {
    final specs = <String>[];
    var start = 0;
    var depth = 0;
    for (var i = 0; i < head.length; i++) {
      final ch = head[i];
      if (ch == '{' || ch == '[' || ch == '<' || ch == '(') {
        depth++;
      } else if ((ch == '}' || ch == ']' || ch == '>' || ch == ')') &&
          depth > 0) {
        depth--;
      } else if (ch == ',' && depth == 0) {
        final rest = head.substring(i + 1).trimLeft();
        if (RegExp(r'^-{1,2}[A-Za-z]').hasMatch(rest)) {
          specs.add(head.substring(start, i).trim());
          start = i + 1;
        }
      }
    }
    specs.add(head.substring(start).trim());
    return specs;
  }

  static bool _containsUnbracketedOption(String hint) {
    final buffer = StringBuffer();
    var depth = 0;
    for (var i = 0; i < hint.length; i++) {
      final ch = hint[i];
      if (ch == '{' || ch == '[' || ch == '<' || ch == '(') {
        depth++;
      } else if ((ch == '}' || ch == ']' || ch == '>' || ch == ')') &&
          depth > 0) {
        depth--;
      } else if (depth == 0) {
        buffer.write(ch);
      }
    }
    return _embeddedOption.hasMatch(buffer.toString());
  }

  String _nativeName(String name) {
    if (family == EngineFamily.llamaCpp && name.startsWith('--')) {
      return name.replaceAll('_', '-');
    }
    if (family != EngineFamily.splash ||
        !name.startsWith('--') ||
        name.length <= 2 ||
        parameters.containsKey(name)) {
      return name;
    }
    final matches = _observedNames.where(
      (option) => option.startsWith('--') && option.startsWith(name),
    );
    if (matches.length == 1) return matches.single;
    // Recognize saved abbreviations before rereading the installed CLI help.
    if (matches.isEmpty) {
      final known = parameters.keys
          .where((option) => option.startsWith(name))
          .singleOrNull;
      if (const {
        '--activations',
        '--state-format',
        '--kv-format',
      }.contains(known)) {
        return known!;
      }
    }
    return name;
  }

  String canonicalName(String name) {
    final normalized = _nativeName(name);
    return _aliases[normalized] ?? normalized;
  }

  bool recognizes(String name) => parameters.containsKey(_nativeName(name));
  EngineParameterDescription? descriptionFor(String name) =>
      parameters[_nativeName(name)];

  EngineParameterRecognition withReadFailure({
    required String version,
    required String notice,
  }) => EngineParameterRecognition._(
    family: family,
    version: version,
    executablePath: executablePath,
    contentFingerprint: contentFingerprint,
    hasObservedHelp: hasObservedHelp,
    status: EngineHelpStatus.unavailable,
    parameters: parameters,
    aliases: _aliases,
    observedNames: _observedNames,
    notices: [
      ...{...notices, notice},
    ],
  );
}
