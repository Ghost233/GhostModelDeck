import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';

void main() {
  List<String> arguments(
    EngineFamily family, {
    Map<String, String> values = const {},
    String text = '',
    EngineParameterRecognition? recognition,
  }) =>
      EngineLaunchConfiguration.fromJson(
            EngineLaunchConfiguration(
              family: family,
              formValues: values,
              argumentText: text,
            ).toJson(),
          )
          .command(
            executable: '/engine',
            modelPath: '/model',
            recognition: recognition,
          )
          .arguments;

  for (final family in [EngineFamily.splash, EngineFamily.llamaCpp]) {
    test('$family disables Web UI by default without overwriting choices', () {
      expect(arguments(family), contains('--no-webui'));
      expect(
        arguments(family, values: const {'--no-webui': 'false'}),
        isNot(contains('--no-webui')),
      );
      expect(
        arguments(
          family,
          text: '--no-webui',
        ).where((arg) => arg == '--no-webui'),
        hasLength(1),
      );
    });
  }

  test('raw llama.cpp Web overrides are respected', () {
    for (final flag in ['--webui', '--ui', '--no-ui']) {
      final args = arguments(EngineFamily.llamaCpp, text: flag);
      expect(args, contains(flag));
      expect(args, isNot(contains('--no-webui')));
    }
  });

  test('known unsupported engines do not receive an automatic Web flag', () {
    final recognition = EngineParameterRecognition.fromHelp(
      '--port <n>  HTTP port',
      version: 'test',
      family: EngineFamily.llamaCpp,
    );
    expect(
      arguments(EngineFamily.llamaCpp, recognition: recognition),
      isNot(contains('--no-webui')),
    );
    for (final family in [EngineFamily.omlx, EngineFamily.ghostAneEmbed]) {
      expect(arguments(family), isNot(contains('--no-webui')));
    }
  });
}
