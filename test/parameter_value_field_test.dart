import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/engine_parameter_definitions.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/ui/parameter_editor.dart';
import 'package:ghost_model_deck/ui/parameter_value_field.dart';

void main() {
  testWidgets(
    'ParameterValueField quantity custom switch stays on custom, duration defaults to s, empty numeric emits null, and undo clears',
    (tester) async {
      Object? quantityValue = 'auto';
      Object? durationValue;
      Object? numberValue = 42;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => Column(
                children: [
                  ParameterValueField(
                    id: 'qty',
                    definition: const EngineParameterDefinition(
                      '--max-memory',
                      '最大内存',
                      'resources',
                      ParameterKind.quantity,
                      initial: 'auto',
                    ),
                    value: quantityValue,
                    onChanged: (v) => setState(() => quantityValue = v),
                  ),
                  ParameterValueField(
                    id: 'dur',
                    definition: const EngineParameterDefinition(
                      '--idle-release',
                      '空闲释放',
                      'resources',
                      ParameterKind.duration,
                    ),
                    value: durationValue,
                    onChanged: (v) => setState(() => durationValue = v),
                  ),
                  ParameterValueField(
                    id: 'num',
                    definition: const EngineParameterDefinition(
                      '--ctx-size',
                      '上下文大小',
                      'resources',
                      ParameterKind.integer,
                    ),
                    value: numberValue,
                    onChanged: (v) => setState(() => numberValue = v),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // Switch quantity from auto to custom: must NOT snap back to inherit.
      await tester.tap(find.byKey(const Key('parameter-choice:qty')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('指定数值').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('parameter-quantity:qty')), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('parameter-quantity:qty')),
        '8',
      );
      await tester.pump();
      expect(quantityValue, '8');

      // Undo clears custom amount and returns to inherit.
      await tester.tap(find.byTooltip('恢复默认').first);
      await tester.pumpAndSettle();
      expect(quantityValue, isNull);
      expect(find.byKey(const Key('parameter-quantity:qty')), findsNothing);

      // Duration custom defaults unit to 's'.
      await tester.tap(find.byKey(const Key('parameter-choice:dur')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('指定数值').last);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('parameter-quantity:dur')),
        '15',
      );
      await tester.pump();
      expect(durationValue, '15s');

      // Clearing numeric field emits null without error.
      await tester.enterText(
        find.byKey(const Key('parameter-number:num')),
        '   ',
      );
      await tester.pump();
      expect(numberValue, isNull);
    },
  );

  testWidgets(
    'ParameterEditor preserves field state across search, paginates summary dialog, and detects explicit null vs inherit',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var generationValues = <String, Object?>{'max_tokens': null};
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => ParameterEditor(
                family: EngineFamily.llamaCpp,
                formValues: const {},
                initialFormValues: const {},
                generationValues: generationValues,
                initialGenerationValues: const {},
                onFormChanged: (_) {},
                onGenerationChanged: (v) =>
                    setState(() => generationValues = v),
                onDrafterChanged: (_) {},
                capacityChanges: [
                  for (var i = 0; i < 7; i++)
                    (label: '槽位$i', before: 1024, after: 2048),
                ],
              ),
            ),
          ),
        ),
      );

      expect(find.text('1 项参数已修改'), findsOneWidget);

      // Search keeps SingleChildScrollView & field state mounted across keystrokes.
      final scrollFinder = find.byKey(
        const ValueKey('parameter-scroll:generation-basic'),
      );
      final scrollBefore = tester.element(scrollFinder);
      await tester.enterText(find.byKey(const Key('parameter-search')), '生');
      await tester.pump();
      expect(identical(scrollBefore, tester.element(scrollFinder)), isTrue);
      final fieldFinder = find.ancestor(
        of: find.byKey(const Key('parameter-field:generation:max_tokens')),
        matching: find.byType(ParameterValueField),
      );
      final fieldBefore = tester.state(fieldFinder);
      await tester.enterText(find.byKey(const Key('parameter-search')), '生成');
      await tester.pump();
      expect(identical(fieldBefore, tester.state(fieldFinder)), isTrue);

      // Summary dialog pagination works.
      await tester.tap(find.text('状态与生效'));
      await tester.pumpAndSettle();
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: dialog, matching: find.text('1 / 2')),
        findsOneWidget,
      );
      await tester.tap(find.descendant(of: dialog, matching: find.text('下一页')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: dialog, matching: find.text('2 / 2')),
        findsOneWidget,
      );
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();
    },
  );

  testWidgets(
    'ParameterValueField tolerates valueMode absent from valueModeChoices',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ParameterValueField(
              id: 'mode-fallback',
              definition: const EngineParameterDefinition(
                'thinking_token_budget',
                '思考 token 预算',
                'generation-thinking',
                ParameterKind.integer,
              ),
              value: null,
              valueMode: ParameterValueMode.unlimited,
              valueModeChoices: const [
                (ParameterValueMode.inherit, '继承'),
                (ParameterValueMode.custom, '指定数值'),
              ],
              onModeChanged: (_) {},
              onChanged: (_) {},
            ),
          ),
        ),
      );
      expect(
        find.byKey(const Key('parameter-number:mode-fallback')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
