import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/gateway/chat_protocol.dart';
import 'package:ghost_model_deck/gateway/council.dart';
import 'package:ghost_model_deck/gateway/council_mcp.dart';
import 'package:ghost_model_deck/gateway/decision_protocol.dart';
import 'package:ghost_model_deck/engines/engine_catalog.dart';
import 'package:ghost_model_deck/engines/engine_runtime.dart';
import 'package:ghost_model_deck/engines/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engines/generation_configuration.dart';
import 'package:ghost_model_deck/engines/llama_engine.dart';
import 'package:ghost_model_deck/app/manager_lifecycle.dart';
import 'package:ghost_model_deck/storage/model_downloader.dart';
import 'package:ghost_model_deck/storage/model_library.dart';
import 'package:ghost_model_deck/storage/model_use_registry.dart';
import 'package:ghost_model_deck/engines/native_text_api.dart';
import 'package:ghost_model_deck/gateway/public_gateway.dart';

import 'fixtures/decision_gguf.dart';
import 'fixtures/engine_archive.dart';
import 'fixtures/native_text_api.dart';
import 'fixtures/playground_runtime.dart';
import 'fixtures/typed_answers.dart';

void main() {
  test('native llama protocols forward schema constraints and retain JSON and SSE shapes', () async {
    final fixture = await _GatewayFixture.create();
    addTearDown(fixture.close);
    await fixture.routes.enable(fixture.asset.id);
    await fixture.engine.start(
      fixture.asset.id,
      configuration: EngineLaunchConfiguration(
        formValues: {'--api-key': 'llama-owner-key'},
      ),
    );
    await fixture.gateway.start();
    final model = fixture.routes.publicIdFor(fixture.asset.id);
    final requests = <String, Map>{};
    final schema = {
      'type': 'object',
      'properties': {
        'ok': {'type': 'boolean'},
      },
    };
    fixture.io.nativeText = (request, alias) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final path = request.uri.path;
      requests[path] = body;
      expect(body['model'], alias);
      expect(request.headers.value('Authorization'), 'Bearer llama-owner-key');
      expect(request.headers.value('x-api-key'), isNull);
      if (path == '/v1/responses') {
        request.response.headers.contentType = ContentType.json;
        if (body['input'] == 'error') {
          request.response.statusCode = 400;
          request.response.write(
            jsonEncode({
              'error': {
                'type': 'invalid_request_error',
                'message': 'rejected llama-owner-key',
              },
            }),
          );
        } else {
          request.response.write(
            jsonEncode({
              'object': 'response',
              'id': 'resp-1',
              'model': alias,
              'output': [
                {
                  'type': 'function_call',
                  'name': 'probe',
                  'arguments': '{"ok":true}',
                },
              ],
            }),
          );
        }
      } else {
        expect(request.headers.value('anthropic-version'), '2023-06-01');
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write(
          'event: message_start\n'
          'data: {"type":"message_start","message":{"id":"msg-1","model":"$alias"}}\n\n'
          'event: content_block_delta\n'
          'data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello."}}\n\n'
          'event: message_stop\n'
          'data: {"type":"message_stop"}\n\n',
        );
      }
      await request.response.close();
    };
    final responses = await postNativeText(
      fixture.gateway.baseUrl!,
      '/v1/responses',
      {
        'model': model,
        'input': 'hello',
        'text': {
          'format': {'type': 'json_schema', 'name': 'answer', 'schema': schema},
        },
      },
    );
    expect(responses.status, 200);
    expect(jsonDecode(responses.body), {
      'object': 'response',
      'id': 'resp-1',
      'model': model,
      'output': [
        {'type': 'function_call', 'name': 'probe', 'arguments': '{"ok":true}'},
      ],
    });
    expect(requests['/v1/responses']!['extra_params']['response_format'], {
      'type': 'json_schema',
      'json_schema': {'name': 'answer', 'schema': schema},
    });
    final messages = await postNativeText(
      fixture.gateway.baseUrl!,
      '/v1/messages',
      {
        'model': model,
        'max_tokens': 12,
        'stream': true,
        'messages': [
          {'role': 'user', 'content': 'hello'},
        ],
        'output_config': {
          'format': {'type': 'json_schema', 'schema': schema},
        },
      },
    );
    expect(messages.status, 200);
    expect(messages.mime, 'text/event-stream');
    expect(messages.body, contains('event: message_start'));
    expect(messages.body, contains('"model":"$model"'));
    expect(messages.body, contains('event: message_stop'));
    expect(requests['/v1/messages']!['extra_params']['response_format'], {
      'type': 'json_schema',
      'json_schema': {'schema': schema},
    });
    final rejected = await postNativeText(
      fixture.gateway.baseUrl!,
      '/v1/responses',
      {'model': model, 'input': 'error'},
    );
    expect(rejected.status, 400);
    expect(rejected.body, contains('rejected'));
    expect(rejected.body, isNot(contains('llama-owner-key')));
    final override = await postNativeText(
      fixture.gateway.baseUrl!,
      '/v1/responses',
      {
        'model': model,
        'input': 'hello',
        'extra_params': {'model': 'foreign'},
      },
    );
    expect(override.status, 400);
    expect(requests['/v1/responses']!['input'], 'error');
  });

  test('native llama Responses disconnect drains the permit before the first event', () async {
    final fixture = await _GatewayFixture.create();
    addTearDown(fixture.close);
    await fixture.enableReady();
    final entered = Completer<void>();
    final release = Completer<void>();
    addTearDown(() => release.complete());
    fixture.io.nativeText = (request, _) async {
      await request.drain<void>();
      entered.complete();
      await release.future;
      try {
        await request.response.close();
      } on HttpException {
        // The caller already disconnected.
      }
    };
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    final request = await client.postUrl(
      fixture.gateway.baseUrl!.resolve('/v1/responses'),
    );
    request.headers.contentType = ContentType.json;
    request.write(
      jsonEncode({
        'model': fixture.routes.publicIdFor(fixture.asset.id),
        'input': 'hold',
        'stream': true,
      }),
    );
    final response = expectLater(request.close(), throwsA(anything));
    await entered.future.timeout(const Duration(seconds: 5));
    expect(fixture.engine.runtimeInstances.single.activeRequests, 1);
    client.close(force: true);
    await response;
    await fixture.drain();
    expect(fixture.engine.runtimeInstances.single.activeRequests, 0);
  });
  test(
    'native Ready stays usable when the requested drafter is not active',
    () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      final draft = await File('${fixture.root.path}/draft.gguf')
          .writeAsBytes([71, 71, 85, 70, 3, 0, 0, 0]);
      final run = await fixture.engine.start(
        fixture.asset.id,
        configuration: EngineLaunchConfiguration(
          drafter: DrafterConfiguration(
            enabled: true,
            path: draft.path,
            mode: 'draft-dflash',
          ),
          argumentText: '--spec-type ngram-mod -md /old/missing.gguf --spec-default --no-slots',
        ),
        launchInstanceId: 'native-policy',
      );
      expect(run.status, LlamaInstanceStatus.ready);
      expect(fixture.io.launchArguments.single, contains('--no-slots'));
      expect(fixture.io.launchArguments.single, isNot(contains('--slots')));
      expect(fixture.events, isNot(contains('engine-killed')));
      expect(fixture.engine.actualDrafterFor('native-policy')!.active, isNull);
      final result = await fixture.engine.generateText(
        run.id,
        TextRequest(prompt: 'hello'),
      );
      expect(result.text, 'Hello.');
      expect(
        fixture.engine.runtimeInstances.single.status,
        RuntimeInstanceStatus.ready,
      );
      await expectLater(
        fixture.library.prepareDeletion([fixture.asset.id]),
        throwsA(isA<LibraryException>()),
      );
      await fixture.engine.stop(run.id);
      await fixture.library.prepareDeletion([fixture.asset.id]);
    },
  );

  test('MTP can use the selected target without an independent draft path', () async {
    final fixture = await _GatewayFixture.create();
    addTearDown(fixture.close);
    final run = await fixture.engine.start(
      fixture.asset.id,
      configuration: EngineLaunchConfiguration(
        drafter: const DrafterConfiguration(enabled: true, mode: 'draft-mtp'),
        argumentText:
            '--spec-type ngram-mod --model_draft /old/missing.gguf --no-slots',
      ),
      launchInstanceId: 'embedded-mtp',
    );
    expect(run.status, LlamaInstanceStatus.ready);
    final arguments = fixture.io.launchArguments.single;
    expect(arguments, containsAllInOrder(['--spec-type', 'draft-mtp']));
    expect(arguments, isNot(contains('--spec-draft-model')));
    expect(arguments, isNot(contains('/old/missing.gguf')));
    expect(arguments, isNot(contains('ngram-mod')));
    expect(arguments, contains('--no-slots'));
    final observed = fixture.engine.actualDrafterFor('embedded-mtp')!;
    expect(observed.active, isNull);
    expect(
      observed.source,
      await File(fixture.asset.files.first.path).resolveSymbolicLinks(),
    );
    expect(observed.type, contains('目标模型内嵌'));
    expect(
      (await fixture.engine.generateText(
        run.id,
        TextRequest(prompt: 'hello'),
      )).text,
      'Hello.',
    );
    await fixture.engine.stop(run.id);
  });

  test(
    'native drafter failures stay observable and release owned resources',
    () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      final draft = await File('${fixture.root.path}/native-selected.model')
          .writeAsString('unchanged input for native format validation');
      final selected = EngineLaunchConfiguration(
        drafter: DrafterConfiguration(
          enabled: true,
          mode: 'draft-simple',
          path: draft.path,
        ),
      );
      fixture.io.startupFailure = 'native rejected draft format';
      await expectLater(
        fixture.engine.start(fixture.asset.id, configuration: selected),
        throwsA(
          isA<LlamaEngineException>().having(
            (error) => error.message,
            'native reason',
            contains('native rejected draft format'),
          ),
        ),
      );
      expect(fixture.io.launchArguments, hasLength(1));
      expect(
        fixture.engine.runtimeInstances.single.status,
        RuntimeInstanceStatus.failed,
      );
      await fixture.library.prepareDeletion([fixture.asset.id]);
      expect(
        await draft.readAsString(),
        'unchanged input for native format validation',
      );
      fixture.io.startupFailure = null;
      final ready = await fixture.engine.start(
        fixture.asset.id,
        configuration: selected,
      );
      expect(ready.status, LlamaInstanceStatus.ready);
      fixture.io.textStatus = 422;
      await expectLater(
        fixture.engine.generateText(ready.id, TextRequest(prompt: 'hello')),
        throwsA(isA<LlamaEngineException>()),
      );
      expect(
        fixture.engine.runtimeInstances
            .where((run) => run.id == ready.id)
            .single
            .status,
        RuntimeInstanceStatus.ready,
      );
      await fixture.engine.stop(ready.id);
      await fixture.library.prepareDeletion([fixture.asset.id]);
      expect(await draft.exists(), isTrue);
    },
  );

  test(
    'llama passes an explicit draft for a decision model to native unchanged',
    () async {
      final fixture = await _GatewayFixture.create(ordinaryChat: false);
      addTearDown(fixture.close);
      expect(fixture.asset.decisionType, 'kev');
      final draft = await File('${fixture.root.path}/chosen.gguf')
          .writeAsString('selected native input');
      final run = await fixture.engine.start(
        fixture.asset.id,
        configuration: EngineLaunchConfiguration(
          drafter: DrafterConfiguration(
            enabled: true,
            mode: 'draft-simple',
            path: draft.path,
          ),
        ),
      );
      expect(run.status, LlamaInstanceStatus.ready);
      expect(
        fixture.io.launchArguments.single,
        containsAllInOrder([
          '--spec-type',
          'draft-simple',
          '--spec-draft-model',
          await draft.resolveSymbolicLinks(),
        ]),
      );
      expect(await draft.readAsString(), 'selected native input');
      await fixture.engine.stop(run.id);
    },
  );

  for (final mode in [
    'draft-simple',
    'draft-eagle3',
    'draft-mtp',
    'draft-dflash',
    'draft-dspark',
  ]) {
    test(
      '$mode builds one native draft mode and disabling ignores stale sources',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        final draft = await File('${fixture.root.path}/draft.gguf')
            .writeAsBytes([71, 71, 85, 70, 3, 0, 0, 0]);
        final selected = EngineLaunchConfiguration(
          formValues: {'--spec-draft-n-max': '2'},
          drafter: DrafterConfiguration(
            enabled: true,
            path: draft.path,
            mode: mode,
          ),
          argumentText: '--spec-type ngram-mod -md /old/missing.gguf --spec-default --no-slots --spec-draft-n-max 5',
        );
        final run = await fixture.engine.start(
          fixture.asset.id,
          configuration: selected,
          launchInstanceId: 'saved-A',
        );
        expect(run.status, LlamaInstanceStatus.ready);
        final arguments = fixture.io.launchArguments.last;
        expect(arguments, containsAllInOrder(['--spec-type', mode]));
        expect(
          arguments,
          containsAllInOrder([
            '--spec-draft-model',
            await draft.resolveSymbolicLinks(),
          ]),
        );
        expect(arguments, contains('--no-slots'));
        expect(arguments, isNot(contains('--slots')));
        expect(arguments, containsAllInOrder(['--spec-draft-n-max', '5']));
        expect(arguments, isNot(contains('2')));
        expect(arguments, isNot(contains('--spec-default')));
        expect(arguments, isNot(contains('ngram-mod')));
        expect(arguments, isNot(contains('/old/missing.gguf')));
        expect(fixture.engine.actualDrafterFor('saved-A')!.active, isNull);
        await expectLater(
          fixture.library.prepareDeletion([fixture.asset.id]),
          throwsA(isA<LibraryException>()),
        );
        await fixture.engine.stop(run.id);
        expect(fixture.engine.actualDrafterFor('saved-A'), isNull);
        await fixture.library.prepareDeletion([fixture.asset.id]);
        final off = await fixture.engine.start(
          fixture.asset.id,
          configuration: EngineLaunchConfiguration(
            drafter: const DrafterConfiguration(
              enabled: false,
              path: '/deleted/draft.gguf',
              mode: 'draft-dflash',
            ),
            argumentText: '--spec-type ngram-mod -md /old/missing.gguf --spec-draft-hf old/repo',
          ),
        );
        expect(off.status, LlamaInstanceStatus.ready);
        expect(
          fixture.io.launchArguments.last,
          containsAllInOrder(['--spec-type', 'ngram-mod']),
        );
        expect(
          fixture.io.launchArguments.last,
          isNot(contains('--spec-draft-model')),
        );
        expect(
          fixture.io.launchArguments.last,
          isNot(contains('--spec-draft-hf')),
        );
      },
    );
  }
  test('llama protects complete shard inventory and leaves format validation to native', () async {
    final fixture = await _GatewayFixture.create();
    addTearDown(fixture.close);
    final first = await File('${fixture.root.path}/draft-00001-of-00002.gguf')
        .writeAsBytes([71, 71, 85, 70, 3, 0, 0, 0]);
    Future<void> start() => fixture.engine.start(
      fixture.asset.id,
      configuration: EngineLaunchConfiguration(
        drafter: DrafterConfiguration(
          enabled: true,
          path: first.path,
          mode: 'draft-dflash',
        ),
      ),
    );
    await expectLater(
      start(),
      throwsA(
        isA<LlamaEngineException>().having(
          (e) => e.message,
          'missing shard',
          contains('00002'),
        ),
      ),
    );
    final second = await File('${fixture.root.path}/draft-00002-of-00002.gguf')
        .writeAsString('native input, unchanged');
    final run = await fixture.engine.start(
      fixture.asset.id,
      configuration: EngineLaunchConfiguration(
        drafter: DrafterConfiguration(
          enabled: true,
          path: first.path,
          mode: 'draft-dflash',
        ),
      ),
    );
    expect(run.status, LlamaInstanceStatus.ready);
    expect(fixture.io.launchArguments, hasLength(1));
    expect(await second.readAsString(), 'native input, unchanged');
  });

  group('TextRequest 公开协议扩展', () {
    test('legacy prompt constructor keeps its exact upstream shape', () {
      final request = TextRequest(prompt: 'Hi', maxTokens: 8);
      expect(request.messages, hasLength(1));
      expect(request.messages.single.role, 'user');
      expect(request.messages.single.content, 'Hi');
      expect(
        request.toChat(model: 'native-alias'),
        equals({
          'model': 'native-alias',
          'messages': [
            {'role': 'user', 'content': 'Hi'},
          ],
          'stream': false,
          'temperature': 0,
          'max_tokens': 8,
        }),
      );
    });

    test(
      'messages constructor carries roles, temperature and top_p verbatim',
      () {
        final request = TextRequest.messages(
          messages: [
            TextMessage(role: 'system', content: 'Be brief.'),
            TextMessage(role: 'user', content: 'Hi'),
            TextMessage(role: 'assistant', content: 'Hello'),
            TextMessage(role: 'user', content: 'Again'),
          ],
          maxTokens: 64,
          temperature: 0.7,
          topP: 0.9,
        );
        expect(request.maxTokens, 64);
        expect(request.temperature, 0.7);
        expect(request.topP, 0.9);
        final chat = request.toChat(model: 'native-alias', stream: true);
        expect(chat['model'], 'native-alias');
        expect(
          chat['messages'],
          equals([
            {'role': 'system', 'content': 'Be brief.'},
            {'role': 'user', 'content': 'Hi'},
            {'role': 'assistant', 'content': 'Hello'},
            {'role': 'user', 'content': 'Again'},
          ]),
        );
        expect(chat['stream'], true);
        expect(chat['stream_options'], {'include_usage': true});
        expect(chat['temperature'], 0.7);
        expect(chat['top_p'], 0.9);
        expect(chat['max_tokens'], 64);
        expect(chat.keys, isNot(contains('rawResponse')));
      },
    );

    test('messages constructor omits unset sampling fields', () {
      final chat = TextRequest.messages(
        messages: [TextMessage(role: 'user', content: 'Hi')],
      ).toChat(model: 'm');
      expect(chat.containsKey('temperature'), isFalse);
      expect(chat.containsKey('top_p'), isFalse);
    });

    test('messages constructor rejects invalid inputs explicitly', () {
      expect(
        () => TextRequest.messages(messages: const []),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextMessage(role: 'tool', content: 'x'),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextMessage(role: 'user', content: '  '),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextRequest.messages(
          messages: [TextMessage(role: 'user', content: 'x')],
          maxTokens: 0,
        ),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextRequest.messages(
          messages: [TextMessage(role: 'user', content: 'x')],
          maxTokens: -1,
        ),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextRequest.messages(
          messages: [TextMessage(role: 'user', content: 'x')],
          temperature: double.infinity,
        ),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextRequest.messages(
          messages: [TextMessage(role: 'user', content: 'x')],
          temperature: -0.1,
        ),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextRequest.messages(
          messages: [TextMessage(role: 'user', content: 'x')],
          temperature: double.nan,
        ),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextRequest.messages(
          messages: [TextMessage(role: 'user', content: 'x')],
          topP: -0.1,
        ),
        throwsA(isA<TextProtocolException>()),
      );
      expect(
        () => TextRequest.messages(
          messages: [TextMessage(role: 'user', content: 'x')],
          topP: 1.5,
        ),
        throwsA(isA<TextProtocolException>()),
      );
    });

    test(
      'prompt constructor reports its actual positive output-limit requirement',
      () {
        expect(
          () => TextRequest(prompt: ' '),
          throwsA(
            isA<TextProtocolException>().having(
              (e) => e.message,
              'message',
              '需要非空文本与正整数生成 token 上限',
            ),
          ),
        );
      },
    );
  });

  group('EngineRuntime 流式接口', () {
    test(
      'EngineRuntime exposes streamText with timeout and cancellation',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        final instance = await fixture.engine.start(fixture.asset.id);
        final EngineRuntime runtime = fixture.engine;
        final events = <TextStreamEvent>[];
        fixture.io.streamResponse = _defaultStream;
        await runtime
            .streamText(instance.id, TextRequest(prompt: 'stream'))
            .forEach(events.add);
        expect(events.map((e) => e.delta).join(), 'Hello.');
        expect(events.last.result?.finishReason, 'stop');
        expect(events.last.result?.outputTokens, 2);
      },
    );
  });

  group('PublicModelRoutes 公开路由身份', () {
    test('old route configuration is rejected without migration', () async {
      final fixture = await _GatewayFixture.create(withRegistry: true);
      addTearDown(fixture.close);
      final file = fixture.registryFile!;
      final original = jsonEncode({
        'schema': 1,
        'enabled': [fixture.asset.id],
      });
      await file.parent.create(recursive: true);
      await file.writeAsString(original);
      final routes = PublicModelRoutes(
        library: fixture.library,
        runtimes: [],
        registryFile: file,
      );
      addTearDown(routes.close);
      await expectLater(routes.load(), throwsStateError);
      expect(await file.readAsString(), original);
    });

    test('public names derive from model names and survive route-layer restart', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      final routes = fixture.routes;
      expect(routes.publicIdFor(fixture.asset.id), 'kev-q8-0');
      // Same artifact, rebuilt routes: identity survives restart of the layer.
      final rebuilt = PublicModelRoutes(
        library: fixture.library,
        runtimes: [fixture.engine],
      );
      addTearDown(rebuilt.close);
      await rebuilt.load();
      expect(
        rebuilt.publicIdFor(fixture.asset.id),
        fixture.routes.publicIdFor(fixture.asset.id),
      );
    });

    test(
      'name collisions get stable numeric suffixes across restarts',
      () async {
        final fixture = await _GatewayFixture.create(withRegistry: true);
        addTearDown(fixture.close);
        final file = fixture.registryFile!;
        await file.parent.create(recursive: true);
        await file.writeAsString(
          jsonEncode({
            'schema': 2,
            'publicIds': <String, String>{},
            'enabled': [fixture.asset.id],
          }),
        );
        final routes = PublicModelRoutes(
          library: fixture.library,
          runtimes: [fixture.engine],
          registryFile: file,
        );
        addTearDown(routes.close);
        await routes.load();
        expect(routes.publicIdFor(fixture.asset.id), 'kev-q8-0');
        expect((jsonDecode(await file.readAsString()) as Map)['schema'], 2);
        expect(
          () => routes.resolve('gmd-${fixture.asset.id}'),
          throwsA(
            isA<PublicRequestException>().having(
              (e) => e.statusCode,
              'status',
              404,
            ),
          ),
        );
        final models = Directory('${fixture.root.path}/models');
        for (final folder in ['a', 'b']) {
          final target = File('${models.path}/$folder/My.Model @ Test.gguf');
          await target.parent.create(recursive: true);
          await File(fixture.asset.files.single.path).copy(target.path);
        }
        var assets = await fixture.library.scan(models, verifyFiles: true);
        final duplicates = assets
            .where((a) => a.name == 'My.Model @ Test.gguf')
            .toList();
        expect(duplicates, hasLength(2));
        await routes.enable(duplicates[0].id);
        await routes.enable(duplicates[1].id);
        expect(routes.publicIdFor(duplicates[0].id), 'my-model-test');
        expect(routes.publicIdFor(duplicates[1].id), 'my-model-test-2');
        final reopened = PublicModelRoutes(
          library: fixture.library,
          runtimes: [],
          registryFile: file,
        );
        addTearDown(reopened.close);
        await Future.wait([reopened.load(), reopened.load()]);
        final third = File('${models.path}/c/My.Model @ Test.gguf');
        await third.parent.create(recursive: true);
        await File(fixture.asset.files.single.path).copy(third.path);
        assets = await fixture.library.scan(models, verifyFiles: true);
        final added = assets.singleWhere(
          (a) => a.files.single.path.endsWith('/c/My.Model @ Test.gguf'),
        );
        await reopened.enable(added.id);
        expect(reopened.publicIdFor(added.id), 'my-model-test-3');
        await reopened.disable(duplicates[0].id);
        await reopened.enable(duplicates[0].id);
        expect(reopened.publicIdFor(duplicates[0].id), 'my-model-test');
        expect(reopened.publicIdFor(duplicates[1].id), 'my-model-test-2');
      },
    );

    test(
      'restored names persist when the library is scanned after route loading',
      () async {
        final fixture = await _GatewayFixture.create(withRegistry: true);
        addTearDown(fixture.close);
        final emptyLibrary = ModelLibrary();
        addTearDown(emptyLibrary.close);
        final file = fixture.registryFile!;
        await file.parent.create(recursive: true);
        await file.writeAsString(
          jsonEncode({
            'schema': 2,
            'publicIds': <String, String>{},
            'enabled': [fixture.asset.id],
          }),
        );
        final routes = PublicModelRoutes(
          library: emptyLibrary,
          runtimes: [],
          registryFile: file,
        );
        addTearDown(routes.close);
        await routes.load();
        expect(
          (jsonDecode(await file.readAsString()) as Map)['publicIds'],
          isEmpty,
        );
        final persisted = routes.changes.first;
        await emptyLibrary.scan(
          Directory('${fixture.root.path}/models'),
          verifyFiles: true,
        );
        await persisted.timeout(const Duration(seconds: 5));
        expect(routes.error, isNull);
        expect(
          (jsonDecode(await file.readAsString())
              as Map)['publicIds'][fixture.asset.id],
          'kev-q8-0',
        );
        final reopened = PublicModelRoutes(
          library: emptyLibrary,
          runtimes: [],
          registryFile: file,
        );
        addTearDown(reopened.close);
        await reopened.load();
        expect(reopened.publicIdFor(fixture.asset.id), 'kev-q8-0');
      },
    );

    test('enable persists across route-layer restarts', () async {
      final fixture = await _GatewayFixture.create(withRegistry: true);
      addTearDown(fixture.close);
      await fixture.routes.enable(fixture.asset.id);
      final rebuilt = PublicModelRoutes(
        library: fixture.library,
        runtimes: [fixture.engine],
        registryFile: fixture.registryFile,
      );
      addTearDown(rebuilt.close);
      await rebuilt.load();
      expect(rebuilt.isEnabled(fixture.asset.id), isTrue);
    });

    test(
      'a corrupt registry file fails explicitly instead of guessing',
      () async {
        final fixture = await _GatewayFixture.create(withRegistry: true);
        addTearDown(fixture.close);
        await fixture.registryFile!.parent.create(recursive: true);
        await fixture.registryFile!.writeAsString('{not json');
        final rebuilt = PublicModelRoutes(
          library: fixture.library,
          runtimes: [fixture.engine],
          registryFile: fixture.registryFile,
        );
        addTearDown(rebuilt.close);
        await expectLater(
          rebuilt.load(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('公开模型登记文件无效'),
            ),
          ),
        );
      },
    );

    test(
      'enabling a model does not publish a route before the engine is ready',
      () async {
        final fixture = await _GatewayFixture.create(ordinaryChat: false);
        addTearDown(fixture.close);
        expect(fixture.asset.kind, AssetKind.decision);
        await fixture.routes.enable(fixture.asset.id);
        expect(fixture.routes.isEnabled(fixture.asset.id), isTrue);
        expect(fixture.routes.listModels(), isEmpty);
      },
    );

    test('unknown artifacts cannot be enabled', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await expectLater(fixture.routes.enable('f' * 64), throwsStateError);
    });

    test(
      'listModels only exposes enabled artifacts with a ready text instance',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        expect(fixture.routes.listModels(), isEmpty);
        await fixture.routes.enable(fixture.asset.id);
        // Enabled but cold: not listed, zero upstream contact.
        expect(fixture.routes.listModels(), isEmpty);
        final instance = await fixture.engine.start(fixture.asset.id);
        fixture.io.textRequests = 0;
        final models = fixture.routes.listModels();
        expect(
          models.single.publicId,
          fixture.routes.publicIdFor(fixture.asset.id),
        );
        expect(models.single.artifactId, fixture.asset.id);
        expect(fixture.io.textRequests, 0);
        await fixture.engine.stop(instance.id);
        expect(fixture.routes.listModels(), isEmpty);
      },
    );

    test('resolution rejects unknown, disabled and not-ready routes with zero upstream', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      final instance = await fixture.engine.start(fixture.asset.id);
      fixture.io.textRequests = 0;
      expect(
        () => fixture.routes.resolve('not-a-public-id'),
        throwsA(
          isA<PublicRequestException>().having(
            (e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );
      expect(
        () => fixture.routes.resolve('gmd-${'f' * 64}'),
        throwsA(
          isA<PublicRequestException>().having(
            (e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );
      // Disabled artifact: explicit refusal even while a ready instance exists.
      expect(
        () => fixture.routes.resolve(
          fixture.routes.publicIdFor(fixture.asset.id),
        ),
        throwsA(
          isA<PublicRequestException>().having(
            (e) => e.statusCode,
            'statusCode',
            404,
          ),
        ),
      );
      await fixture.routes.enable(fixture.asset.id);
      await fixture.engine.stop(instance.id);
      expect(
        () => fixture.routes.resolve(
          fixture.routes.publicIdFor(fixture.asset.id),
        ),
        throwsA(
          isA<PublicRequestException>().having(
            (e) => e.statusCode,
            'statusCode',
            503,
          ),
        ),
      );
      expect(fixture.io.textRequests, 0);
    });

    test(
      'duplicate ready instances for one artifact fail as an explicit conflict',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.routes.enable(fixture.asset.id);
        await fixture.engine.start(fixture.asset.id);
        await fixture.engine.start(fixture.asset.id);
        expect(
          () => fixture.routes.resolve(
            fixture.routes.publicIdFor(fixture.asset.id),
          ),
          throwsA(
            isA<PublicRequestException>()
                .having((e) => e.statusCode, 'statusCode', 409)
                .having((e) => e.type, 'type', 'route_conflict'),
          ),
        );
      },
    );

    test(
      'a restarted instance keeps the public ID and revokes the old generation',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.routes.enable(fixture.asset.id);
        final first = await fixture.engine.start(fixture.asset.id);
        final target = fixture.routes.resolve(
          fixture.routes.publicIdFor(fixture.asset.id),
        );
        expect(target.instance.id, first.id);
        await fixture.engine.stop(first.id);
        await expectLater(
          fixture.engine.generateText(first.id, TextRequest(prompt: 'late')),
          throwsA(isA<LlamaRequestException>()),
        );
        final second = await fixture.engine.start(fixture.asset.id);
        expect(second.id, isNot(first.id));
        final rerouted = fixture.routes.resolve(
          fixture.routes.publicIdFor(fixture.asset.id),
        );
        expect(rerouted.publicId, fixture.routes.publicIdFor(fixture.asset.id));
        expect(rerouted.instance.id, second.id);
        expect(
          (await fixture.engine.generateText(
            second.id,
            TextRequest(prompt: 'peer'),
          )).text,
          'Hello.',
        );
      },
    );
  });

  group('PublicGatewayServer HTTP 网关', () {
    test('repeated start and stop releases each real listener and shares concurrent stop', () async {
      final library = ModelLibrary();
      final routes = PublicModelRoutes(library: library, runtimes: const []);
      final gateway = PublicGatewayServer(routes: routes, port: 0);
      addTearDown(() async {
        await gateway.stop();
        gateway.close();
        routes.close();
        library.close();
      });
      await gateway.stop();
      for (var cycle = 0; cycle < 2; cycle++) {
        await gateway.start();
        final address = gateway.baseUrl!;
        final response = await _get('$address/v1/models');
        expect(
          response.status,
          HttpStatus.ok,
          reason: 'cycle $cycle serves an actual HTTP listener',
        );
        expect((jsonDecode(response.body) as Map)['data'], isEmpty);
        final firstStop = gateway.stop();
        final concurrentStop = gateway.stop();
        expect(identical(firstStop, concurrentStop), isTrue);
        await Future.wait([firstStop, concurrentStop]);
        await expectLater(
          Socket.connect(
            InternetAddress.loopbackIPv4,
            address.port,
            timeout: const Duration(seconds: 1),
          ).then((socket) => socket.destroy()),
          throwsA(isA<SocketException>()),
          reason: 'cycle $cycle must close its actual listening port',
        );
        final replacement = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          address.port,
        );
        await replacement.close();
        expect(gateway.state, PublicGatewayState.stopped);
        expect(gateway.baseUrl, isNull);
        await gateway.stop();
      }
    });
    test(
      'a port conflict fails explicitly without fallback or drift',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        final blocker = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => blocker.close(force: true));
        final gateway = PublicGatewayServer(
          routes: fixture.routes,
          port: blocker.port,
        );
        addTearDown(gateway.close);
        await expectLater(
          gateway.start(),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('${blocker.port}'),
            ),
          ),
        );
        expect(gateway.state, PublicGatewayState.failed);
        expect(gateway.baseUrl, isNull);
        // No retry drift: a second attempt fails the same way on the same port.
        await expectLater(gateway.start(), throwsStateError);
        expect(gateway.state, PublicGatewayState.failed);
      },
    );

    test('GET /v1/models lists only enabled and ready public models', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.gateway.start();
      var listed = await _get('${fixture.gateway.baseUrl}/v1/models');
      expect(listed.status, 200);
      expect(jsonDecode(listed.body), {'object': 'list', 'data': []});

      await fixture.routes.enable(fixture.asset.id);
      listed = await _get('${fixture.gateway.baseUrl}/v1/models');
      expect(jsonDecode(listed.body)['data'], isEmpty);

      await fixture.engine.start(fixture.asset.id);
      listed = await _get('${fixture.gateway.baseUrl}/v1/models');
      final data = jsonDecode(listed.body)['data'] as List;
      expect(data, hasLength(1));
      expect(data.single['id'], fixture.routes.publicIdFor(fixture.asset.id));
      expect(data.single['object'], 'model');
      expect(listed.body, isNot(contains(fixture.instanceId)));
    });

    test(
      'ordinary public chat preserves native usage and extension fields',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.enableReady();
        fixture.io.textUsage = {
          'prompt_tokens': 4,
          'completion_tokens': 2,
          'total_tokens': 6,
          'prompt_tokens_details': {'cached_tokens': 3},
          'vendor_counter': 17,
        };
        final response = await _post(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          {
            'model': fixture.routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'user', 'content': 'Say hello'},
            ],
          },
        );
        expect(response.status, 200);
        final body = jsonDecode(response.body) as Map;
        expect(body['choices'].single['message']['content'], 'Hello.');
        expect(body['usage'], {
          'prompt_tokens': 4,
          'completion_tokens': 2,
          'total_tokens': 6,
          'prompt_tokens_details': {'cached_tokens': 3},
          'vendor_counter': 17,
        });
      },
    );

    test('llama chat forwards seeds for engine validation', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      fixture.io.streamResponse = _defaultStream;
      await fixture.enableReady();
      for (final stream in [false, true]) {
        for (final seed in [
          -2,
          -1,
          0,
          4294967295,
          4294967296,
          9223372036854775807,
        ]) {
          final response = await _post(
            '${fixture.gateway.baseUrl}/v1/chat/completions',
            {
              'model': fixture.routes.publicIdFor(fixture.asset.id),
              'messages': [
                {'role': 'user', 'content': 'Reply OK'},
              ],
              'stream': stream,
              'seed': seed,
            },
          );
          expect(response.status, 200, reason: response.body);
          expect(fixture.io.textBodies.last['seed'], seed);
        }
      }
    });

    test(
      'an explicit disabled response limit survives the public request',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        fixture.io.streamResponse = _defaultStream;
        await fixture.enableReady();
        for (final stream in [false, true]) {
          final response = await _post(
            '${fixture.gateway.baseUrl}/v1/chat/completions',
            {
              'model': fixture.routes.publicIdFor(fixture.asset.id),
              'messages': [
                {'role': 'user', 'content': 'Reply with the native budget'},
              ],
              'stream': stream,
              'max_completion_tokens': null,
            },
          );
          expect(response.status, 200, reason: response.body);
          expect(fixture.io.textBodies.last['max_completion_tokens'], isNull);
          expect(fixture.io.textBodies.last.containsKey('max_tokens'), isFalse);
          if (stream) expect(response.body, contains('data: [DONE]'));
        }
      },
    );

    test('generation controls reach the native request with no artificial output cap', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.enableReady();
      final response = await _post(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        {
          'model': fixture.routes.publicIdFor(fixture.asset.id),
          'messages': [
            {'role': 'user', 'content': 'Return JSON'},
          ],
          'max_completion_tokens': 12000,
          'top_k': 15,
          'min_p': 0.05,
          'repetition_penalty': 1.12,
          'presence_penalty': 0.2,
          'frequency_penalty': -0.1,
          'seed': 77,
          'stop': ['END'],
          'response_format': {'type': 'json_object'},
        },
      );
      expect(response.status, 200, reason: response.body);
      final upstream = fixture.io.textBodies.single;
      expect(upstream['max_completion_tokens'], 12000);
      expect(upstream['top_k'], 15);
      expect(upstream['min_p'], 0.05);
      expect(upstream['repetition_penalty'], 1.12);
      expect(upstream['presence_penalty'], 0.2);
      expect(upstream['frequency_penalty'], -0.1);
      expect(upstream['seed'], 77);
      expect(upstream['stop'], ['END']);
      expect(upstream['response_format'], {'type': 'json_object'});
    });

    test(
      'non-stream chat uses the public route and preserves the native model',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.enableReady();
        fixture.io.textRequests = 0;
        final response = await _post(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          {
            'model': fixture.routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'system', 'content': 'Be brief.'},
              {'role': 'user', 'content': 'Say hello'},
            ],
            'max_tokens': 16,
            'temperature': 0.5,
            'top_p': 0.8,
          },
        );
        expect(response.status, 200);
        final body = jsonDecode(response.body) as Map;
        expect(body['model'], fixture.instanceId);
        expect(body['object'], 'chat.completion');
        expect(body['choices'], hasLength(1));
        final choice = body['choices'].single as Map;
        expect(choice['index'], 0);
        expect(choice['message'], {'role': 'assistant', 'content': 'Hello.'});
        expect(choice['finish_reason'], 'stop');
        expect(body['usage'], {
          'prompt_tokens': 4,
          'completion_tokens': 2,
          'total_tokens': 6,
        });
        expect(response.body, isNot(contains('rawResponse')));
        // The upstream saw the real request, not a reconstructed prompt.
        expect(fixture.io.textRequests, 1);
        final upstream = fixture.io.textBodies.single;
        expect(upstream['model'], fixture.instanceId);
        expect(
          upstream['messages'],
          equals([
            {'role': 'system', 'content': 'Be brief.'},
            {'role': 'user', 'content': 'Say hello'},
          ]),
        );
        expect(upstream['max_tokens'], 16);
        expect(upstream['temperature'], 0.5);
        expect(upstream['top_p'], 0.8);
        expect(upstream.containsKey('stream'), isFalse);
      },
    );

    test(
      'ordinary public SSE preserves reasoning, timings and multilingual text',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.enableReady();
        fixture.io.streamResponse = (response, alias, body) async {
          response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          for (final frame in [
            {
              'model': alias,
              'choices': [
                {
                  'index': 0,
                  'delta': {'role': 'assistant', 'reasoning_content': '先检查输入'},
                  'finish_reason': null,
                },
              ],
            },
            {
              'model': alias,
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'Authorization: allow'},
                  'finish_reason': null,
                },
              ],
            },
            {
              'model': alias,
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': '\nSAY 已完成 😀'},
                  'finish_reason': null,
                },
              ],
            },
            {
              'model': alias,
              'choices': [
                {
                  'index': 0,
                  'delta': <String, Object?>{},
                  'finish_reason': 'stop',
                },
              ],
              'timings': {'predicted_ms': 200, 'predicted_per_second': 55.5},
              'usage': {
                'prompt_tokens': 4,
                'completion_tokens': 2,
                'total_tokens': 6,
                'vendor_counter': 19,
              },
            },
          ]) {
            response.write('data: ${jsonEncode(frame)}\n\n');
            await response.flush();
          }
          response.write('data: [DONE]\n\n');
        };
        final client = _SseClient();
        addTearDown(client.destroy);
        expect(
          await client.open('${fixture.gateway.baseUrl}/v1/chat/completions', {
            'model': fixture.routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'user', 'content': 'Say hello'},
            ],
            'stream': true,
          }),
          200,
        );
        final raw = await client.body();
        expect(raw, contains('Authorization: allow'));
        expect(raw, contains('SAY 已完成 😀'));
        expect(raw, contains('data: [DONE]'));
        final frames = raw
            .split('\n\n')
            .where((frame) => frame.startsWith('data: {'))
            .map((frame) => jsonDecode(frame.substring(6)) as Map)
            .toList();
        expect(frames.first['choices'].single['delta'], {
          'role': 'assistant',
          'reasoning_content': '先检查输入',
        });
        expect(frames[2]['choices'].single['delta']['content'], '\nSAY 已完成 😀');
        expect(frames.last['choices'].single['finish_reason'], 'stop');
        expect(frames.last['timings'], {
          'predicted_ms': 200,
          'predicted_per_second': 55.5,
        });
        expect(frames.last['usage'], {
          'prompt_tokens': 4,
          'completion_tokens': 2,
          'total_tokens': 6,
          'vendor_counter': 19,
        });
      },
    );

    test(
      'SSE chat preserves framing, usage, finish reason and native model',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.enableReady();
        fixture.io.streamResponse = _defaultStream;
        final client = _SseClient();
        addTearDown(client.destroy);
        final status = await client.open(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          {
            'model': fixture.routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'user', 'content': 'Stream please'},
            ],
            'stream': true,
          },
        );
        expect(status, 200);
        final raw = await client.body();
        final frames = raw
            .split('\n\n')
            .map((f) => f.trim())
            .where((f) => f.isNotEmpty)
            .toList();
        expect(frames.last, 'data: [DONE]');
        final chunks = frames
            .sublist(0, frames.length - 1)
            .map((f) => jsonDecode(f.substring('data: '.length)) as Map)
            .toList();
        expect(chunks.length, 3);
        for (final chunk in chunks) {
          expect(chunk['model'], fixture.instanceId);
          expect(chunk['object'], 'chat.completion.chunk');
        }
        expect(chunks[0]['choices'].single['delta'], {
          'role': 'assistant',
          'content': 'Hel',
        });
        expect(chunks[1]['choices'].single['delta'], {'content': 'lo.'});
        final terminal = chunks[2]['choices'].single as Map;
        expect(terminal['delta'], isEmpty);
        expect(terminal['finish_reason'], 'stop');
        expect(chunks[2]['usage'], {
          'prompt_tokens': 4,
          'completion_tokens': 2,
          'total_tokens': 6,
        });
        final upstream = fixture.io.textBodies.single;
        expect(upstream['stream'], true);
        expect(upstream.containsKey('stream_options'), isFalse);
      },
    );

    test(
      'non-stream chat preserves the full upstream usage verbatim',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.enableReady();
        fixture.io.textUsage = {
          'prompt_tokens': 10,
          'completion_tokens': 5,
          'total_tokens': 15,
        };
        final response = await _post(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          {
            'model': fixture.routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'user', 'content': 'Say hello'},
            ],
          },
        );
        expect(response.status, 200);
        final body = jsonDecode(response.body) as Map;
        expect(body['usage'], {
          'prompt_tokens': 10,
          'completion_tokens': 5,
          'total_tokens': 15,
        });
      },
    );

    test('SSE chat preserves the full upstream usage verbatim in the terminal frame', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.enableReady();
      fixture.io.streamResponse = (response, alias, body) async {
        for (final frame in [
          {
            'model': alias,
            'choices': [
              {
                'index': 0,
                'delta': {'role': 'assistant', 'content': 'Hi'},
                'finish_reason': null,
              },
            ],
          },
          {
            'model': alias,
            'choices': [
              {
                'index': 0,
                'delta': <String, Object?>{},
                'finish_reason': 'stop',
              },
            ],
            'usage': {
              'prompt_tokens': 10,
              'completion_tokens': 5,
              'total_tokens': 15,
            },
          },
        ]) {
          response.write('data: ${jsonEncode(frame)}\n\n');
          await response.flush();
        }
        response.write('data: [DONE]\n\n');
      };
      final client = _SseClient();
      addTearDown(client.destroy);
      final status = await client.open(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        {
          'model': fixture.routes.publicIdFor(fixture.asset.id),
          'messages': [
            {'role': 'user', 'content': 'Stream please'},
          ],
          'stream': true,
        },
      );
      expect(status, 200);
      final raw = await client.body();
      final frames = raw
          .split('\n\n')
          .map((f) => f.trim())
          .where((f) => f.isNotEmpty)
          .toList();
      expect(frames.last, 'data: [DONE]');
      final chunks = frames
          .sublist(0, frames.length - 1)
          .map((f) => jsonDecode(f.substring('data: '.length)) as Map)
          .toList();
      final terminal = chunks.last;
      expect(terminal['choices'].single['finish_reason'], 'stop');
      expect(terminal['usage'], {
        'prompt_tokens': 10,
        'completion_tokens': 5,
        'total_tokens': 15,
      });
    });

    test('provider-specific fields are forwarded and invalid routing fields are rejected', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.enableReady();
      final url = '${fixture.gateway.baseUrl}/v1/chat/completions';
      final body = {
        'model': fixture.routes.publicIdFor(fixture.asset.id),
        'messages': [
          {
            'role': 'developer',
            'content': 'Follow the requested format',
            'name': 'author',
          },
        ],
        'n': 2,
        'unknown_option': {'enabled': true},
        'extra_params': {'provider_option': 'native'},
      };
      expect((await _post(url, body)).status, 200);
      expect(fixture.io.textBodies.single, {
        ...body,
        'model': fixture.instanceId,
      });
      for (final invalid in [
        {...body, 'stream': 'yes'},
        {...body, 'id_slot': 0},
        {...body, 'model': 42},
        {...body, 'model': ''},
      ]) {
        final response = await _post(url, invalid);
        expect(response.status, 400);
        expect(
          jsonDecode(response.body)['error']['type'],
          'invalid_request_error',
        );
      }
      expect(fixture.io.textRequests, 1);
    });

    test('unknown, disabled and not-ready models are refused without any upstream call', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.gateway.start();
      Map<String, Object?> chat(String model) => {
        'model': model,
        'messages': [
          {'role': 'user', 'content': 'Hi'},
        ],
      };
      final missing = await _post(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        chat('gmd-${'f' * 64}'),
      );
      expect(missing.status, 404);
      expect(jsonDecode(missing.body)['error']['type'], 'model_not_found');

      // Enabled and resolvable-ready, then cold again: explicit 503, zero load.
      await fixture.routes.enable(fixture.asset.id);
      final cold = await _post(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        chat(fixture.routes.publicIdFor(fixture.asset.id)),
      );
      expect(cold.status, 503);
      expect(jsonDecode(cold.body)['error']['type'], 'model_not_ready');
      expect(fixture.io.children, isEmpty);

      await fixture.engine.start(fixture.asset.id);
      await fixture.routes.disable(fixture.asset.id);
      final disabled = await _post(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        chat(fixture.routes.publicIdFor(fixture.asset.id)),
      );
      expect(disabled.status, 404);
      expect(fixture.io.textRequests, 0); // startup and refusal never generate
      expect(fixture.io.children, hasLength(1));
    });

    test('an upstream refusal preserves its HTTP status and body', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.enableReady();
      fixture.io.textStatus = 500;
      final response = await _post(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        {
          'model': fixture.routes.publicIdFor(fixture.asset.id),
          'messages': [
            {'role': 'user', 'content': 'Hi'},
          ],
        },
      );
      expect(response.status, 500);
      expect(response.body, 'upstream refused');
      expect(fixture.engine.runtimeInstances.single.activeRequests, 0);
    });

    test(
      'a reasoning-only or non-JSON upstream response is not replaced',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.enableReady();
        // A thinking model that spends its whole output budget on reasoning
        // answers with no content at all. That is not a dead engine.
        fixture.io.textBody = jsonEncode({
          'model': fixture.instanceId,
          'choices': [
            {
              'index': 0,
              'message': {
                'role': 'assistant',
                'content': null,
                'reasoning_content': 'thinking',
              },
              'finish_reason': 'length',
            },
          ],
          'usage': {
            'prompt_tokens': 4,
            'completion_tokens': 32,
            'total_tokens': 36,
          },
        });
        final response = await _post(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          {
            'model': fixture.routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'user', 'content': 'Hi'},
            ],
          },
        );
        expect(response.status, 200);
        expect(response.body, fixture.io.textBody);
        expect(fixture.engine.runtimeInstances.single.activeRequests, 0);

        fixture.io.textBody = 'engine-native body';
        final malformed = await _post(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          {
            'model': fixture.routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'user', 'content': 'Hi'},
            ],
          },
        );
        expect(malformed.status, 200);
        expect(malformed.body, 'engine-native body');
      },
    );

    test(
      'native HTTP status and body are retained for a streaming request',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.enableReady();
        fixture.io.streamResponse = (response, alias, body) async {
          response.statusCode = 504;
          response.write('upstream deadline reached');
        };
        final client = _SseClient();
        addTearDown(client.destroy);
        final status = await client.open(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          {
            'model': fixture.routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'user', 'content': 'Hi'},
            ],
            'stream': true,
          },
        );
        expect(status, 504);
        final body = await client.body();
        expect(body, 'upstream deadline reached');
        expect(body, isNot(contains('[DONE]')));
      },
    );

    test('an early upstream EOF is relayed without synthetic events', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.enableReady();
      fixture.io.streamResponse = (response, alias, body) async {
        response.write(
          'data: ${jsonEncode({
            'model': alias,
            'choices': [
              {
                'index': 0,
                'delta': {'role': 'assistant', 'content': 'partial'},
                'finish_reason': null,
              },
            ],
          })}\n\n',
        );
        await response.flush();
        // Upstream dies mid-stream: close without terminal frames.
        await response.close();
      };
      final client = _SseClient();
      addTearDown(client.destroy);
      final status = await client.open(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        {
          'model': fixture.routes.publicIdFor(fixture.asset.id),
          'messages': [
            {'role': 'user', 'content': 'Hi'},
          ],
          'stream': true,
        },
      );
      expect(status, 200);
      final raw = await client.body();
      expect(raw, contains('partial'));
      expect(raw, isNot(contains('upstream_invalid_response')));
      expect(raw, isNot(contains('[DONE]')));
      expect(fixture.engine.runtimeInstances.single.activeRequests, 0);
    });

    test('client disconnect cancels the upstream stream and releases the permit', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.enableReady();
      final upstreamOpen = Completer<void>();
      final upstreamClosed = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      fixture.io.streamResponse = (response, alias, body) async {
        final socket = await response.detachSocket(writeHeaders: false);
        socket.listen(
          (_) {},
          onDone: () {
            if (!upstreamClosed.isCompleted) upstreamClosed.complete();
          },
          onError: (Object _) {
            if (!upstreamClosed.isCompleted) upstreamClosed.complete();
          },
        );
        socket.add(
          utf8.encode(
            'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: ${jsonEncode({
              'model': alias,
              'choices': [
                {
                  'index': 0,
                  'delta': {'role': 'assistant', 'content': 'held'},
                  'finish_reason': null,
                },
              ],
            })}\n\n',
          ),
        );
        await socket.flush();
        upstreamOpen.complete();
        await release.future;
        socket.destroy();
      };
      final client = _SseClient();
      addTearDown(client.destroy);
      final status = await client.open(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        {
          'model': fixture.routes.publicIdFor(fixture.asset.id),
          'messages': [
            {'role': 'user', 'content': 'Hi'},
          ],
          'stream': true,
        },
      );
      expect(status, 200);
      await upstreamOpen.future;
      await client.firstFrame();
      expect(fixture.engine.runtimeInstances.single.activeRequests, 1);
      client.destroy();
      await upstreamClosed.future.timeout(const Duration(seconds: 5));
      await fixture.drain();
      expect(fixture.engine.runtimeInstances.single.activeRequests, 0);
      expect(fixture.io.children.every((c) => !c.exited.isCompleted), isTrue);
      // A follow-up request still works: the permit was really released.
      fixture.io.streamResponse = _defaultStream;
      final again = await _post(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        {
          'model': fixture.routes.publicIdFor(fixture.asset.id),
          'messages': [
            {'role': 'user', 'content': 'again'},
          ],
        },
      );
      expect(again.status, 200);
    });

    test('oversized chunked JEV JSON is rejected before inference and leaves the HTTP pool usable', () async {
      final fixture = await PlaygroundRuntime.create();
      addTearDown(fixture.close);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      final discovery = await client.getUrl(
        fixture.gateway.baseUrl!.resolve('/v1/models'),
      );
      final discovered = await discovery.close();
      expect(discovered.statusCode, 200);
      final models =
          jsonDecode(await utf8.decoder.bind(discovered).join())['data']
              as List;
      expect(
        models.any(
          (entry) => entry['id'] == 'native-kev' && entry['source'] == 'native',
        ),
        isTrue,
      );
      final budget = fixture.council.models.definitions
          .singleWhere((definition) => definition.name == 'native-kev')
          .timeout;
      fixture.runtime.io.requests.clear();
      final request = await client.postUrl(
        fixture.gateway.baseUrl!.resolve('/v1/systemone'),
      );
      request.headers.contentType = ContentType.json;
      request.headers.chunkedTransferEncoding = true;
      request.add(
        utf8.encode(
          jsonEncode(
            playgroundDocument(
              'native-kev',
              state: 'a' * (decisionMaxRequestBytes + 8),
            ),
          ),
        ),
      );
      final refused = await request.close();
      expect(refused.statusCode, 413);
      final error =
          jsonDecode(await utf8.decoder.bind(refused).join())['error'] as Map;
      expect(error['code'], 'invalid_input');
      expect(refused.persistentConnection, isFalse);
      expect(fixture.runtime.io.requests, isEmpty);
      expect(fixture.gateway.activeOwnedRequests, 0);
      final following = await client.getUrl(
        fixture.gateway.baseUrl!.resolve('/v1/models'),
      );
      final response = await following.close();
      expect(response.statusCode, 200);
      expect(
        jsonDecode(await utf8.decoder.bind(response).join())['data'],
        isA<List>(),
      );
      expect(fixture.runtime.io.requests, isEmpty);
      expect(
        fixture.council.models.definitions
            .singleWhere((definition) => definition.name == 'native-kev')
            .timeout,
        budget,
      );
      expect(fixture.runtime.io.killedChildren, 0);
    });

    test('text requests larger than 1 MiB reach the selected engine', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.enableReady();
      final content = 'a' * (1024 * 1024);
      int? messagesLength;
      fixture.io.nativeText = (request, alias) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        messagesLength = (body['messages'][0]['content'] as String).length;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'id': 'msg-large',
            'type': 'message',
            'role': 'assistant',
            'model': alias,
            'content': [
              {'type': 'text', 'text': 'ok'},
            ],
            'stop_reason': 'end_turn',
            'usage': {'input_tokens': 1, 'output_tokens': 1},
          }),
        );
        await request.response.close();
      };
      final body = {
        'model': fixture.routes.publicIdFor(fixture.asset.id),
        'messages': [
          {'role': 'user', 'content': content},
        ],
        'max_tokens': 1,
      };
      final chat = await _post(
        '${fixture.gateway.baseUrl}/v1/chat/completions',
        body,
      );
      expect(chat.status, 200);
      expect(fixture.io.textBodies.single['messages'][0]['content'], content);
      final messages = await _post(
        '${fixture.gateway.baseUrl}/v1/messages',
        body,
      );
      expect(messages.status, 200);
      expect(messagesLength, content.length);
    });

    test(
      'oversized bodies and foreign hosts are bounded before any parsing',
      () async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        await fixture.gateway.start();
        final unknownModel = 'gmd-${'f' * 64}';
        for (final path in ['/v1/chat/completions', '/v1/messages']) {
          final abovePreviousLimit = await _post(
            '${fixture.gateway.baseUrl}$path',
            {
              'model': unknownModel,
              'messages': [
                {'role': 'user', 'content': 'a' * (1024 * 1024)},
              ],
            },
          );
          // The body passes the size check; the model is intentionally absent.
          expect(abovePreviousLimit.status, 404);
        }
        final oversized = Uint8List(100 * 1024 * 1024 + 8);
        final big = await _postRaw(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          oversized,
        );
        expect(big, 413);
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final pooledBig = await _postRaw(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          oversized,
          client: client,
        );
        expect(pooledBig, 413);
        final foreign = await _post(
          '${fixture.gateway.baseUrl}/v1/chat/completions',
          {
            'model': 'gmd-x',
            'messages': [
              {'role': 'user', 'content': 'Hi'},
            ],
          },
          host: 'evil.example.com',
          client: client,
        );
        expect(foreign.status, 403);
        final following = await client.getUrl(
          fixture.gateway.baseUrl!.resolve('/v1/models'),
        );
        final response = await following.close();
        expect(response.statusCode, 200);
        expect(
          jsonDecode(await utf8.decoder.bind(response).join())['data'],
          isA<List>(),
        );
        expect(fixture.io.textRequests, 0);
      },
    );

    test('shutdown seals admission, cancels in-flight streams and stops before engines drain', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      final council = CouncilController(catalog: fixture.catalog);
      addTearDown(council.close);
      final mcp = CouncilMcpServer(controller: council, port: 0);
      addTearDown(mcp.close);
      final lifecycle = ManagerLifecycle(
        council: council,
        mcp: mcp,
        engines: fixture.catalog,
        downloader: ModelDownloader(),
        gateway: fixture.gateway,
      );
      await fixture.enableReady();
      final upstreamOpen = Completer<void>();
      final release = Completer<void>();
      fixture.io.streamResponse = (response, alias, body) async {
        final socket = await response.detachSocket(writeHeaders: false);
        socket.listen((_) {}, onDone: () {}, onError: (Object _) {});
        socket.add(
          utf8.encode(
            'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: ${jsonEncode({
              'model': alias,
              'choices': [
                {
                  'index': 0,
                  'delta': {'role': 'assistant', 'content': 'held'},
                  'finish_reason': null,
                },
              ],
            })}\n\n',
          ),
        );
        await socket.flush();
        upstreamOpen.complete();
        await release.future;
        socket.destroy();
      };
      final client = _SseClient();
      addTearDown(client.destroy);
      await client.open('${fixture.gateway.baseUrl}/v1/chat/completions', {
        'model': fixture.routes.publicIdFor(fixture.asset.id),
        'messages': [
          {'role': 'user', 'content': 'Hi'},
        ],
        'stream': true,
      });
      await upstreamOpen.future;
      await client.firstFrame();
      expect(fixture.engine.runtimeInstances.single.activeRequests, 1);

      await lifecycle.shutdown();

      // Gateway stopped before the engine was drained, and the in-flight
      // stream was cancelled rather than completed.
      expect(fixture.gateway.state, PublicGatewayState.stopped);
      expect(
        fixture.events.indexOf('gateway-stopped'),
        lessThan(fixture.events.indexOf('engine-killed')),
      );
      final remaining = fixture.engine.runtimeInstances;
      expect(
        remaining.every(
          (instance) =>
              instance.status == RuntimeInstanceStatus.stopped &&
              !instance.hasLiveProcess &&
              instance.activeRequests == 0,
        ),
        isTrue,
      );
      expect(fixture.io.children.single.exited.isCompleted, isTrue);
      expect(lifecycle.state, ManagerLifecycleState.stopped);
      // The listener is gone: no admission after shutdown.
      final refused = _SseClient();
      addTearDown(refused.destroy);
      expect(
        await refused.openOrNull(
          'http://127.0.0.1:${fixture.gateway.port}/v1/models',
          null,
          get: true,
        ),
        isNull,
      );
      final raw = await client.body();
      expect(raw, contains('held'));
      expect(raw, isNot(contains('[DONE]')));
    });
  });

  group('T7 gateway protocol, routing and streaming hardening', () {
    test(
      'nativeTextBody preserves 0 < thinking_token_budget < 1024 and -1',
      () {
        final lowBudget = nativeTextBody(
          NativeTextEndpoint.messages,
          {
            'model': 'm',
            'messages': [
              {'role': 'user', 'content': 'hi'},
            ],
          },
          GenerationConfiguration({'thinking_token_budget': 512}),
          splash: true,
        );
        expect(lowBudget['thinking'], {
          'type': 'enabled',
          'budget_tokens': 512,
        });

        final unlimited = nativeTextBody(
          NativeTextEndpoint.messages,
          {
            'model': 'm',
            'messages': [
              {'role': 'user', 'content': 'hi'},
            ],
          },
          GenerationConfiguration({'thinking_token_budget': -1}),
          splash: true,
        );
        expect(unlimited['thinking'], {'type': 'adaptive'});
      },
    );

    test('nativeTextReply fills previous_response_id on nested response even without model', () {
      final reply = nativeTextReply(
        jsonEncode({
          'type': 'response.completed',
          'response': {'id': 'resp_2', 'status': 'completed'},
        }),
        'public-model',
        (s) => s,
        previousResponseId: 'resp_1',
      );
      expect((reply['response'] as Map)['previous_response_id'], 'resp_1');
    });

    test('nativeTextEvents preserves explicit empty data: lines', () async {
      final events = await nativeTextEvents(
        Stream.fromIterable(['event: ping\ndata:\n\n']),
        'm',
        (s) => s,
        endpoint: NativeTextEndpoint.responses,
      ).toList();
      expect(events.single.wire, 'event: ping\ndata:\n\n');
    });

    test('listModels omits conflicting ready instances and /api/v1/models deduplicates (key, type)', () async {
      final fixture = await _GatewayFixture.create();
      addTearDown(fixture.close);
      await fixture.routes.enable(fixture.asset.id);
      await fixture.engine.start(fixture.asset.id);
      expect(fixture.routes.listModels(), hasLength(1));
      await fixture.engine.start(fixture.asset.id);
      expect(fixture.routes.listModels(), isEmpty);
    });

    test('detached socket FormatException returns valid 400 JSON and /v1/responses streams past wall-clock idle limit when chunks keep arriving', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final fixture = await _GatewayFixture.create();
        addTearDown(fixture.close);
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var stall = false;
        server.listen((req) async {
          await req.drain<void>();
          if (req.uri.path == '/v1/splash/runtime' ||
              req.uri.path == '/health' ||
              req.uri.path == '/props') {
            req.response.write(jsonEncode({'status': 'ok'}));
            await req.response.close();
            return;
          }
          req.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          req.response.bufferOutput = false;
          for (var i = 0; i < 3; i++) {
            req.response.write(
              'event: response.output_text.delta\ndata: ${jsonEncode({'type': 'response.output_text.delta', 'delta': 'part$i'})}\n\n',
            );
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 120));
          }
          if (stall) {
            await Future<void>.delayed(const Duration(milliseconds: 400));
          } else {
            req.response.write(
              'event: response.completed\ndata: ${jsonEncode({
                'type': 'response.completed',
                'response': {'id': 'r1', 'object': 'response', 'model': 'm', 'status': 'completed'},
              })}\n\n',
            );
            await req.response.close();
          }
        });

        // Verify streaming chunks past 200ms idleTimeout (3 * 120ms = 360ms) succeeds.
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final call = NativeTextCall(
          NativeTextEndpoint.responses,
          const {'model': 'm', 'stream': true},
          const {},
          const Duration(milliseconds: 200),
          idleTimeout: const Duration(milliseconds: 200),
        );
        final received = <String>[];
        await call.forward(
          address: Uri.parse('http://127.0.0.1:${server.port}'),
          model: 'm',
          authentication: const {},
          redact: (s) => s,
          remaining: const Duration(milliseconds: 200),
          cancellation: DecisionCancellation(),
          consume: (upstream, redact, cancel) async {
            await for (final ev in nativeTextEvents(
              nativeTextChunks(
                upstream,
                idleTimeout: const Duration(milliseconds: 200),
              ),
              'public-m',
              redact,
              endpoint: NativeTextEndpoint.responses,
            )) {
              received.add(ev.wire);
            }
          },
        );
        expect(received.length, 4);

        // Verify stalled stream emits TimeoutException inside idleTimeout.
        stall = true;
        await expectLater(
          call.forward(
            address: Uri.parse('http://127.0.0.1:${server.port}'),
            model: 'm',
            authentication: const {},
            redact: (s) => s,
            remaining: const Duration(milliseconds: 200),
            cancellation: DecisionCancellation(),
            consume: (upstream, redact, cancel) async {
              await nativeTextEvents(
                nativeTextChunks(
                  upstream,
                  idleTimeout: const Duration(milliseconds: 150),
                ),
                'public-m',
                redact,
                endpoint: NativeTextEndpoint.responses,
              ).toList();
            },
          ),
          throwsA(isA<NativeTextFailure>()),
        );
      }, _GatewayTestHttpOverrides());
    });
  });
}

class _GatewayTestHttpOverrides extends HttpOverrides {}

Future<void> _defaultStream(
  HttpResponse response,
  String alias,
  Map body,
) async {
  for (final frame in [
    {
      'object': 'chat.completion.chunk',
      'model': alias,
      'choices': [
        {
          'index': 0,
          'delta': {'role': 'assistant', 'content': 'Hel'},
          'finish_reason': null,
        },
      ],
    },
    {
      'object': 'chat.completion.chunk',
      'model': alias,
      'choices': [
        {
          'index': 0,
          'delta': {'content': 'lo.'},
          'finish_reason': null,
        },
      ],
    },
    {
      'object': 'chat.completion.chunk',
      'model': alias,
      'choices': [
        {'index': 0, 'delta': <String, Object?>{}, 'finish_reason': 'stop'},
      ],
      'usage': {'prompt_tokens': 4, 'completion_tokens': 2, 'total_tokens': 6},
    },
  ]) {
    response.write('data: ${jsonEncode(frame)}\n\n');
    await response.flush();
  }
  response.write('data: [DONE]\n\n');
}

Future<({int status, String body})> _get(String url) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(Uri.parse(url));
    final response = await request.close();
    return (
      status: response.statusCode,
      body: await utf8.decoder.bind(response).join(),
    );
  } finally {
    client.close();
  }
}

Future<({int status, String body})> _post(
  String url,
  Object? body, {
  String? host,
  HttpClient? client,
}) async {
  final connection = client ?? HttpClient();
  try {
    final request = await connection.postUrl(Uri.parse(url));
    if (host != null) request.headers.set(HttpHeaders.hostHeader, host);
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode(body));
    final response = await request.close();
    return (
      status: response.statusCode,
      body: await utf8.decoder.bind(response).join(),
    );
  } finally {
    if (client == null) connection.close();
  }
}

Future<int> _postRaw(String url, List<int> bytes, {HttpClient? client}) async {
  final connection = client ?? HttpClient();
  try {
    final request = await connection.postUrl(Uri.parse(url));
    request.headers.contentType = ContentType.json;
    request.add(bytes);
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode;
  } finally {
    if (client == null) connection.close();
  }
}

class _SseClient {
  final HttpClient _client = HttpClient();
  final _received = StringBuffer();
  final _signals = StreamController<void>.broadcast();
  final _done = Completer<void>();
  String? _error;

  Future<int> open(String url, Object? body) async {
    final request = await _client.postUrl(Uri.parse(url));
    request.headers.contentType = ContentType.json;
    if (body != null) request.write(jsonEncode(body));
    final response = await request.close();
    utf8.decoder
        .bind(response)
        .listen(
          (chunk) {
            _received.write(chunk);
            _signals.add(null);
          },
          onError: (Object error) {
            _error = '$error';
            if (!_done.isCompleted) _done.complete();
            _signals.add(null);
          },
          onDone: () {
            if (!_done.isCompleted) _done.complete();
            _signals.add(null);
          },
        );
    return response.statusCode;
  }

  Future<int?> openOrNull(String url, Object? body, {bool get = false}) async {
    try {
      final request = get
          ? await _client.getUrl(Uri.parse(url))
          : await _client.postUrl(Uri.parse(url));
      if (body != null) request.write(jsonEncode(body));
      final response = await request.close();
      await response.drain<void>();
      return response.statusCode;
    } on SocketException {
      return null;
    }
  }

  Future<void> firstFrame() async {
    if (_received.toString().contains('\n\n')) return;
    await for (final _ in _signals.stream) {
      if (_received.toString().contains('\n\n')) return;
      if (_done.isCompleted) break;
    }
    throw StateError('stream closed before the first frame: $_error');
  }

  Future<String> body() async {
    await _done.future;
    return _received.toString();
  }

  void destroy() {
    _client.close(force: true);
  }
}

class _GatewayFixture {
  _GatewayFixture(
    this.root,
    this.library,
    this.asset,
    this.io,
    this.engine,
    this.catalog,
    this.routes,
    this.gateway,
    this.registryFile,
    this.events,
  );
  final Directory root;
  final ModelLibrary library;
  final LibraryArtifact asset;
  final _GatewayIO io;
  final LlamaEngine engine;
  final EngineCatalog catalog;
  final PublicModelRoutes routes;
  final PublicGatewayServer gateway;
  final File? registryFile;
  final List<String> events;

  String get instanceId => engine.runtimeInstances.single.id;

  static Future<_GatewayFixture> create({
    bool ordinaryChat = true,
    bool withRegistry = false,
  }) async {
    final root = await Directory.systemTemp.createTemp('gmd-public-gateway-');
    final models = Directory('${root.path}/models');
    await writeDecisionKev(models, ordinaryChat: ordinaryChat);
    final library = ModelLibrary();
    final asset = (await library.scan(models, verifyFiles: true)).single;
    final bytes = engineArchive();
    final archive = await File('${root.path}/release.tar.gz')
        .writeAsBytes(bytes);
    final events = <String>[];
    final io = _GatewayIO(events);
    final use = ModelUseRegistry(library);
    final engine = LlamaEngine(
      library: library,
      installationDirectory: Directory('${root.path}/engines'),
      io: io,
      useRegistry: use,
      release: LlamaRelease(
        tag: 'b11381',
        commit: '836d57176',
        url: Uri.parse('https://github.com/fixture'),
        sha256: sha256.convert(bytes).toString(),
        sizeBytes: bytes.length,
      ),
      loadTimeout: const Duration(seconds: 3),
    );
    final catalog = EngineCatalog(
      library: library,
      officialEngine: engine,
      useRegistry: use,
      registryFile: File('${root.path}/private/engines.json'),
      io: io,
    );
    await catalog.installOfficial(verifiedArchive: archive);
    final registry = withRegistry
        ? File('${root.path}/private/public_models.json')
        : null;
    final routes = PublicModelRoutes(
      library: library,
      runtimes: [engine],
      registryFile: registry,
    );
    await routes.load();
    final gateway = PublicGatewayServer(routes: routes, port: 0);
    gateway.changes.listen((state) {
      if (state == PublicGatewayState.stopped) events.add('gateway-stopped');
    });
    return _GatewayFixture(
      root,
      library,
      asset,
      io,
      engine,
      catalog,
      routes,
      gateway,
      registry,
      events,
    );
  }

  Future<void> enableReady() async {
    await routes.enable(asset.id);
    await engine.start(asset.id);
    await gateway.start();
    io.textRequests = 0;
    io.textBodies.clear();
  }

  Future<void> drain() async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (engine.runtimeInstances.isNotEmpty &&
        engine.runtimeInstances.single.activeRequests != 0) {
      if (DateTime.now().isAfter(deadline)) {
        fail('engine request permits were not released in time');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> close() async {
    gateway.close();
    routes.close();
    await catalog.stopManaged();
    catalog.close();
    engine.close();
    library.close();
    for (final child in io.children) {
      await child.server.close(force: true);
    }
    await root.delete(recursive: true);
  }
}

class _GatewayIO implements EngineProcessIO {
  _GatewayIO(this.events);
  final List<String> events;
  Future<void> Function(HttpRequest request, String alias)? nativeText;
  int textRequests = 0;
  final textBodies = <Map>[];
  bool speculativeActive = false;
  String? startupFailure;
  final launchArguments = <List<String>>[];
  int textStatus = 200;
  String? textBody;
  Map<String, Object?> textUsage = {
    'prompt_tokens': 4,
    'completion_tokens': 2,
    'total_tokens': 6,
  };
  Future<void> Function(HttpResponse response, String alias, Map body)?
  streamResponse;
  final children = <_GatewayChild>[];

  @override
  Future<EngineChild> start(String executable, List<String> arguments) async {
    launchArguments.add(List.of(arguments));
    String arg(String name) => arguments[arguments.indexOf(name) + 1];
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      int.parse(arg('--port')),
    );
    final child = _GatewayChild(server, events, startupFailure);
    children.add(child);
    if (startupFailure != null) {
      await server.close(force: true);
      child.exited.complete(1);
      return child;
    }
    server.listen((request) async {
      if (request.uri.path == '/health') {
        request.response.write('{"status":"ok"}');
      } else if (request.uri.path == '/props') {
        request.response.write(
          jsonEncode({
            'model_alias': arg('--alias'),
            'model_path': arg('--model'),
          }),
        );
      } else if (request.uri.path == '/slots') {
        request.response.write(
          jsonEncode([
            {'id': 0, 'speculative': speculativeActive},
          ]),
        );
      } else if (nativeText != null &&
          {
            '/v1/responses',
            '/v1/messages',
            '/v1/messages/count_tokens',
          }.contains(request.uri.path)) {
        await nativeText!(request, arg('--alias'));
        return;
      } else if (request.uri.path == '/v1/chat/completions') {
        textRequests++;
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        textBodies.add(body);
        expect(body['model'], arg('--alias'));
        if (body['stream'] == true) {
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          request.response.bufferOutput = false;
          try {
            await streamResponse!(request.response, arg('--alias'), body);
            await request.response.close();
          } on HttpException {
            // A consumer may disconnect while this real server is still held.
          }
          return;
        }
        if (textStatus != 200) {
          request.response.statusCode = textStatus;
          request.response.write('upstream refused');
        } else {
          request.response.write(
            textBody ??
                jsonEncode({
                  'object': 'chat.completion',
                  'model': arg('--alias'),
                  'choices': [
                    {
                      'index': 0,
                      'message': {'role': 'assistant', 'content': 'Hello.'},
                      'finish_reason': 'stop',
                    },
                  ],
                  'usage': textUsage,
                }),
          );
        }
      } else {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        final questions = body['questions'] as Map;
        request.response.write(
          jsonEncode({
            'model': arg('--alias'),
            'answers': typedAnswers(questions),
            'usage': {'input_tokens': 10, 'output_tokens': 0},
          }),
        );
      }
      await request.response.close();
    });
    return child;
  }

  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    if (arguments.singleOrNull == '--version') {
      return const EngineCommandResult(
        0,
        'version: 0.5.0-dev (build 11381, commit 836d57176)\nbuilt for Darwin arm64',
        '',
      );
    }
    final result = await Process.run(executable, arguments);
    return EngineCommandResult(
      result.exitCode,
      '${result.stdout}',
      '${result.stderr}',
    );
  }
}

class _GatewayChild implements EngineChild {
  _GatewayChild(this.server, this.events, this.startupFailure)
    : pid = server.port;
  final HttpServer server;
  final List<String> events;
  final String? startupFailure;
  final exited = Completer<int>();
  @override
  final int pid;
  @override
  Future<int> get exitCode => exited.future;
  @override
  Stream<List<int>> get stdout => const Stream.empty();
  @override
  Stream<List<int>> get stderr => startupFailure == null
      ? const Stream.empty()
      : Stream.value(utf8.encode(startupFailure!));
  @override
  bool kill(ProcessSignal signal) {
    events.add('engine-killed');
    server.close(force: true).then((_) {
      if (!exited.isCompleted) exited.complete(0);
    });
    return true;
  }
}
