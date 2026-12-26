import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_definitions.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/launch_instances.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';

import 'fixtures/splash_help.dart';
import 'splash_engine_test.dart' show SplashRuntimeFixture;

const _option = '--experimental-quantized-ffn';
const _oldHelp =
    '$splashCurrentHelp\n  $_option {on,off}  old experimental FFN\n';

EngineParameterRecognition _recognition(String help) =>
    EngineParameterRecognition.fromHelp(
      help,
      family: EngineFamily.splash,
      version: 'retired FFN compatibility fixture',
    );

void main() {
  test('retired FFN remains hidden even if older help advertises it', () {
    for (final rules in [
      EngineParameterRecognition.builtIn(family: EngineFamily.splash),
      _recognition(splashCurrentHelp),
      _recognition(_oldHelp),
    ]) {
      final fields = EngineParameterDefinitions.forEngine(
        EngineFamily.splash,
        recognition: rules,
      );
      expect(fields.map((field) => field.name), isNot(contains(_option)));
      expect(
        fields.map((field) => field.name),
        isNot(contains('--ane-ffn-share')),
      );
      expect(fields.map((field) => field.name), contains('--disable-ane'));
    }
  });

  test('old FFN form and text are retained but omitted from actual argv', () {
    for (final rules in [
      EngineParameterRecognition.builtIn(family: EngineFamily.splash),
      _recognition(splashCurrentHelp),
      _recognition(_oldHelp),
    ]) {
      for (final saved in ['on', 'off']) {
        for (final text in [
          '',
          '$_option on',
          '$_option=off',
          '--experimental-quantized on',
          '$_option off $_option=on',
        ]) {
          final config = EngineLaunchConfiguration(
            family: EngineFamily.splash,
            formValues: {
              _option: saved,
              '--ane-ffn-share': '0.25',
              '--max-context': '8192',
            },
            argumentText: '$text --kv-format bf16',
          );
          final restored = EngineLaunchConfiguration.fromJson(config.toJson());
          final command = restored.command(
            executable: 'splash',
            modelPath: '/model',
            recognition: rules,
          );
          expect(
            command.arguments.where((v) => v.startsWith('--experimental')),
            isEmpty,
          );
          expect(command.arguments, isNot(contains('on')));
          expect(command.arguments, isNot(contains('off')));
          expect(command.arguments, isNot(contains('--ane-ffn-share')));
          expect(command.arguments, isNot(contains('0.25')));
          expect(
            command.arguments,
            containsAll(['--max-context', '8192', '--kv-format', 'bf16']),
          );
          expect(command.notices.join(), contains('已移除'));
          expect(restored.toJson(), config.toJson());
        }
      }
    }
  });

  test(
    'saved instance starts and restarts without the retired option',
    () async {
      final fixture = await SplashRuntimeFixture.create(helpOutput: _oldHelp);
      addTearDown(fixture.close);
      final cpp = LlamaEngine(
        library: fixture.library,
        installationDirectory: Directory('${fixture.root.path}/cpp'),
      );
      addTearDown(cpp.close);
      final catalog = EngineCatalog(
        library: fixture.library,
        officialEngine: cpp,
        useRegistry: ModelUseRegistry(fixture.library),
        registryFile: File('${fixture.root.path}/engines.json'),
        splashIO: fixture.io,
      );
      addTearDown(catalog.close);
      addTearDown(catalog.shutdown);
      final entry = await catalog.link(fixture.source.path);
      await catalog.readParameters(entry.id);
      final store = LaunchInstances(
        catalog: catalog,
        file: File('${fixture.root.path}/instances.json'),
      );
      addTearDown(store.close);
      final saved = await store.save(
        name: 'Existing instance',
        artifactId: fixture.asset.id,
        engineId: entry.id,
        configuration: EngineLaunchConfiguration(
          family: EngineFamily.splash,
          formValues: {_option: 'on'},
          argumentText: '$_option=on --max-context 8K',
          drafter: const DrafterConfiguration(enabled: false),
        ),
      );
      final reopened = LaunchInstances(catalog: catalog, file: store.file);
      addTearDown(reopened.close);
      await reopened.load();
      for (var attempt = 0; attempt < 2; attempt++) {
        final run = await reopened.start(saved.id);
        expect(run.status, RuntimeInstanceStatus.ready);
        expect(fixture.io.launchArguments.last, isNot(contains(_option)));
        expect(fixture.io.launchArguments.last, isNot(contains('$_option=on')));
        expect(
          fixture.io.launchArguments.last,
          containsAllInOrder(['--max-context', '8K']),
        );
        expect(
          reopened.find(saved.id)!.configuration.formValues[_option],
          'on',
        );
        expect(
          reopened.find(saved.id)!.configuration.argumentText,
          '$_option=on --max-context 8K',
        );
        await reopened.stop(saved.id);
      }
    },
  );
}
