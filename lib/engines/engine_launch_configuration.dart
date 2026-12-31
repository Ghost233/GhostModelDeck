import 'dart:convert';

import 'launch_argument_text.dart';
import 'engine_runtime.dart';
import 'engine_parameter_recognition.dart';
import 'generation_configuration.dart';
import 'omni_engine_models.dart';
import '../gateway/jev_debug.dart';
import 'engine_parameter_definitions.dart';

import 'drafter_configuration.dart';
export 'drafter_configuration.dart';

export 'launch_argument_text.dart' show LaunchArgumentTextException;

typedef SplashVision = ({bool enabled, String? projector});

class EngineLaunchConfiguration {
  EngineLaunchConfiguration({
    Map<String, String>? formValues,
    this.family = EngineFamily.llamaCpp,
    this.argumentText = '',
    this.drafter,
    this.splashVision = (enabled: false, projector: null),
    this.generation = const GenerationConfiguration.empty(),
  }) : formValues = Map.unmodifiable(
         formValues ??
             (family == EngineFamily.llamaCpp
                 ? initialValues
                 : family == EngineFamily.llamaCppOmni
                 ? OmniDefaults.defaultFormValues()
                 : const <String, String>{}),
       );

  static Map<String, String> get formLabels => {
    for (final key in initialValues.keys)
      key: labelsFor(EngineFamily.llamaCpp)[key] ?? key,
  };
  static const initialValues = {
    '--ctx-size': '4096',
    '--batch-size': '4096',
    '--ubatch-size': '4096',
    '--parallel': '1',
    '--n-gpu-layers': '99',
    '--device': 'MTL0',
  };

  static Map<String, String> get omlxFormLabels => labelsFor(EngineFamily.omlx);
  static Map<String, String> get splashFormLabels {
    final all = labelsFor(EngineFamily.splash);
    return {
      for (final key in const [
        '--max-context',
        '--max-memory',
        '--kv-format',
        '--queue-size',
      ])
        if (all.containsKey(key)) key: all[key]!,
    };
  }

  static Map<String, String> labelsFor(EngineFamily family) => {
    for (final field in EngineParameterDefinitions.known(family))
      if (!field.managed) field.name: field.label,
  };

  final EngineFamily family;
  final Map<String, String> formValues;
  final String argumentText;

  /// Null preserves an unmigrated selection; false explicitly ignores old drafts.
  final DrafterConfiguration? drafter;
  final SplashVision splashVision;
  final GenerationConfiguration generation;

  /// Request defaults do not change the identity of a loaded configuration.
  String get loadingIdentity => jsonEncode({
    'family': family.name,
    'formValues': {
      for (final key in formValues.keys.toList()..sort())
        if (formValues[key]!.isNotEmpty) key: formValues[key],
    },
    'argumentText': argumentText,
    'drafter': drafter?.toJson(),
    if (splashVision.enabled) 'splashVision': splashVision.projector ?? true,
  });
  void validateArgumentText() => parseLaunchArgumentText(argumentText);

  /// Old CLI values are repair hints, never an implicit model selection.
  DrafterConfiguration? get legacyLlamaDrafter {
    if (family != EngineFamily.llamaCpp || drafter != null) return null;
    final List<LaunchArgumentToken> tokens;
    try {
      tokens = parseLaunchArgumentText(argumentText);
    } on LaunchArgumentTextException {
      return null;
    }
    final rules = EngineParameterRecognition.builtIn();
    var found = false;
    String? path;
    String? mode;
    for (var index = 0; index < tokens.length; index++) {
      final parts = tokens[index].value.split('=');
      final name = rules.canonicalName(parts.first);
      final value = parts.length > 1
          ? parts.skip(1).join('=')
          : index + 1 < tokens.length
          ? tokens[index + 1].value
          : '';
      if (['--spec-draft-model', '--spec-draft-hf'].contains(name) ||
          ['--fim-qwen-7b-spec', '--fim-qwen-14b-spec'].contains(name)) {
        found = true;
      }
      if (name == '--spec-draft-model' && value.startsWith('/')) path = value;
      if (name == '--spec-type') {
        final drafts = value
            .split(',')
            .where((v) => v.startsWith('draft-'))
            .toList();
        if (drafts.isNotEmpty) found = true;
        if (drafts.length == 1 &&
            DrafterConfiguration.modes.containsKey(drafts.single)) {
          mode = drafts.single;
        }
      }
    }
    return found
        ? DrafterConfiguration(enabled: true, path: path, mode: mode)
        : null;
  }

  static const _llamaModelSources = {
    '--hf-repo',
    '--hf-file',
    '--hf-token',
    '--model-url',
    '--docker-repo',
    '--spec-draft-model',
    '--spec-draft-hf',
    '--models-dir',
    '--models-preset',
  };
  static const _llamaModelPresets = {
    '--fim-qwen-1.5b-default',
    '--fim-qwen-3b-default',
    '--fim-qwen-7b-default',
    '--fim-qwen-7b-spec',
    '--fim-qwen-14b-spec',
    '--fim-qwen-30b-default',
  };

  int? get contextLength => contextLengthFor();

  int? contextLengthFor({EngineParameterRecognition? recognition}) {
    if (family == EngineFamily.omlx) return null;
    final name = family == EngineFamily.splash ? '--max-context' : '--ctx-size';
    final normalized = argumentValue(
      name,
      recognition: recognition,
    )?.trim().toUpperCase();
    final match = RegExp(
      family == EngineFamily.splash ? r'^(\d+)(K|M)?$' : r'^(\d+)$',
    ).firstMatch(normalized ?? '');
    if (match == null) return null;
    final count = int.tryParse(match[1]!);
    if (count == null || count <= 0) return null;
    return count *
        (match.groupCount > 1
            ? switch (match[2]) {
                'K' => 1024,
                'M' => 1000000,
                _ => 1,
              }
            : 1);
  }

  /// Native inference parallelism; HTTP admission and queue sizes are separate.
  int? get inferenceConcurrency {
    if (family == EngineFamily.llamaCppOmni) return 1;
    if (family != EngineFamily.llamaCpp &&
        family != EngineFamily.ghostAneEmbed) {
      return null;
    }
    final argument = argumentValue('--parallel');
    if (argument == null && family == EngineFamily.ghostAneEmbed) return 1;
    final value = int.tryParse(argument ?? '');
    return value != null && value > 0 ? value : null;
  }

  String? argumentValue(
    String name, {
    EngineParameterRecognition? recognition,
  }) {
    final rules =
        recognition ?? EngineParameterRecognition.builtIn(family: family);
    final List<String> arguments;
    try {
      arguments = command(
        executable: '',
        modelPath: '',
        recognition: rules,
        // Reading one value must not validate unrelated optional features.
        validateSupport: false,
      ).arguments;
    } on LaunchArgumentTextException {
      return null;
    } on FormatException {
      return null;
    }
    final definitions = {
      for (final field in EngineParameterDefinitions.forEngine(
        family,
        recognition: rules,
      ))
        field.name: field,
    };
    final negativeFlags = {
      for (final field in definitions.values)
        if (field.negativeFlag != null)
          rules.canonicalName(field.negativeFlag!),
    };
    final target = rules.canonicalName(name);
    String? value;
    for (var i = 0; i < arguments.length; i++) {
      final token = arguments[i];
      if (token == '--') break;
      final sep = token.indexOf('=');
      final rawOpt = sep < 0 ? token : token.substring(0, sep);
      final canonical = rules.canonicalName(rawOpt);
      if (sep >= 0) {
        if (canonical == target) value = token.substring(sep + 1);
        continue;
      }
      final def = definitions[canonical];
      final desc = rules.descriptionFor(rawOpt);
      final int arity;
      if (def?.kind == ParameterKind.flag ||
          negativeFlags.contains(canonical)) {
        arity = 0;
      } else if (def?.kind == ParameterKind.tuple) {
        arity = def!.valueHints.length;
      } else if (desc != null && desc.valueHint.isNotEmpty) {
        arity = desc.valueHint.split(RegExp(r'\s+')).length;
      } else if (def != null) {
        arity = 1;
      } else if (_looksLikeOption(rawOpt) &&
          i + 1 < arguments.length &&
          !_looksLikeOption(arguments[i + 1])) {
        arity = 1;
      } else {
        arity = 0;
      }
      if (canonical == target) {
        value = arity > 0 && i + 1 < arguments.length ? arguments[i + 1] : null;
      }
      for (var k = 0; k < arity && i + 1 < arguments.length; k++) {
        i++;
      }
    }
    return value;
  }

  EngineLaunchCommand command({
    required String executable,
    required String modelPath,
    String? alias,
    int? port,
    EngineParameterRecognition? recognition,
    List<String> executableArguments = const [],
    Map<String, String> managedArguments = const {},
    bool validateSupport = true,
    bool? hasLesLayout,
  }) {
    final rules =
        recognition ?? EngineParameterRecognition.builtIn(family: family);
    final formValues = {...this.formValues};
    if (family == EngineFamily.llamaCppOmni) {
      final les = OmniLaunchOptions.streamExperts(formValues, hasLesLayout);
      formValues.remove('--omni-weight-loading');
      formValues.remove('--omni-memory-guard');
      for (final name in ['--moe-slot-bank', '--moe-decode-window']) {
        if (!les) {
          formValues.remove(name);
        } else if (formValues[name]?.isNotEmpty != true) {
          formValues[name] = OmniDefaults.defaultFormValues()[name]!;
        }
      }
    }
    const webUiFlag = '--no-webui';
    if (rules.supportsWebUiSwitch && (formValues[webUiFlag]?.isEmpty ?? true)) {
      formValues[webUiFlag] = 'true';
    }
    if (rules.usesSplashChatTemplateFile) {
      final legacy = formValues.remove('--chat-template');
      if (legacy != null &&
          (formValues['--chat-template-file'] ?? '').isEmpty) {
        formValues['--chat-template-file'] = legacy;
      }
    }
    final definitions = {
      for (final field in EngineParameterDefinitions.forEngine(
        family,
        recognition: rules,
      ))
        field.name: field,
    };
    final labels = {
      for (final entry in definitions.entries)
        if (!entry.value.managed) entry.key: entry.value.label,
      for (final key in formValues.keys)
        if (!definitions.containsKey(key)) key: key,
    };
    final configurationOnly = family == EngineFamily.omlx;
    final heldModelTokenizer = rules.usesSplashModelRootTokenizer;
    final tokens = parseLaunchArgumentText(argumentText);
    final ngram = <String>{};
    var textSpecType = false;
    if (family == EngineFamily.llamaCpp) {
      for (var index = 0; index < tokens.length; index++) {
        final parts = tokens[index].value.split('=');
        final canonical = rules.canonicalName(parts.first);
        if (canonical == '--spec-default') {
          textSpecType = true;
          ngram.add('ngram-mod');
          continue;
        }
        if (canonical != '--spec-type') continue;
        textSpecType = true;
        ngram.clear();
        final value = parts.length > 1
            ? parts.skip(1).join('=')
            : index + 1 < tokens.length && _isValue(tokens[index + 1])
            ? tokens[++index].value
            : '';
        ngram.addAll(value.split(',').where((s) => s.startsWith('ngram-')));
      }
      if (!textSpecType) {
        ngram.addAll(
          (formValues['--spec-type'] ?? '')
              .split(',')
              .where((s) => s.startsWith('ngram-')),
        );
        if (formValues['--spec-default'] == 'true') ngram.add('ngram-mod');
      }
    }
    final managed = configurationOnly
        ? {
            '--model-dir': '当前未分配实际模型目录',
            '--host': '当前未分配实际监听地址',
            '--port': '当前未分配实际监听端口',
            '--base-path': '当前未分配私有数据目录',
            '--api-key': '当前未分配软件鉴权凭据',
          }
        : family == EngineFamily.splash
        ? {
            '--model': '<绑定的 Splash 模型身份>',
            '--tokenizer': '<绑定的本地 tokenizer 目录>',
            '--binary': '<已核验的 Splash 原生程序>',
            '--host': '127.0.0.1',
            '--port': port?.toString() ?? '<启动时分配的端口>',
            '--served-model-name': alias ?? '<启动时分配的模型标识>',
            ...managedArguments,
          }
        : family == EngineFamily.llamaCppOmni
        ? {
            '--model': modelPath,
            '--host': '127.0.0.1',
            '--port': port?.toString() ?? '<启动时分配的端口>',
            ...managedArguments,
          }
        : {
            '--model': modelPath,
            '--alias': alias ?? '<启动时分配的模型标识>',
            '--host': '127.0.0.1',
            '--port': port?.toString() ?? '<启动时分配的端口>',
            if (drafter != null || ngram.isNotEmpty)
              '--spec-type': drafter?.enabled == true
                  ? drafter?.mode ?? '<请选择草稿模式>'
                  : ngram.isEmpty
                  ? 'none'
                  : ngram.join(','),
            if (drafter?.enabled == true &&
                drafter?.usesEmbeddedTarget != true &&
                drafter?.path != null)
              '--spec-draft-model': drafter!.path!,
            ...managedArguments,
          };
    String controlledName(String name) {
      final canonical = rules.canonicalName(name);
      if (family != EngineFamily.splash ||
          rules.recognizes(name) ||
          !name.startsWith('--') ||
          name.length <= 2) {
        return canonical;
      }
      var matches =
          {
                ...rules.parameters.keys,
                ...managed.keys,
                ...EngineParameterDefinitions.retiredSplashOptions,
              }
              .where((option) => option.startsWith(name))
              .map(rules.canonicalName)
              .toSet();
      if (matches.isEmpty) {
        matches = definitions.keys
            .where((option) => option.startsWith(name))
            .map(rules.canonicalName)
            .toSet();
      }
      return matches.length == 1 ? matches.single : canonical;
    }

    bool managedForm(String name) {
      final canonical = controlledName(name);
      return managed.containsKey(canonical) ||
          definitions[canonical]?.managed == true ||
          family == EngineFamily.llamaCppOmni &&
              definitions[canonical]?.group == 'omni' ||
          family == EngineFamily.llamaCpp &&
              (_llamaModelSources.contains(canonical) ||
                  _llamaModelPresets.contains(canonical) ||
                  canonical == '--spec-default');
    }

    final arguments = <String>[];
    final managedNames = <String>{};
    final overridden = <String>{};
    final notices = <String>{...rules.notices};
    if (heldModelTokenizer) {
      notices.add('分词器来自 Splash 锁定的模型目录；不传递独立 --tokenizer。');
    }
    String? formatOmission(String name, String? value) {
      if (!validateSupport || family != EngineFamily.splash) return null;
      if (name == '--kv-format') {
        if (const {'q4h', 'q4_0', 'q4_0_unrotated'}.contains(value)) {
          return '当前 Splash 已移除 --kv-format $value。已保留原设置，本次启动省略该值。';
        }
        if (value == 'nvfp4' && !rules.supportsSplashNvfp4Kv) {
          return '当前 Splash 引擎帮助未确认支持 --kv-format nvfp4。已保留原设置，本次启动省略该值。';
        }
        if (value == 'q4_gs32_zpf16' &&
            !rules.supportsSplashKvFormatChoice('q4_gs32_zpf16')) {
          return '当前 Splash 引擎帮助未确认支持 --kv-format q4_gs32_zpf16。已保留原设置，本次启动省略该值。';
        }
        return null;
      }
      if (EngineParameterDefinitions.splashModernOptions.contains(name) &&
          !rules.supportsSplashOption(name)) {
        return '当前 Splash 引擎帮助未确认支持 $name。已保留原设置，本次启动省略该参数。';
      }
      if (name == '--state-format') {
        return value == 'q4h'
            ? '当前 Splash 已移除 --state-format q4h。已保留原设置，本次启动省略该值。'
            : null;
      }
      if (name != '--activations') return null;
      if (value == 'q4h' || value == 'int8') {
        return '当前 Splash 已移除 --activations $value。已保留原设置，本次启动省略该值。';
      }
      return rules.supportsSplashActivations
          ? null
          : '当前 Splash 引擎帮助未确认支持 --activations。已保留原设置，本次启动使用引擎默认激活精度。';
    }

    if (drafter?.enabled == true && ngram.isNotEmpty) {
      notices.add('草稿模型已开启，本次不激活 ngram；文本中的设置仍保留。');
    }
    for (var index = 0; index < tokens.length; index++) {
      var argument = tokens[index].value;
      var name = argument.split('=').first;
      if (name == '--chat-template' && rules.usesSplashChatTemplateFile) {
        argument = '--chat-template-file${argument.substring(name.length)}';
        name = '--chat-template-file';
      }
      var controlled = controlledName(name);
      if (family == EngineFamily.llamaCppOmni &&
          this.formValues['--omni-weight-loading'] == 'mmap' &&
          const {
            '--moe-slot-bank',
            '--moe-decode-window',
            '--moe-prefill-resident',
          }.contains(controlled)) {
        throw FormatException('常规内存映射与 $name 冲突，请移除该文本参数或选择 LES。');
      }
      if (controlled == '--activations' ||
          controlled == '--kv-format' ||
          controlled == '--state-format' ||
          EngineParameterDefinitions.splashModernOptions.contains(controlled)) {
        final separator = argument.indexOf('=');
        final separateValue =
            separator < 0 &&
            index + 1 < tokens.length &&
            _isValue(tokens[index + 1]);
        final value = separator >= 0
            ? argument.substring(separator + 1)
            : separateValue
            ? tokens[index + 1].value
            : null;
        final notice = formatOmission(controlled, value);
        if (notice != null) {
          overridden.add(controlled);
          notices.add(notice);
          if (separateValue) index++;
          continue;
        }
      }
      if (rules.isRetiredSplashMemoryOption(controlled)) {
        notices.add('$name 已由 Splash 统一内存规划替代；原配置保留，不传递此参数。');
        if (!argument.contains('=') &&
            index + 1 < tokens.length &&
            _isValue(tokens[index + 1])) {
          index++;
        }
        continue;
      }
      if (family == EngineFamily.llamaCppOmni &&
          (definitions[controlled]?.group == 'omni' ||
              controlled == '--omni-weight-loading' ||
              controlled == '--omni-memory-guard')) {
        notices.add('$controlled 由 Omni 表单配置；文本设置保留，不进入 CLI 参数。');
        final isFlag = definitions[controlled]?.kind == ParameterKind.flag;
        if (!argument.contains('=') &&
            index + 1 < tokens.length &&
            _isValue(tokens[index + 1]) &&
            (!isFlag ||
                const {
                  'true',
                  'false',
                  '0',
                  '1',
                }.contains(tokens[index + 1].value))) {
          index++;
        }
        continue;
      }
      if (family == EngineFamily.splash &&
          EngineParameterDefinitions.retiredSplashOptions.contains(
            controlled,
          )) {
        notices.add('$name 已移除；原配置保留，本次启动不传递此参数。');
        overridden.add(controlled);
        if (definitions[controlled]?.kind != ParameterKind.flag &&
            rules.descriptionFor(controlled)?.valueHint.isEmpty != true &&
            !argument.contains('=') &&
            index + 1 < tokens.length &&
            _isValue(tokens[index + 1])) {
          index++;
        }
        continue;
      }
      if (family == EngineFamily.llamaCpp &&
          (_llamaModelSources.contains(controlled) ||
              _llamaModelPresets.contains(controlled) ||
              controlled == '--spec-default' ||
              (drafter?.enabled != true &&
                  controlled.startsWith('--spec-draft-')))) {
        final flagOnly =
            _llamaModelPresets.contains(controlled) ||
            definitions[controlled]?.kind == ParameterKind.flag ||
            [
              '--spec-default',
              '--spec-draft-backend-sampling',
              '--no-spec-draft-backend-sampling',
              '--spec-draft-cpu-moe',
            ].contains(controlled);
        notices.add('$name 由当前模型与草稿配置管理；文本设置保留，不直接应用。');
        if (!flagOnly &&
            !argument.contains('=') &&
            index + 1 < tokens.length &&
            _isValue(tokens[index + 1])) {
          index++;
        }
        continue;
      }
      if (managed.containsKey(controlled) ||
          definitions[controlled]?.managed == true) {
        managedNames.add(controlled);
        if (controlled == '--spec-type') overridden.add(controlled);
        final isFlag = definitions[controlled]?.kind == ParameterKind.flag;
        if (!isFlag &&
            !argument.contains('=') &&
            index + 1 < tokens.length &&
            _isValue(tokens[index + 1])) {
          index++;
        }
        continue;
      }
      arguments.add(argument);
      if (rules.supportsWebUiSwitch &&
          (name == webUiFlag ||
              family == EngineFamily.llamaCpp &&
                  const {'--webui', '--ui', '--no-ui'}.contains(name))) {
        overridden.add(webUiFlag);
        continue;
      }
      final canonical =
          definitions.values
              .where((field) => field.negativeFlag == rules.canonicalName(name))
              .firstOrNull
              ?.name ??
          rules.canonicalName(name);
      final description = rules.descriptionFor(name);
      if (rules.status == EngineHelpStatus.available ||
          rules.status == EngineHelpStatus.partial) {
        if (description != null && description.description.isNotEmpty) {
          notices.add('$name：${description.description}');
        }
      }
      if (!labels.containsKey(canonical)) {
        if (_looksLikeOption(name) && !rules.recognizes(name)) {
          notices.add('未知参数 $name，保留并交由引擎判断。');
        } else if (index == 0 && !_looksLikeOption(name)) {
          notices.add('文本仅填写参数；可执行文件由软件提供。');
        }
        if (description != null && description.valueHint.isNotEmpty) {
          var remaining = description.valueHint.split(RegExp(r'\s+')).length;
          if (argument.contains('=')) remaining--;
          while (remaining > 0 &&
              index + 1 < tokens.length &&
              _isValue(tokens[index + 1])) {
            arguments.add(tokens[++index].value);
            remaining--;
          }
          if (remaining > 0) {
            notices.add('$name 缺少值，仍保留并交由引擎判断。');
          }
        }
        continue;
      }
      if (formValues[canonical]?.isNotEmpty ?? false) {
        overridden.add(canonical);
      }
      if (definitions[canonical]?.kind == ParameterKind.flag) continue;
      String? value;
      final separator = argument.indexOf('=');
      if (separator >= 0) {
        value = argument.substring(separator + 1);
      } else if (index + 1 < tokens.length && _isValue(tokens[index + 1])) {
        value = tokens[++index].value;
        arguments.add(value);
      }
      // Help may describe multi-value options. Consume every literal value
      // before interpreting the next token as another managed option.
      var remaining = description == null || description.valueHint.isEmpty
          ? 0
          : description.valueHint.split(RegExp(r'\s+')).length - 1;
      while (remaining > 0 &&
          index + 1 < tokens.length &&
          _isValue(tokens[index + 1])) {
        arguments.add(tokens[++index].value);
        remaining--;
      }
      final notice = _valueNotice(canonical, value, family);
      if (notice != null) notices.add(notice);
    }
    for (final entry in formValues.entries) {
      if (rules.isRetiredSplashMemoryOption(entry.key)) {
        notices.add('${entry.key} 已由 Splash 统一内存规划替代；原配置保留，不传递此参数。');
        continue;
      }
      if (overridden.contains(entry.key) || entry.value.isEmpty) continue;
      if (family == EngineFamily.splash &&
          EngineParameterDefinitions.retiredSplashOptions.contains(entry.key)) {
        notices.add('${entry.key} 已移除；原配置保留，本次启动不传递此参数。');
        continue;
      }
      if (family == EngineFamily.splash &&
          entry.key == '--activations' &&
          entry.value == 'auto') {
        continue;
      }
      final notice = formatOmission(entry.key, entry.value);
      if (notice != null) {
        notices.add(notice);
        continue;
      }
      if (rules.hasObservedHelp && !rules.recognizes(entry.key)) {
        notices.add('${entry.key} 的支持情况尚未由当前版本帮助确认；启动时由引擎校验。');
      }
      final valueNotice = _valueNotice(entry.key, entry.value, family);
      if (valueNotice != null) notices.add(valueNotice);
    }
    return EngineLaunchCommand(
      executable: executable,
      secretOptions: {
        '--api-key',
        for (final field in definitions.values)
          if (field.kind == ParameterKind.secret) ...[
            field.name,
            if (family == EngineFamily.splash)
              for (var length = 3; length < field.name.length; length++)
                field.name.substring(0, length),
          ],
        for (final name in rules.parameters.keys)
          if (definitions[rules.canonicalName(name)]?.kind ==
              ParameterKind.secret)
            name,
      },
      provisional:
          !configurationOnly &&
          (family == EngineFamily.llamaCppOmni
              ? port == null && !managedArguments.containsKey('--port')
              : alias == null &&
                        !managedArguments.containsKey(
                          family == EngineFamily.splash
                              ? '--served-model-name'
                              : '--alias',
                        ) ||
                    port == null && !managedArguments.containsKey('--port') ||
                    family == EngineFamily.splash &&
                        (executableArguments.isEmpty ||
                            ![
                              '--model',
                              if (!heldModelTokenizer) '--tokenizer',
                              '--binary',
                            ].every(managedArguments.containsKey))),
      isConfigurationOnly: configurationOnly,
      overriddenForm: overridden,
      notices: [
        for (final name in managedNames)
          configurationOnly
              ? '$name 由软件管理；在实例运行时分配实际值。'
              : heldModelTokenizer && name == '--tokenizer'
              ? '--tokenizer 由锁定的模型目录提供，文本设置不应用。'
              : managed.containsKey(name)
              ? '$name 由软件管理，实际采用 ${managed[name]}'
              : '$name 由软件管理；文本设置保留，不直接应用。',
        ...notices,
      ],
      arguments: [
        if (!configurationOnly) ...executableArguments,
        if (!configurationOnly && family == EngineFamily.llamaCppOmni) ...[
          '-m',
          managed['--model']!,
          '--host',
          managed['--host']!,
          '--port',
          managed['--port']!,
          for (final entry in managed.entries)
            if (!const {'--model', '--host', '--port'}.contains(entry.key)) ...[
              entry.key,
              entry.value,
            ],
        ],
        if (!configurationOnly &&
            family != EngineFamily.splash &&
            family != EngineFamily.llamaCppOmni)
          for (final entry in managed.entries) ...[entry.key, entry.value],
        for (final name in labels.keys)
          if (!overridden.contains(name) &&
              !rules.isRetiredSplashMemoryOption(name) &&
              !(family == EngineFamily.splash &&
                  EngineParameterDefinitions.retiredSplashOptions.contains(
                    name,
                  )) &&
              !(family == EngineFamily.splash &&
                  name == '--activations' &&
                  formValues[name] == 'auto') &&
              formatOmission(name, formValues[name]) == null &&
              !managedForm(name) &&
              (formValues[name]?.isNotEmpty ?? false) &&
              !(definitions[name]?.group == 'draft' &&
                  drafter?.enabled != true))
            ...(definitions[name] ??
                    EngineParameterDefinition(
                      name,
                      name,
                      'extra',
                      ParameterKind.text,
                    ))
                .arguments(formValues[name]!),
        ...arguments,
        if (family == EngineFamily.splash)
          for (final entry in managed.entries)
            if (!(heldModelTokenizer && entry.key == '--tokenizer')) ...[
              entry.key,
              entry.value,
            ],
      ],
    );
  }

  static bool _looksLikeOption(String value) =>
      value.startsWith('-') && !RegExp(r'^-\d').hasMatch(value);

  static bool _isValue(LaunchArgumentToken token) =>
      token.hasLiteralPrefix || !_looksLikeOption(token.value);

  static String? _valueNotice(String name, String? value, EngineFamily family) {
    if (value == null || value.isEmpty) {
      return '$name 缺少值，仍保留并交由引擎判断。';
    }
    final definition = EngineParameterDefinitions.known(family)
        .where((d) => d.name == name)
        .firstOrNull;
    if (family == EngineFamily.llamaCpp && !formLabels.containsKey(name)) {
      if (definition?.kind == ParameterKind.integer &&
          int.tryParse(value) == null) {
        return '$name 通常需要整数值，仍保留并交由引擎判断。';
      }
      if (definition?.kind == ParameterKind.decimal &&
          double.tryParse(value) == null) {
        return '$name 通常需要数值，仍保留并交由引擎判断。';
      }
      return null;
    }
    if (family == EngineFamily.omlx) {
      if (name == '--max-concurrent-requests' && int.tryParse(value) == null) {
        return '$name 通常需要整数值，仍保留并交由引擎判断。';
      }
      if (name == '--memory-guard' &&
          !['off', 'safe', 'balanced', 'aggressive'].contains(value)) {
        return '$name 常用值为 off、safe、balanced、aggressive，仍保留并交由引擎判断。';
      }
      return null;
    }
    if (family == EngineFamily.splash) {
      final normalized = value.trim().toUpperCase();
      if (name == '--max-context') {
        if (normalized == 'AUTO') return null;
        final match = RegExp(r'^[+]?(\d+)(K|M)?$').firstMatch(normalized);
        final tokens = match == null
            ? 0
            : (int.tryParse(match[1]!) ?? 0) *
                  switch (match[2]) {
                    'K' => 1024,
                    'M' => 1000000,
                    _ => 1,
                  };
        if (tokens <= 0) {
          return '$name 通常需要 auto 或正整数 token 数，可用 K（1024）或 M（1000000）；仍保留并交由引擎判断。';
        }
      } else if (const {
        '--max-memory',
        '--ple-memory',
        '--expert-memory',
        '--sparse-kv-memory',
        '--max-cache-disk',
        '--max-cache-disk-writes',
        '--max-request-size',
      }.contains(name)) {
        if (normalized == 'AUTO' &&
            !['--max-request-size', '--max-cache-disk-writes'].contains(name)) {
          return null;
        }
        if (normalized == 'OFF' &&
            ['--ple-memory', '--expert-memory'].contains(name)) {
          return null;
        }
        if (normalized == '0' &&
            ['--max-cache-disk', '--max-cache-disk-writes'].contains(name)) {
          return null;
        }
        final match = RegExp(r'^(\d+(?:\.\d+)?)([KMG](?:IB|B)?)?$')
            .firstMatch(normalized);
        if (match == null ||
            (double.tryParse(match[1]!) ?? 0) <= 0 ||
            match[1]!.contains('.') && match[2] == null) {
          return '$name 通常需要正整数字节或带单位的容量（如 2.5G），仍保留并交由引擎判断。';
        }
      } else if (name == '--kv-format' &&
          !const ['int8', 'bf16', 'nvfp4', 'q4_gs32_zpf16'].contains(value)) {
        return '$name 不属于当前内置格式，仍保留并交由引擎判断。';
      } else if (name == '--activations' &&
          !const ['auto', 'bf16'].contains(value)) {
        return '$name 的可选值以引擎帮助为准，仍保留并交由引擎判断。';
      } else if (name == '--queue-size' &&
          (!RegExp(r'^[+]?\d+$').hasMatch(value.trim()) ||
              (int.tryParse(value) ?? 0) <= 0)) {
        return '$name 通常需要正整数值，仍保留并交由引擎判断。';
      }
      return null;
    }
    if (family == EngineFamily.llamaCppOmni) return null;
    if (name != '--device' &&
        int.tryParse(value) == null &&
        !(name == '--n-gpu-layers' && ['auto', 'all'].contains(value))) {
      return '$name 通常需要整数值，仍保留并交由引擎判断。';
    }
    return null;
  }

  factory EngineLaunchConfiguration.fromJson(Object? value) {
    if (value is! Map || value['formValues'] is! Map) {
      throw const FormatException('引擎启动配置无效');
    }
    final familyValue = value.containsKey('family')
        ? value['family']
        : 'llamaCpp';
    final family = EngineFamily.values
        .where((item) => item.name == familyValue)
        .singleOrNull;
    if (family == null) throw const FormatException('引擎启动配置家族无效');
    if (family == EngineFamily.omlx && value['drafter'] != null) {
      throw const FormatException('此引擎不支持草稿模型配置');
    }
    final values = <String, String>{};
    for (final entry in (value['formValues'] as Map).entries) {
      if (entry.key is! String ||
          !RegExp(r'^--[A-Za-z0-9][A-Za-z0-9_-]*$')
              .hasMatch(entry.key as String) ||
          entry.value is! String) {
        throw const FormatException('引擎启动表单无效');
      }
      values[entry.key as String] = entry.value as String;
    }
    final text = value.containsKey('argumentText') ? value['argumentText'] : '';
    if (text is! String) throw const FormatException('引擎启动文本无效');
    final vision = value['splashVision'];
    if (vision != null &&
        (family != EngineFamily.splash ||
            vision is! Map ||
            vision['enabled'] is! bool)) {
      throw const FormatException('Splash 视觉配置无效');
    }
    final projector = vision is Map ? vision['projector'] : null;
    if (projector != null &&
        (projector is! String ||
            !projector.startsWith('/') ||
            !projector.toLowerCase().endsWith('.gguf'))) {
      throw const FormatException('请选择本地 GGUF 视觉投影文件');
    }
    return EngineLaunchConfiguration(
      family: family,
      formValues: values,
      argumentText: text,
      generation: GenerationConfiguration.fromJson(value['generation']),
      splashVision: (
        enabled: vision is Map && vision['enabled'] == true,
        projector: projector as String?,
      ),
      drafter: (value['drafter'] ?? value['splashDrafter']) == null
          ? null
          : DrafterConfiguration.fromJson(
              value['drafter'] ?? value['splashDrafter'],
            ),
    );
  }

  Map<String, Object> toJson() => {
    if (family != EngineFamily.llamaCpp) 'family': family.name,
    'formValues': formValues,
    'argumentText': argumentText,
    if (drafter != null) 'drafter': drafter!.toJson(),
    if (splashVision.enabled || splashVision.projector != null)
      'splashVision': {
        'enabled': splashVision.enabled,
        if (splashVision.projector != null) 'projector': splashVision.projector,
      },
    if (generation.values.isNotEmpty) 'generation': generation.toJson(),
  };
}

class EngineLaunchCommand {
  EngineLaunchCommand({
    required this.executable,
    required List<String> arguments,
    this.provisional = false,
    this.isConfigurationOnly = false,
    Set<String> overriddenForm = const {},
    List<String> notices = const [],
    Set<String> secretOptions = const {'--api-key'},
  }) : arguments = List.unmodifiable(arguments),
       overriddenForm = Set.unmodifiable(overriddenForm) {
    final secrets = <String>[];
    for (var index = 0; index < arguments.length; index++) {
      final parts = arguments[index].split('=');
      if (!secretOptions.contains(parts.first.replaceAll('_', '-'))) continue;
      final value = parts.length > 1
          ? parts.skip(1).join('=')
          : index + 1 < arguments.length
          ? arguments[++index]
          : '';
      secrets.addAll([value, ...value.split(',')]);
    }
    final display = sealDebugJson({
      'credentials': [
        for (final secret in secrets) {'api_key': secret},
      ],
      'executable': executable,
      'arguments': arguments,
      'notices': notices,
    });
    _displayExecutable = display['executable']! as String;
    _displayArguments = (display['arguments']! as List).cast<String>();
    this.notices = List.unmodifiable(
      (display['notices']! as List).cast<String>(),
    );
  }

  final String executable;
  final List<String> arguments;
  final bool provisional;
  final bool isConfigurationOnly;
  final Set<String> overriddenForm;
  late final List<String> notices;
  late final String _displayExecutable;
  late final List<String> _displayArguments;

  /// Display and copying only. Execution receives the original argument array.
  String get argumentPreview => _displayArguments.map(_quote).join(' ');

  String get displayText => [
    if (!isConfigurationOnly) _displayExecutable,
    ..._displayArguments,
  ].map(_quote).join(' ');

  static final _unquoted = RegExp(r'^[a-zA-Z0-9_@%+=:,./-]+$');
  static String _quote(String value) => _unquoted.hasMatch(value)
      ? value
      : "'${value.replaceAll("'", "'\"'\"'")}'";
}
