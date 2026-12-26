import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_definitions.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/engines/splash_engine.dart';

import 'fixtures/splash_1_6_help.dart';
import 'splash_engine_test.dart' show SplashRuntimeFixture;

const _help =
    '$splash16Help\n  --activations {auto,bf16}  Activation precision\n';
const _int8Help =
    '$splash16Help\n  --activations {auto,bf16,int8}  Activation precision\n';
const _currentHelp =
    '$_help\n'
    '  --strict-thinking     continue while thinking is open\n'
    '  --cache-history-spacing TOKENS\n'
    '                        SSD history spacing\n'
    '  --loop-adapter FOLDER  loop adapter\n'
    '  --sampling-default NAME=VALUE\n'
    '                        default sampling value (repeatable)\n'
    '  --max-concurrent-requests REQUESTS\n'
    '                        simultaneous requests\n'
    '  --shutdown-timeout DURATION\n'
    '                        seconds before stopping\n'
    '  --recalibrate-ane      calibrate again\n'
    '  --activations {auto,bf16,int8}\n';

void main() {
  test(
    'Splash 1.8 settings use observed help and preserve old values',
    () async {
      const modernHelp =
          '$_currentHelp\n'
          '  --ple-file-cache {on,off}  PLE file cache\n'
          '  --gpu-share PERCENT  GPU active time share, 50 to 100\n'
          '  --kv-format {int8,bf16,nvfp4,q4h}  KV format\n';
      final fixture = await SplashRuntimeFixture.create(helpOutput: modernHelp);
      addTearDown(fixture.close);
      final unread = await SplashEngine.inspectInstallation(
        fixture.source,
        io: fixture.io,
      );
      final engine = fixture.engine(installation: unread);
      addTearDown(engine.close);
      addTearDown(engine.shutdown);
      final configuration = EngineLaunchConfiguration(
        family: EngineFamily.splash,
        formValues: {
          '--ple-file-cache': 'on',
          '--gpu-share': '80',
          '--kv-format': 'nvfp4',
        },
        drafter: const DrafterConfiguration(enabled: false),
      );
      final modern = EngineParameterRecognition.fromHelp(
        modernHelp,
        family: EngineFamily.splash,
        version: '1.8.0',
      );
      final old = EngineParameterRecognition.fromHelp(
        _currentHelp,
        family: EngineFamily.splash,
        version: '1.7.8',
      );
      final modernFields = EngineParameterDefinitions.forEngine(
        EngineFamily.splash,
        recognition: modern,
      );
      final oldFields = EngineParameterDefinitions.forEngine(
        EngineFamily.splash,
        recognition: old,
      );
      expect(
        modernFields.singleWhere((f) => f.name == '--ple-file-cache').label,
        'PLE 系统文件缓存',
      );
      final gpuShare = modernFields.singleWhere((f) => f.name == '--gpu-share');
      expect(gpuShare.kind, ParameterKind.integer);
      expect(gpuShare.initial, '100');
      expect(
        modernFields.singleWhere((f) => f.name == '--kv-format').choices,
        contains('nvfp4'),
      );
      expect(
        oldFields.singleWhere((f) => f.name == '--kv-format').choices,
        isNot(contains('nvfp4')),
      );
      for (final (help, supported) in [
        (modernHelp, true),
        (_currentHelp, false),
      ]) {
        fixture.io.helpOutput = help;
        final run = await engine.startWithConfiguration(
          fixture.asset.id,
          configuration,
        );
        final argv = fixture.io.launchArguments.last;
        expect(argv.contains('--ple-file-cache'), supported);
        expect(argv.contains('--gpu-share'), supported);
        if (supported) {
          expect(argv, containsAllInOrder(['--gpu-share', '80']));
        } else {
          expect(argv, isNot(contains('80')));
        }
        expect(argv.contains('nvfp4'), supported);
        expect(configuration.formValues['--kv-format'], 'nvfp4');
        expect(configuration.formValues['--ple-file-cache'], 'on');
        expect(configuration.formValues['--gpu-share'], '80');
        await engine.stop(run.id);
      }
      for (final text in [
        '--kv-format=nvfp4',
        '--kv-format nvfp4',
        '--kv-for=nvfp4',
        '--kv-for nvfp4',
      ]) {
        final config = EngineLaunchConfiguration(
          family: EngineFamily.splash,
          argumentText: text,
        );
        final cmd = config.command(
          executable: 'splash',
          modelPath: '/model',
          recognition: old,
        );
        expect(cmd.arguments.where((v) => v.contains('nvfp4')), isEmpty);
        expect(cmd.notices.join(), contains('--kv-format nvfp4'));
        expect(config.argumentText, text);
      }
    },
  );

  test('Splash start refreshes help for new service controls and retains saved values on older engines', () async {
    final fixture = await SplashRuntimeFixture.create(helpOutput: _currentHelp);
    addTearDown(fixture.close);
    final engine = fixture.engine();
    addTearDown(engine.close);
    addTearDown(engine.shutdown);
    final configuration = EngineLaunchConfiguration(
      family: EngineFamily.splash,
      formValues: {
        '--strict-thinking': 'true',
        '--cache-history-spacing': '16K',
        '--loop-adapter': '/model library/loop adapter',
        '--sampling-default': '["temperature=0.6","top_k=20"]',
        '--max-concurrent-requests': '2',
        '--shutdown-timeout': 'off',
        '--recalibrate-ane': 'true',
        '--activations': 'int8',
      },
      argumentText: '--cache-history-spacing=8K --max-context 1024K',
      drafter: const DrafterConfiguration(enabled: false),
    );
    final restored = EngineLaunchConfiguration.fromJson(configuration.toJson());
    for (final (help, supported) in [(_currentHelp, true), (_help, false)]) {
      fixture.io.helpOutput = help;
      final run = await engine.startWithConfiguration(
        fixture.asset.id,
        restored,
      );
      final argv = fixture.io.launchArguments.last;
      expect(argv, containsAllInOrder(['--max-context', '1024K']));
      for (final name in restored.formValues.keys) {
        expect(
          argv.any((argument) => argument.split('=').first == name),
          supported && name != '--activations',
          reason: name,
        );
      }
      if (supported) {
        expect(argv, contains('--cache-history-spacing=8K'));
        expect(argv, isNot(contains('16K')));
        for (final pair in [
          ['--loop-adapter', '/model library/loop adapter'],
          [
            '--sampling-default',
            'temperature=0.6',
            '--sampling-default',
            'top_k=20',
          ],
          ['--max-concurrent-requests', '2'],
          ['--shutdown-timeout', 'off'],
        ]) {
          final first = argv.indexOf(pair.first);
          expect(first, isNonNegative);
          expect(argv.skip(first).take(pair.length), pair);
        }
      } else {
        expect(
          engine.actualCommandFor(run.id)!.notices,
          contains(contains('--strict-thinking')),
        );
      }
      expect(restored.toJson(), configuration.toJson());
      await engine.stop(run.id);
    }
  });

  test('strict thinking is opt-in and a legacy sampling value stays a single argument', () {
    final rules = EngineParameterRecognition.fromHelp(
      _currentHelp,
      version: 'current Splash',
      family: EngineFamily.splash,
    );
    for (final value in [null, 'false', 'true']) {
      final config = EngineLaunchConfiguration(
        family: EngineFamily.splash,
        formValues: {
          '--sampling-default': 'temperature=0.7',
          '--strict-thinking': ?value,
        },
      );
      final argv = config
          .command(
            executable: '/python',
            modelPath: '/model',
            recognition: rules,
          )
          .arguments;
      expect(argv.contains('--strict-thinking'), value == 'true');
      expect(
        argv,
        containsAllInOrder(['--sampling-default', 'temperature=0.7']),
      );
    }
  });

  test(
    'a restored Splash launch reads help before applying saved 1.7 options',
    () async {
      final fixture = await SplashRuntimeFixture.create(helpOutput: _help);
      addTearDown(fixture.close);
      final unread = await SplashEngine.inspectInstallation(
        fixture.source,
        io: fixture.io,
      );
      expect(unread.recognition.hasObservedHelp, isFalse);
      final engine = fixture.engine(installation: unread);
      addTearDown(engine.close);
      addTearDown(engine.shutdown);
      fixture.io.helpOutput =
          '$_help\n'
          '  --chat-template-file FILE  Jinja template\n'
          '  --cached-states {int8,exact}  cache precision\n'
          '  --reasoning-effort EFFORT  force effort\n';
      final configuration = EngineLaunchConfiguration(
        family: EngineFamily.splash,
        formValues: {
          '--cached-states': 'exact',
          '--chat-template': '/templates/custom.jinja',
        },
        argumentText: '--reasoning-effort=none',
        drafter: const DrafterConfiguration(enabled: false),
      );
      final run = await engine.startWithConfiguration(
        fixture.asset.id,
        configuration,
      );
      final argv = fixture.io.launchArguments.last;
      expect(
        argv,
        containsAllInOrder([
          '--cached-states',
          'exact',
          '--chat-template-file',
          '/templates/custom.jinja',
          '--reasoning-effort=none',
        ]),
      );
      expect(argv, isNot(contains('--chat-template')));
      await engine.stop(run.id);
    },
  );

  final current = EngineParameterRecognition.fromHelp(
    _help,
    family: EngineFamily.splash,
    version: 'Splash (source checkout)',
  );
  final old = EngineParameterRecognition.fromHelp(
    splash16Help,
    family: EngineFamily.splash,
    version: 'Splash (source checkout)',
  );

  test('existing instance JSON keeps explicit choices and absent defaults', () {
    for (final values in [
      <String, String>{},
      {'--kv-format': 'int8', '--ple-memory': 'auto'},
      {'--kv-format': 'q4h', '--ple-memory': 'off'},
    ]) {
      final instance = LaunchInstance.fromJson({
        'id': 'legacy',
        'name': 'Legacy',
        'public_name': 'legacy',
        'artifact_id': 'model',
        'engine_id': 'splash',
        'revision': 1,
        'configuration': {'family': 'splash', 'formValues': values},
      });
      final config = LaunchInstance.fromJson(instance.toJson()).configuration;
      expect(config.formValues, values);
      final args = config
          .command(
            executable: '/python',
            modelPath: '/model',
            recognition: current,
          )
          .arguments;
      expect(args, isNot(contains('--activations')));
      if (values.isEmpty) {
        expect(args, isNot(contains('--kv-format')));
        expect(args, isNot(contains('--ple-memory')));
      } else {
        if (values['--kv-format'] == 'q4h') {
          expect(args, isNot(contains('--kv-format')));
        } else {
          expect(
            args,
            containsAllInOrder(['--kv-format', values['--kv-format']]),
          );
        }
        expect(
          args,
          containsAllInOrder(['--ple-memory', values['--ple-memory']]),
        );
      }
    }
  });

  test(
    'activation setting is independent and old CLI preserves saved input',
    () {
      expect(current.supportsSplashActivations, isTrue);
      expect(old.supportsSplashActivations, isFalse);
      final config = EngineLaunchConfiguration(
        family: EngineFamily.splash,
        formValues: {'--activations': 'auto', '--kv-format': 'q4h'},
        argumentText: '--activations=bf16 --max-context 32K',
      );
      EngineLaunchCommand command(EngineParameterRecognition recognition) =>
          config.command(
            executable: '/python',
            modelPath: '/model',
            recognition: recognition,
          );
      expect(command(current).arguments, contains('--activations=bf16'));
      expect(command(current).arguments, isNot(contains('--kv-format')));
      expect(command(current).overriddenForm, contains('--activations'));
      expect(command(old).arguments, isNot(contains('--activations=bf16')));
      expect(
        command(old).arguments,
        containsAllInOrder(['--max-context', '32K']),
      );
      expect(command(old).notices, contains(contains('使用引擎默认激活精度')));
      expect(
        config.toJson()['argumentText'],
        '--activations=bf16 --max-context 32K',
      );
    },
  );

  test('model capabilities limit Flash Next to dense-format alternatives', () {
    LibraryArtifact model(
      String path,
      String architecture,
      int headDimension,
    ) => LibraryArtifact(
      id: path,
      files: [LibraryFile(path: path, sizeBytes: 1)],
      format: 'GGUF',
      kind: AssetKind.chat,
      integrity: AssetIntegrity.complete,
      engineCapability: EngineCapability.awaitingVerification,
      architecture: architecture,
      attentionHeadDimension: headDimension,
    );
    Map<String, EngineParameterDefinition> fields(LibraryArtifact? model) => {
      for (final field in EngineParameterDefinitions.forEngine(
        EngineFamily.splash,
        recognition: current,
        splashModel: model,
      ))
        field.name: field,
    };
    final flash = model('/Qwen3.8-Flash-Next-UD-IQ1_M.gguf', 'qwen4exp', 256);
    final axion = model(
      '/Axion-1.0-35B.APEX-I-MiniPlus-V2.1.gguf',
      'qwen35moe',
      256,
    );
    final other = model('/other.gguf', 'qwen35', 128);
    expect(fields(flash)['--kv-format']!.choices, ['int8', 'bf16']);
    expect(fields(flash), contains('--ple-memory'));
    expect(fields(axion), isNot(contains('--ple-memory')));
    expect(fields(axion)['--kv-format']!.choices, ['int8', 'bf16']);
    expect(fields(other)['--kv-format']!.choices, ['int8', 'bf16']);
    expect(fields(null)['--kv-format']!.choices, ['int8', 'bf16']);
    expect(fields(null)['--activations']!.choices, ['auto', 'bf16']);
  });

  test('start omits removed KV, state and activation values and keeps saved arguments', () async {
    final legacyHelp =
        '${_int8Help.replaceAll('{fp32,bf16}', '{fp32,bf16,q4h}')}'
        '\n  --activations {auto,bf16,int8,q4h}  Activation precision\n';
    final fixture = await SplashRuntimeFixture.create(helpOutput: legacyHelp);
    addTearDown(fixture.close);
    final engine = fixture.engine();
    addTearDown(engine.close);
    addTearDown(engine.shutdown);
    for (final (help, formValues, text, expectedNotice, expectedActivation) in [
      (
        legacyHelp,
        {'--kv-format': 'q4_0', '--state-format': 'bf16'},
        '',
        '--kv-format q4_0',
        null,
      ),
      (
        _int8Help,
        {'--kv-format': 'q4h'},
        '--kv-for=q4_0_unrotated',
        '--kv-format q4_0_unrotated',
        null,
      ),
      (
        legacyHelp,
        {'--kv-format': 'q4h', '--state-format': 'q4h'},
        '',
        '--state-format q4h',
        null,
      ),
      (
        legacyHelp,
        {'--kv-format': 'q4h', '--state-format': 'bf16'},
        '--state-format=q4h',
        '--state-format q4h',
        null,
      ),
      (
        legacyHelp,
        {'--kv-format': 'q4h', '--activations': 'q4h'},
        '',
        '--activations q4h',
        null,
      ),
      (
        legacyHelp,
        {'--kv-format': 'q4h'},
        '--acti=q4h',
        '--activations q4h',
        null,
      ),
      (
        _int8Help,
        {'--kv-format': 'q4h', '--activations': 'int8'},
        '',
        '--activations int8',
        null,
      ),
      (
        _help,
        {'--kv-format': 'q4h', '--activations': 'int8'},
        '',
        '--activations int8',
        null,
      ),
      (
        splash16Help,
        {'--kv-format': 'q4h'},
        '--activations=int8',
        '--activations int8',
        null,
      ),
    ]) {
      fixture.io.helpOutput = help;
      final config = EngineLaunchConfiguration.fromJson({
        'family': 'splash',
        'formValues': formValues,
        'argumentText': text,
        'drafter': {'enabled': false},
      });
      final run = await engine.startWithConfiguration(fixture.asset.id, config);
      expect(run.status, RuntimeInstanceStatus.ready);
      final command = engine.actualCommandFor(run.id)!;
      final argv = fixture.io.launchArguments.last;
      expect(argv, isNot(contains('q4_0')));
      expect(argv.where((arg) => arg.contains('q4_0_unrotated')), isEmpty);
      expect(argv, isNot(contains('--acti')));
      expect(argv, isNot(contains('--acti=q4h')));
      expect(argv, isNot(contains('--state-format=q4h')));
      expect(argv, isNot(contains('--activations=int8')));
      expect(argv.where((arg) => arg.contains('q4h')), isEmpty);
      if (expectedActivation != null) {
        expect(argv, containsAllInOrder(['--activations', expectedActivation]));
      } else {
        expect(argv, isNot(contains('--activations')));
      }
      if (expectedNotice != null) {
        expect(command.notices, contains(contains(expectedNotice)));
      }
      expect(config.formValues, formValues);
      expect(config.argumentText, text);
      await engine.stop(run.id);
    }
  });

  test(
    'retired Splash 1.8.2 options are hidden and omitted from Splash argv',
    () {
      final splash182Help = _currentHelp
          .replaceAll(
            RegExp(
              r'  --(?:compact-draft|prompt-lookup|fast-topk)[^\n]*(?:\n                        [^\n]*)*\n?',
            ),
            '',
          )
          .replaceAll(
            RegExp(r'\[--(?:compact-draft|prompt-lookup|fast-topk)[^\]]*\]'),
            '',
          )
          .replaceAll(
            '{int8,bf16,q4h,q4_0,q4_0_unrotated}',
            '{int8,bf16,nvfp4,q4h}',
          );
      const retired = [
        '--compact-draft-head',
        '--compact-draft-capacity',
        '--compact-draft-ranking',
        '--prompt-lookup',
        '--prompt-lookup-min-match',
        '--fast-topk',
        '--ane-ffn-share',
        '--ane-ffn-minimum-rows',
        '--ane-power-reference',
        '--ane-power-recovery',
        '--ane-recovery-idle-watts',
        '--ane-recovery-max-power-percent',
        '--encoder-option-queries',
        '--encoder-submit-batch-size',
      ];
      for (final rules in [
        EngineParameterRecognition.builtIn(family: EngineFamily.splash),
        EngineParameterRecognition.fromHelp(
          splash16Help,
          family: EngineFamily.splash,
          version: '1.6.0',
        ),
        EngineParameterRecognition.fromHelp(
          splash182Help,
          family: EngineFamily.splash,
          version: '1.8.2',
        ),
      ]) {
        final fields = EngineParameterDefinitions.forEngine(
          EngineFamily.splash,
          recognition: rules,
        );
        for (final option in retired) {
          expect(fields.map((field) => field.name), isNot(contains(option)));
        }
        expect(fields.map((field) => field.name), contains('--verify-rows'));
        final config = EngineLaunchConfiguration(
          family: EngineFamily.splash,
          drafter: const DrafterConfiguration(enabled: true, path: '/draft'),
          formValues: {
            '--compact-draft-head': 'on',
            '--compact-draft-capacity': '32768',
            '--compact-draft-ranking': '/ranking/form.bin',
            '--prompt-lookup': 'on',
            '--prompt-lookup-min-match': '4',
            '--fast-topk': 'on',
            '--ane-ffn-share': '0.375',
            '--encoder-option-queries': 'off',
            '--kv-format': 'q4h',
          },
          argumentText:
              '--max-cache-disk 0 --prompt-lookup on --prompt-lookup-m=3 '
              '--compact-draft-head off --compact-draft-c 512 '
              '--compact-draft-r=/ranking/text.bin --compact-draft-h=on '
              '--ane-power-reference 17.5 --encoder-submit-batch-size=2 '
              '--fast-topk off --fast-t=on --no-webui --request-timeout 60',
        );
        final restored = EngineLaunchConfiguration.fromJson(config.toJson());
        final command = restored.command(
          executable: 'splash',
          modelPath: '/model',
          recognition: rules,
        );
        expect(
          command.arguments.where(
            (arg) =>
                arg.startsWith('--compact-draft') ||
                arg.startsWith('--prompt-lookup') ||
                arg.startsWith('--fast-t'),
          ),
          isEmpty,
        );
        for (final leaked in [
          'on',
          'off',
          '3',
          '4',
          '32768',
          '512',
          '/ranking/form.bin',
          '/ranking/text.bin',
          '0.375',
          '17.5',
        ]) {
          expect(command.arguments, isNot(contains(leaked)));
        }
        expect(command.arguments, isNot(contains('--kv-format')));
        expect(command.arguments, isNot(contains('q4h')));
        for (final flag in retired) {
          expect(
            command.arguments.any((arg) => arg.split('=').first == flag),
            isFalse,
          );
        }
        expect(
          command.arguments,
          containsAllInOrder(['--max-cache-disk', '0']),
        );
        expect(command.arguments, contains('--no-webui'));
        expect(
          command.arguments,
          containsAllInOrder(['--request-timeout', '60']),
        );
        expect(command.notices.join(), contains('已移除'));
        expect(restored.toJson(), config.toJson());
      }
    },
  );

  test(
    'start sends explicit BF16 only when current help supports it',
    () async {
      final fixture = await SplashRuntimeFixture.create(helpOutput: _help);
      addTearDown(fixture.close);
      final unread = await SplashEngine.inspectInstallation(
        fixture.source,
        io: fixture.io,
      );
      final engine = fixture.engine(installation: unread);
      addTearDown(engine.close);
      addTearDown(engine.shutdown);
      for (final (activation, supports) in [
        ('auto', true),
        ('bf16', true),
        ('bf16', false),
      ]) {
        fixture.io.helpOutput = supports ? _help : splash16Help;
        final config = EngineLaunchConfiguration(
          family: EngineFamily.splash,
          formValues: {'--activations': activation, '--kv-format': 'int8'},
          drafter: const DrafterConfiguration(enabled: false),
        );
        final run = await engine.startWithConfiguration(
          fixture.asset.id,
          config,
        );
        expect(run.status, RuntimeInstanceStatus.ready);
        final argv = fixture.io.launchArguments.last;
        expect(argv, containsAllInOrder(['--kv-format', 'int8']));
        if (activation == 'bf16' && supports) {
          expect(argv, containsAllInOrder(['--activations', 'bf16']));
        } else {
          expect(argv, isNot(contains('--activations')));
        }
        expect(config.formValues['--activations'], activation);
      }
    },
  );

  test('status 69 remains visible when Splash exits before Ready', () async {
    final fixture = await SplashRuntimeFixture.create(helpOutput: _help);
    addTearDown(fixture.close);
    fixture.io.launchExitCode = 69;
    fixture.io.launchStderr = 'native engine unavailable';
    final engine = fixture.engine();
    addTearDown(engine.close);
    addTearDown(engine.shutdown);
    await expectLater(
      engine.startWithConfiguration(
        fixture.asset.id,
        EngineLaunchConfiguration(family: EngineFamily.splash),
      ),
      throwsA(
        isA<SplashEngineException>().having(
          (error) => error.message,
          'message',
          allOf(contains('69'), contains('native engine unavailable')),
        ),
      ),
    );
  });
}
