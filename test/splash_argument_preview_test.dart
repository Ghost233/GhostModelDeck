import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/ui/parameter_editor.dart';

void main() {
  testWidgets('Splash preview follows Web toggle and 10.0.2 options', (
    tester,
  ) async {
    const family = EngineFamily.splash;
    final recognition = EngineParameterRecognition.fromHelp(
      '--no-webui  disable chat\n--decode-gap MS  gap\n--expert-file-cache {off,on}  cache',
      version: '10.0.2',
      family: family,
    );
    var values = {'--decode-gap': '250', '--expert-file-cache': 'on'};
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => ParameterEditor(
              family: family,
              recognition: recognition,
              formValues: values,
              onFormChanged: (v) => setState(() => values = v),
              generationValues: const {},
              onGenerationChanged: (_) {},
              onDrafterChanged: (_) {},
              showDrafter: false,
              showGeneration: false,
              command:
                  EngineLaunchConfiguration(
                    family: family,
                    formValues: values,
                  ).command(
                    executable: '/engine',
                    modelPath: '/model',
                    recognition: recognition,
                  ),
            ),
          ),
        ),
      ),
    );
    String preview() => tester
        .widget<SelectableText>(
          find.byKey(const Key('launch-argument-preview')),
        )
        .data!;
    expect(preview(), contains('--decode-gap 250'));
    expect(preview(), contains('--expert-file-cache on'));
    await tester.enterText(
      find.byKey(const Key('parameter-search')),
      '--no-webui',
    );
    await tester.pumpAndSettle();
    for (final label in ['开启', '关闭']) {
      await tester.tap(find.byKey(const Key('parameter-choice:--no-webui')));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pumpAndSettle();
      expect(preview().contains('--no-webui'), label == '关闭');
    }
  });
}
