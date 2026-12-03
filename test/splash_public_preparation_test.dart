import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engine_launch_configuration.dart';
import 'package:ghost_model_deck/engine_runtime.dart';
import 'package:ghost_model_deck/llama_engine.dart';
import 'package:ghost_model_deck/model_library.dart';
import 'package:ghost_model_deck/model_use_registry.dart';
import 'package:ghost_model_deck/public_gateway.dart';
import 'package:ghost_model_deck/splash_engine.dart';
import 'package:ghost_model_deck/splash_preparation.dart';

import 'fixtures/splash_1_4_help.dart';
import 'fixtures/native_text_api.dart';
import 'splash_engine_test.dart' show SplashRuntimeFixture, SplashTestProcessIO;

// External installer I/O seam; GMD's preparation runs in a real Python process.
const _publicInstaller = r'''
import hashlib, json
from pathlib import Path
class ModelError(Exception): pass
def prepare_local_model(target, draft=None, *, mmproj=None, language_only=False, models_dir=None):
    engine = Path(__file__).parent.parent
    mode = json.loads((engine / 'public-mode.json').read_text())
    (engine / 'public-call.json').write_text(json.dumps(dict(target=str(target), draft=str(draft) if draft else None, mmproj=mmproj, language_only=language_only, models_dir=str(models_dir))))
    if mode.get('failure'): raise ModelError(mode['failure'])
    target, root = Path(target), Path(models_dir)
    if mode.get('implicit_draft'): draft = Path(mode['implicit_draft'])
    key = hashlib.sha256(json.dumps([str(target), str(draft), mmproj, language_only, mode], sort_keys=True).encode()).hexdigest()
    directory = root / '.resolved' / key
    if mode.get('outside'): directory = engine / 'outside'
    if directory.exists(): return directory
    directory.mkdir(parents=True)
    metadata = root / '.metadata' / key
    metadata.mkdir(parents=True)
    (metadata / 'config.json').write_text('{"vocab_size": 32}')
    (metadata / 'tokenizer.json').write_text('{}')
    (metadata / 'tokenizer_config.json').write_text('{}')
    targets = list(target.glob('*.safetensors')) if target.is_dir() else [target]
    if mode.get('extra_target'):
        extra = engine / 'extra.gguf'
        extra.write_text('unselected')
        targets.append(extra)
    paths = {'target/' + p.name:p for p in targets}
    vision_format = 'none'
    if not language_only:
        if target.is_dir():
            vision_format = 'safetensors'
            paths['vision/b.safetensors'] = paths.pop('target/b.safetensors')
        else:
            vision_format = 'gguf'
            paths['vision/mmproj.gguf'] = Path(mmproj)
    paths.update({'config.json':metadata / 'config.json', 'tokenizer/config.json':metadata / 'config.json', 'tokenizer/tokenizer.json':metadata / 'tokenizer.json', 'tokenizer/tokenizer_config.json':metadata / 'tokenizer_config.json'})
    if draft:
        for p in Path(draft).iterdir():
            if p.is_file() and p.name != 'model.safetensors.index.json': paths['draft/' + p.name] = p
    files = {}
    for name, path in paths.items():
        path = path.resolve()
        link = directory / name
        link.parent.mkdir(parents=True, exist_ok=True)
        link.symlink_to(path)
        stat = path.stat()
        files[name] = dict(path=str(path), bytes=stat.st_size, mtime_ns=stat.st_mtime_ns, ctime_ns=stat.st_ctime_ns, digest=hashlib.sha256(path.read_bytes()).hexdigest())
    record = dict(version=1, model=str(target), family=mode.get('family','Qwen3.5-4B'), target_format='mlx-affine' if target.is_dir() else 'gguf', vision_format=vision_format, sources=dict(target=dict(repo=str(target),revision=None), draft=dict(repo=str(draft),revision=None) if draft else None), files=files)
    (directory / 'model.json').write_text(json.dumps(record))
    return directory
''';

void main() {
  test(
    'public Splash chat relays exact SSE bytes and native HTTP errors',
    () async {
      final fixture = await SplashRuntimeFixture.create();
      addTearDown(fixture.close);
      final engine = fixture.engine();
      addTearDown(engine.close);
      addTearDown(engine.shutdown);
      await engine.bindModel(fixture.asset.id, fixture.assembly);
      await engine.startRuntime(fixture.asset.id);
      final routes = PublicModelRoutes(
        library: fixture.library,
        runtimes: [engine],
      );
      addTearDown(routes.close);
      await routes.enable(fixture.asset.id);
      final gateway = PublicGatewayServer(routes: routes, port: 0);
      addTearDown(gateway.stop);
      await gateway.start();
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      const raw =
          ': engine keepalive\r\n\r\n'
          'data:  {"choices":[{"delta":{"reasoning_content":"想😀"}}]}\r\n\r\n'
          'data: {"error":{"code":"request_timeout"}}\r\n\r\n'
          'data: [DONE]\r\n\r\n';
      for (final status in [200, 504]) {
        final content = status == 200
            ? raw
            : '{"error":{"code":"request_timeout"}}';
        fixture.io.nativeText = (request, alias) async {
          final body =
              jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          expect(body['model'], alias);
          expect(body['timeout'], 0.001);
          expect(body['stream_options'], {'include_usage': false});
          final response = request.response;
          response.statusCode = status;
          response.headers.contentType = status == 200
              ? ContentType('text', 'event-stream', charset: 'utf-8')
              : ContentType.json;
          await Future<void>.delayed(const Duration(milliseconds: 30));
          final bytes = utf8.encode(content);
          response.bufferOutput = false;
          response.add(bytes.take(67).toList());
          await response.flush();
          response.add(bytes.skip(67).toList());
          await response.close();
        };
        final request = await client.postUrl(
          gateway.baseUrl!.resolve('/v1/chat/completions'),
        );
        request.headers.contentType = ContentType.json;
        request.write(
          jsonEncode({
            'model': routes.publicIdFor(fixture.asset.id),
            'messages': [
              {'role': 'user', 'content': 'fixture'},
            ],
            'stream': true,
            'timeout': 0.001,
            'stream_options': {'include_usage': false},
          }),
        );
        final response = await request.close();
        expect(response.statusCode, status);
        expect(await utf8.decoder.bind(response).join(), content);
      }
    },
  );

  test(
    'Splash detects the native MLX vision tower without preparing a model',
    () async {
      final fixture = await _fixture();
      addTearDown(fixture.close);
      final directory = await Directory('${fixture.root.path}/mlx').create();
      final weights = await File('${directory.path}/model.safetensors')
          .writeAsString('fixture');
      final config = File('${directory.path}/config.json');
      await File('${fixture.source.path}/install/hub.py').writeAsString('''
class Repository:
    @staticmethod
    def local_directory(path): return path
''');
      await File('${fixture.source.path}/install/upstream.py').writeAsString('''
import json
from types import SimpleNamespace
def mlx_target(repo, language_only):
    assert language_only is False
    config = json.loads((repo / 'config.json').read_text())
    if config.get('failure'): raise ValueError('no compatible vision tower')
    return SimpleNamespace(vision_format=config['vision_format'])
''');
      final asset = LibraryArtifact(
        id: 'mlx',
        files: [
          LibraryFile(path: weights.path, sizeBytes: await weights.length()),
        ],
        format: 'Safetensors',
        kind: AssetKind.chat,
        integrity: AssetIntegrity.unknown,
        engineCapability: EngineCapability.awaitingVerification,
      );
      Future<SplashVision> detect() => detectSplashVision(
        io: NativeEngineProcessIO(),
        python: File(Platform.environment['GMD_TEST_PYTHON']!),
        engine: fixture.source,
        artifact: asset,
      );
      for (final format in ['safetensors', 'none']) {
        await config.writeAsString(jsonEncode({'vision_format': format}));
        expect(await detect(), (
          enabled: format == 'safetensors',
          projector: null,
        ));
      }
      await config.writeAsString('{"failure":true}');
      await expectLater(
        detect(),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'native error',
            contains('no compatible vision tower'),
          ),
        ),
      );
      expect(
        await File('${fixture.source.path}/public-call.json').exists(),
        isFalse,
      );
      expect(
        await Directory('${fixture.root.path}/public-models').exists(),
        isFalse,
      );
    },
  );

  test(
    'Splash decision instances prepare and load the selected visual projector',
    () async {
      final fixture = await _fixture(
        ordinaryChat: false,
        mode: {'family': 'H2O-Lightning-4B'},
      );
      addTearDown(fixture.close);
      final projector = await File('${fixture.root.path}/chosen-mmproj.gguf')
          .writeAsString('vision fixture');
      final config = EngineLaunchConfiguration(
        family: EngineFamily.splash,
        drafter: const DrafterConfiguration(enabled: false),
        splashVision: (enabled: true, projector: projector.path),
      );
      final engine = SplashEngine(
        installation: fixture.installation,
        library: fixture.library,
        useRegistry: ModelUseRegistry(fixture.library),
        io: _PublicProcessIO(fixture.io),
        runtimeDirectory: Directory(
          '${fixture.root.path}/decision-vision-runtime',
        ),
        configurationFor: (_) => config,
        saveBinding: (_) async {},
      );
      addTearDown(engine.close);
      addTearDown(engine.shutdown);
      fixture.io.monitorStatus = {
        'vision': true,
        'input_modalities': ['text', 'image'],
      };
      final run = await engine.startWithConfiguration(
        fixture.asset.id,
        config,
        launchInstanceId: 'visual-decision',
      );
      expect(run.status, RuntimeInstanceStatus.ready);
      expect(run.inputModalities, ['text', 'image']);
      expect(engine.actualVisionFor('visual-decision'), projector.path);
      expect((await _call(fixture))['language_only'], isFalse);
      expect((await _call(fixture))['mmproj'], projector.path);
    },
  );

  test('Splash vision detects a projector, accepts manual override and reports loaded images', () async {
    final fixture = await _fixture();
    addTearDown(fixture.close);
    final install = fixture.source.path;
    await File('$install/install/hub.py').writeAsString('''
class Repository:
    @staticmethod
    def local_files(name, files): return files
''');
    await File('$install/install/upstream.py').writeAsString('''
def select_vision(files):
    if len(files) != 1: raise RuntimeError('ambiguous projector')
    return next(iter(files)), None
''');
    EngineLaunchConfiguration config({
      String? projector,
      bool enabled = true,
    }) => EngineLaunchConfiguration(
      family: EngineFamily.splash,
      drafter: const DrafterConfiguration(enabled: false),
      splashVision: (enabled: enabled, projector: projector),
    );
    final engine = SplashEngine(
      installation: fixture.installation,
      library: fixture.library,
      useRegistry: ModelUseRegistry(fixture.library),
      io: _PublicProcessIO(fixture.io),
      runtimeDirectory: Directory('${fixture.root.path}/vision-runtime'),
      configurationFor: (_) => config(enabled: false),
      saveBinding: (_) async {},
    );
    addTearDown(engine.close);
    addTearDown(engine.shutdown);
    final asset = fixture.asset;
    await expectLater(
      engine.prepareModelBinding(asset.id, configuration: config()),
      throwsA(predicate((Object error) => '$error'.contains('手动选择视觉投影文件'))),
    );
    final folder = File(asset.files.single.path).parent;
    final automatic = await File('${folder.path}/target-mmproj-BF16.gguf')
        .writeAsString('auto');
    final ambiguous = await File('${folder.path}/mmproj-alternate.gguf')
        .writeAsString('alternate');
    await expectLater(
      engine.prepareModelBinding(asset.id, configuration: config()),
      throwsA(
        predicate((Object error) => '$error'.contains('ambiguous projector')),
      ),
    );
    await expectLater(
      engine.detectVisionProjector(asset),
      throwsA(
        predicate((Object error) => '$error'.contains('ambiguous projector')),
      ),
    );
    final manual = await File('${fixture.root.path}/chosen-projector.gguf')
        .writeAsString('manual');
    final selected = EngineLaunchConfiguration.fromJson(
      config(projector: manual.path).toJson(),
    );
    expect(selected.splashVision.projector, manual.path);
    expect(selected.loadingIdentity, isNot(config().loadingIdentity));
    final manualBinding = await engine.prepareModelBinding(
      asset.id,
      configuration: selected,
    );
    expect(
      manualBinding.roles['vision/mmproj.gguf'],
      await manual.resolveSymbolicLinks(),
    );
    expect((await _call(fixture))['mmproj'], manual.path);
    await ambiguous.delete();
    expect(await engine.detectVisionProjector(asset), automatic.path);
    fixture.io.monitorStatus = {
      'vision': true,
      'input_modalities': ['text', 'image', 'pdf'],
    };
    final run = await engine.startWithConfiguration(
      asset.id,
      config(),
      launchInstanceId: 'visual',
    );
    expect((await _call(fixture))['mmproj'], automatic.path);
    expect(run.inputModalities, ['text', 'image', 'pdf']);
    expect(
      engine.actualVisionFor('visual'),
      await automatic.resolveSymbolicLinks(),
    );

    final routes = PublicModelRoutes(
      library: fixture.library,
      runtimes: [engine],
    );
    addTearDown(routes.close);
    await routes.enable(asset.id);
    final gateway = PublicGatewayServer(routes: routes, port: 0);
    addTearDown(gateway.stop);
    await gateway.start();
    final model = routes.publicIdFor(asset.id);
    expect(gateway.readyTextModel(model)!.instance.inputModalities, [
      'text',
      'image',
      'pdf',
    ]);
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        gateway.baseUrl!.resolve('/v1/models'),
      );
      final result = await request.close();
      final models = jsonDecode(await utf8.decoder.bind(result).join()) as Map;
      expect(models['data'][0]['vision'], isTrue);
      expect(models['data'][0]['input_modalities'], ['text', 'image', 'pdf']);
    } finally {
      client.close(force: true);
    }
    final parts = [
      {'type': 'text', 'text': 'Describe this image'},
      {
        'type': 'image_url',
        'image_url': {'url': 'data:image/png;base64,AAAA'},
      },
    ];
    fixture.io.nativeText = (request, alias) async {
      final input = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      expect(input['model'], alias);
      expect(input['messages'][0]['content'], parts);
      request.response.write(
        jsonEncode({
          'object': 'chat.completion',
          'model': alias,
          'choices': [],
        }),
      );
      await request.response.close();
    };
    final imageRequest = {
      'model': model,
      'messages': [
        {'role': 'user', 'content': parts},
      ],
    };
    final reply = await postNativeText(
      gateway.baseUrl!,
      '/v1/chat/completions',
      imageRequest,
    );
    expect(reply.status, 200);
    expect(jsonDecode(reply.body)['model'], model);

    await engine.stop(run.id);
    fixture.io.monitorStatus = {
      'vision': false,
      'input_modalities': ['text'],
    };
    final textRun = await engine.startWithConfiguration(
      asset.id,
      config(enabled: false, projector: manual.path),
    );
    expect(textRun.inputModalities, ['text']);
    expect((await _call(fixture))['mmproj'], isNull);
    expect((await _call(fixture))['language_only'], isTrue);
    final denied = await postNativeText(
      gateway.baseUrl!,
      '/v1/chat/completions',
      imageRequest,
    );
    expect(denied.status, 400);
  });
  test(
    'public launches refresh stale or unread help before composing argv',
    () async {
      final fixture = await _fixture();
      addTearDown(fixture.close);
      for (final cached in ['', '--tokenizer DIRECTORY  legacy tokenizer\n']) {
        final installation = SplashInstallation.fromJson({
          ...fixture.installation.toJson(),
          'help': cached,
        });
        final engine = SplashEngine(
          installation: installation,
          library: fixture.library,
          useRegistry: ModelUseRegistry(fixture.library),
          io: _PublicProcessIO(fixture.io),
          runtimeDirectory: Directory(
            '${fixture.root.path}/cached-${cached.length}',
          ),
          configurationFor: (_) =>
              EngineLaunchConfiguration(family: EngineFamily.splash),
          saveBinding: (_) async {},
        );
        try {
          final run = await engine.startWithConfiguration(
            fixture.asset.id,
            EngineLaunchConfiguration(
              family: EngineFamily.splash,
              drafter: const DrafterConfiguration(enabled: false),
              formValues: {'--experimental-quantized-ffn': 'on'},
            ),
          );
          expect(run.status, RuntimeInstanceStatus.ready);
          expect(
            fixture.io.launchArguments.last,
            isNot(contains('--tokenizer')),
          );
          expect(
            fixture.io.launchArguments.last,
            containsAllInOrder(['--experimental-quantized-ffn', 'on']),
          );
        } finally {
          await engine.shutdown();
          await engine.close();
        }
      }
    },
  );

  test('public local preparation preserves native record and selected sources through restart', () async {
    final fixture = await _fixture();
    addTearDown(fixture.close);
    final io = _PublicProcessIO(fixture.io);
    final engine = SplashEngine(
      installation: fixture.installation,
      library: fixture.library,
      useRegistry: ModelUseRegistry(fixture.library),
      io: io,
      runtimeDirectory: Directory('${fixture.root.path}/runtime'),
      configurationFor: (_) =>
          EngineLaunchConfiguration(family: EngineFamily.splash),
      saveBinding: (_) async {},
    );
    addTearDown(engine.close);
    addTearDown(engine.shutdown);
    final config = EngineLaunchConfiguration(
      family: EngineFamily.splash,
      drafter: const DrafterConfiguration(enabled: false),
      formValues: {'--experimental-quantized-ffn': 'on'},
    );
    final binding = await engine.prepareModelBinding(
      fixture.asset.id,
      configuration: config,
    );
    final manifest = File('${binding.assembly.path}/model.json');
    final originalManifest = await manifest.readAsBytes();
    final record = jsonDecode(utf8.decode(originalManifest)) as Map;
    expect(record.containsKey('gmd_drafter'), isFalse);
    expect(record.containsKey('gmd_preparation'), isFalse);
    expect(binding.assemblyModel, record['model']);
    expect(binding.nativeModel, splashModelName(fixture.asset));
    expect(binding.nativeModel, startsWith('local/'));
    expect(
      SplashModelBinding.fromJson(binding.toJson()).assemblyModel,
      binding.assemblyModel,
    );
    expect((await _call(fixture))['language_only'], isTrue);
    expect((await _call(fixture))['draft'], isNull);
    fixture.io.startupFeatures = {
      'experimental_quantized_ffn': true,
      'ffn_cache_bytes': 0,
    };
    for (var index = 0; index < 2; index++) {
      final run = await engine.startWithConfiguration(
        fixture.asset.id,
        config,
        launchInstanceId: 'public',
      );
      expect(run.status, RuntimeInstanceStatus.ready);
      final arguments = fixture.io.launchArguments.last;
      expect(arguments, isNot(contains('--tokenizer')));
      expect(arguments, containsAllInOrder(['--model', binding.nativeModel]));
      expect(
        arguments,
        containsAllInOrder(['--experimental-quantized-ffn', 'on']),
      );
      expect(engine.actualQuantizedFfnFor('public'), (
        enabled: true,
        cacheBytes: 0,
      ));
      await engine.stop(run.id);
    }
    expect(await manifest.readAsBytes(), originalManifest);
    await manifest.writeAsString(
      jsonEncode({...record, 'model': '/wrong/source'}),
    );
    await expectLater(
      engine.startWithConfiguration(fixture.asset.id, config),
      throwsA(
        isA<SplashEngineException>().having(
          (e) => e.message,
          'identity',
          contains('身份已变化'),
        ),
      ),
    );
  });

  test(
    'public explicit DFlash keeps every selected shard and compact validation',
    () async {
      final fixture = await _fixture();
      addTearDown(fixture.close);
      final draft = await _draft(fixture, sharded: true);
      final directory = await _prepare(
        fixture,
        DrafterConfiguration(enabled: true, path: draft.path),
      );
      expect((await _call(fixture))['draft'], draft.path);
      final record = jsonDecode(
        await File('${directory.path}/model.json').readAsString(),
      ) as Map;
      expect(
        (record['files'] as Map).keys,
        containsAll([
          'draft/config.json',
          'draft/a.safetensors',
          'draft/b.safetensors',
        ]),
      );
      await expectLater(
        _prepare(
          fixture,
          DrafterConfiguration(enabled: true, path: draft.path),
          compact: true,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'compact validation',
            contains('ranking'),
          ),
        ),
      );
      expect(await File('${draft.path}/a.safetensors').exists(), isTrue);
    },
  );

  for (final family in ['Qwen3.5-4B', 'Kev-4B', 'D3-mini', 'Laya']) {
    test(
      'public $family NoDraft uses the explicit disabled selection',
      () async {
        final fixture = await _fixture(mode: {'family': family});
        addTearDown(fixture.close);
        final directory = await _prepare(
          fixture,
          const DrafterConfiguration(enabled: false),
        );
        final record = jsonDecode(
          await File('${directory.path}/model.json').readAsString(),
        ) as Map;
        expect(record['family'], family);
        expect((record['sources'] as Map)['draft'], isNull);
        expect((await _call(fixture))['draft'], isNull);
      },
    );
  }

  for (final refusal in [
    'implicit_draft',
    'extra_target',
    'outside',
    'failure',
  ]) {
    test(
      'public $refusal rejection never falls back to legacy preparation',
      () async {
        final fixture = await _fixture();
        addTearDown(fixture.close);
        final mode = <String, Object?>{};
        if (refusal == 'implicit_draft') {
          mode[refusal] = (await _draft(fixture)).path;
        } else {
          mode[refusal] = refusal == 'failure'
              ? 'native public model refusal'
              : true;
        }
        await File('${fixture.source.path}/public-mode.json')
            .writeAsString(jsonEncode(mode));
        await expectLater(
          _prepare(fixture, const DrafterConfiguration(enabled: false)),
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'public error preserved',
              contains(switch (refusal) {
                'implicit_draft' =>
                  'drafter differs from the explicit selection',
                'extra_target' => 'target differs from the selected model',
                'outside' => 'outside GMD ownership',
                _ => 'native public model refusal',
              }),
            ),
          ),
        );
        expect(
          await File('${fixture.source.path}/public-call.json').exists(),
          isTrue,
        );
      },
    );
  }

  test(
    'broken public importer is an error rather than a legacy downgrade',
    () async {
      final fixture = await _fixture();
      addTearDown(fixture.close);
      await File('${fixture.source.path}/install/local.py')
          .writeAsString('raise ImportError("broken public API dependency")');
      await expectLater(
        _prepare(fixture, const DrafterConfiguration(enabled: false)),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'import error',
            contains('broken public API dependency'),
          ),
        ),
      );
    },
  );
  test('held-model engines require the public local preparer', () async {
    final fixture = await _fixture();
    addTearDown(fixture.close);
    await File('${fixture.source.path}/install/local.py').delete();
    await expectLater(
      _prepare(fixture, const DrafterConfiguration(enabled: false)),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'missing API',
          contains('需要 install.local.prepare_local_model'),
        ),
      ),
    );
  });

  test('public MLX preparation passes one directory and preserves all selected shards', () async {
    final fixture = await _fixture();
    addTearDown(fixture.close);
    final directory = await Directory('${fixture.root.path}/mlx').create();
    final files = <LibraryFile>[];
    for (final name in ['a', 'b']) {
      final file = await File('${directory.path}/$name.safetensors')
          .writeAsString('external MLX fixture shard');
      files.add(LibraryFile(path: file.path, sizeBytes: await file.length()));
    }
    final asset = LibraryArtifact(
      id: 'mlx',
      files: files,
      format: 'Safetensors',
      kind: AssetKind.chat,
      integrity: AssetIntegrity.unknown,
      engineCapability: EngineCapability.awaitingVerification,
    );
    final prepared = await prepareSplashModel(
      io: NativeEngineProcessIO(),
      python: File(Platform.environment['GMD_TEST_PYTHON']!),
      engine: fixture.source,
      root: Directory('${fixture.root.path}/public-models'),
      artifact: asset,
      drafter: const DrafterConfiguration(enabled: false),
      recognition: fixture.installation.recognition,
    );
    expect((await _call(fixture))['target'], directory.path);
    final record = jsonDecode(
      await File('${prepared.path}/model.json').readAsString(),
    ) as Map;
    expect(record['target_format'], 'mlx-affine');
    expect(
      (record['files'] as Map).keys,
      containsAll(['target/a.safetensors', 'target/b.safetensors']),
    );
    final visual = await prepareSplashModel(
      io: NativeEngineProcessIO(),
      python: File(Platform.environment['GMD_TEST_PYTHON']!),
      engine: fixture.source,
      root: Directory('${fixture.root.path}/public-models'),
      artifact: asset,
      configuration: EngineLaunchConfiguration(
        family: EngineFamily.splash,
        splashVision: (enabled: true, projector: null),
      ),
      recognition: fixture.installation.recognition,
    );
    expect((await _call(fixture))['language_only'], isFalse);
    final visualRecord = jsonDecode(
      await File('${visual.path}/model.json').readAsString(),
    ) as Map;
    expect(visualRecord['vision_format'], 'safetensors');
    expect(
      (visualRecord['files'] as Map).keys,
      containsAll(['target/a.safetensors', 'vision/b.safetensors']),
    );
  });
}

Future<SplashRuntimeFixture> _fixture({
  Map<String, Object?> mode = const {},
  bool ordinaryChat = true,
}) async {
  final f = await SplashRuntimeFixture.create(
    helpOutput: splash14Help,
    ordinaryChat: ordinaryChat,
  );
  await File('${f.source.path}/install/__init__.py').writeAsString('');
  await File('${f.source.path}/install/gguf.py')
      .writeAsString('raise RuntimeError("LEGACY FALLBACK")');
  await File('${f.source.path}/install/local.py')
      .writeAsString(_publicInstaller);
  await File('${f.source.path}/public-mode.json')
      .writeAsString(jsonEncode(mode));
  return f;
}

Future<Map<String, dynamic>> _call(SplashRuntimeFixture f) async =>
    jsonDecode(await File('${f.source.path}/public-call.json').readAsString())
        as Map<String, dynamic>;

Future<Directory> _prepare(
  SplashRuntimeFixture f,
  DrafterConfiguration drafter, {
  bool compact = false,
}) => prepareSplashModel(
  io: NativeEngineProcessIO(),
  python: File(Platform.environment['GMD_TEST_PYTHON']!),
  engine: f.source,
  root: Directory('${f.root.path}/public-models'),
  artifact: f.asset,
  drafter: drafter,
  configuration: EngineLaunchConfiguration(
    family: EngineFamily.splash,
    drafter: drafter,
    formValues: {if (compact) '--compact-draft-head': 'on'},
  ),
  recognition: f.installation.recognition,
);

Future<Directory> _draft(SplashRuntimeFixture f, {bool sharded = false}) async {
  final dir = await Directory('${f.root.path}/selected-draft').create();
  await File('${dir.path}/config.json')
      .writeAsString('{"architectures":["DFlashDraftModel"]}');
  if (sharded) {
    await File(
      '${dir.path}/model.safetensors.index.json',
    ).writeAsString('{"weight_map":{"a":"a.safetensors","b":"b.safetensors"}}');
  }
  for (final name in sharded ? ['a', 'b'] : ['model']) {
    final header = utf8.encode(
      jsonEncode({
        name: {
          'dtype': 'BF16',
          'shape': [1],
          'data_offsets': [0, 2],
        },
      }),
    );
    await File('${dir.path}/$name.safetensors').writeAsBytes([
      ...(ByteData(
        8,
      )..setUint64(0, header.length, Endian.little)).buffer.asUint8List(),
      ...header,
      0,
      0,
    ]);
  }
  return dir;
}

class _PublicProcessIO implements SplashProcessIO {
  _PublicProcessIO(this.simulated);
  final SplashTestProcessIO simulated;
  @override
  Future<EngineCommandResult> run(
    String executable,
    List<String> arguments, {
    required Duration timeout,
  }) async {
    if (arguments.any(
      (s) => s.contains('# Ghost Model Deck Splash preparation'),
    )) {
      simulated.calls.add(arguments);
      return NativeEngineProcessIO().run(
        Platform.environment['GMD_TEST_PYTHON']!,
        arguments,
        timeout: timeout,
      );
    }
    return simulated.run(executable, arguments, timeout: timeout);
  }

  @override
  Future<EngineChild> start(String executable, List<String> arguments) =>
      simulated.start(executable, arguments);
  @override
  Future<bool> groupAlive(int ownedParentPid) =>
      simulated.groupAlive(ownedParentPid);
  @override
  Future<void> signalOwnedGroup(int ownedParentPid, ProcessSignal signal) =>
      simulated.signalOwnedGroup(ownedParentPid, signal);
}
