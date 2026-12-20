import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_definitions.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';

void main() {
  test('linked GhostAneEmbed configuration preserves native arguments', () {
    final installation = LinkedLlamaInstallation(
      path: '/bin/ghost-ane-embed',
      version: 'ghost-ane-embed 0.1.0',
      fingerprints: const {},
    );
    expect(installation.family, EngineFamily.ghostAneEmbed);
    final rules = EngineParameterRecognition.builtIn(
      family: installation.family,
    );
    final config = EngineLaunchConfiguration.fromJson(
      EngineLaunchConfiguration(
        family: installation.family,
        formValues: const {
          '--ane-quant': 'original',
          '--parallel': '1',
          '--preload-modalities': 'true',
        },
        argumentText: '-m /ignored -c 2048 --idle-unload-seconds 30',
      ).toJson(),
    );
    final command = config.command(
      executable: installation.path,
      modelPath: '/models/weMM',
      alias: 'alias',
      port: 12345,
      recognition: rules,
    );
    expect(config.contextLengthFor(recognition: rules), 2048);
    expect(config.inferenceConcurrency, 1);
    expect(
      command.arguments,
      containsAll([
        '--model',
        '/models/weMM',
        '--ane-quant',
        'original',
        '--parallel',
        '1',
        '--preload-modalities',
        '30',
      ]),
    );
    expect(command.arguments, isNot(contains('/ignored')));
    expect(command.arguments, isNot(contains('--n-gpu-layers')));
    expect(
      EngineParameterDefinitions.forEngine(config.family)
          .any((parameter) => parameter.name == '--mmproj'),
      isTrue,
    );
  });
}
