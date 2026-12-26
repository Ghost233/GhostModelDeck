import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/engine_parameter_recognition.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/ui/parameter_editor.dart';

import 'fixtures/parameter_editor_navigation.dart';
import 'fixtures/splash_help.dart';

void main() {
  for (final help in [
    splashCurrentHelp,
    '$splashCurrentHelp\n  --experimental-quantized-ffn {on,off}  old FFN\n',
  ]) {
    testWidgets('retired FFN control is hidden while ANE controls remain', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1400, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final recognition = EngineParameterRecognition.fromHelp(
        help,
        family: EngineFamily.splash,
        version: 'retired FFN fixture',
      );
      final values = {'--experimental-quantized-ffn': 'on'};
      final command =
          EngineLaunchConfiguration(
            family: EngineFamily.splash,
            formValues: values,
          ).command(
            executable: 'splash',
            modelPath: '/model',
            recognition: recognition,
          );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ParameterEditor(
              family: EngineFamily.splash,
              formValues: values,
              onFormChanged: (_) {},
              generationValues: const {},
              onGenerationChanged: (_) {},
              onDrafterChanged: (_) {},
              recognition: recognition,
              command: command,
              showGeneration: false,
              showDrafter: false,
            ),
          ),
        ),
      );
      await selectParameterGroup(tester, '计算与 ANE');
      expect(
        find.byKey(const Key('loading:--experimental-quantized-ffn')),
        findsNothing,
      );
      expect(find.textContaining('实验性量化 FFN'), findsNothing);
      expect(find.byKey(const Key('loading:--ane-ffn-share')), findsNothing);
      expect(find.byKey(const Key('loading:--disable-ane')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
