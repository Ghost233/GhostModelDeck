import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/omni_engine_models.dart';
import 'package:ghost_model_deck/engines/omni_relay.dart';

void main() {
  test('客户端显式配置优先，全双工默认值通过原生协议传递', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final relay = OmniRelay(
      upstream: Uri.parse('ws://127.0.0.1:${server.port}/backend'),
      options: const OmniLaunchOptions(
        lsDecisionMode: 'binary',
        speakThreshold: 0.4,
      ),
      onEvent: (_) {},
    );
    final url = await relay.start();
    addTearDown(relay.close);
    final incoming = server.first.then((r) => WebSocketTransformer.upgrade(r));
    final client = await WebSocket.connect(url.toString());
    addTearDown(() => client.close());
    final engine = await incoming;
    addTearDown(() => engine.close());
    client.add(
      jsonEncode({
        'type': 'session.init',
        'payload': {
          'config': {'speak_threshold': 0.65, 'max_slice_nums': 3},
        },
      }),
    );
    final first = jsonDecode(await engine.first as String);
    expect(first['payload']['mode'], 'full_duplex');
    expect(
      first['payload']['config'],
      containsPair('ls_decision_mode', 'binary'),
    );
    expect(first['payload']['config']['speak_threshold'], 0.65);
    expect(first['payload']['config']['max_slice_nums'], 3);
    await expectLater(
      WebSocket.connect(url.toString()),
      throwsA(isA<WebSocketException>()),
    );
  });
  test('Omni 会话双向流、启动默认值和事件隔离', () async {
    final backend = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => backend.close(force: true));
    final events = <Map<String, Object?>>[];
    final relay = OmniRelay(
      upstream: Uri.parse('http://127.0.0.1:${backend.port}'),
      options: const OmniLaunchOptions(useTts: false),
      onEvent: events.add,
    );
    final url = await relay.start();
    addTearDown(relay.close);
    final incoming = backend.first.then((request) {
      expect(request.uri.path, '/backend');
      return WebSocketTransformer.upgrade(request);
    });
    final client = await WebSocket.connect(url.toString());
    final engine = await incoming;
    addTearDown(() => client.close());
    addTearDown(() => engine.close());
    final sent = StreamIterator(engine);
    final received = StreamIterator(client);
    client.add(
      jsonEncode({
        'type': 'session.init',
        'payload': {'mode': 'turn_based', 'instructions': 'private'},
      }),
    );
    expect(await sent.moveNext(), isTrue);
    expect(jsonDecode(sent.current as String)['payload'], {
      'mode': 'turn_based',
      'instructions': 'private',
      'use_tts': false,
      'fc_duplex': false,
    });
    const frame = '{"type":"input.append","input":{"audio_base64":"private"}}';
    const delta =
        '{"type":"response.output.delta","kind":"text","text":"private","metrics":{"p_speak":0.8,"vision_tokens":64}}';
    engine.add(delta);
    client.add(frame);
    expect(await sent.moveNext(), isTrue);
    expect(sent.current, frame);
    expect(await received.moveNext(), isTrue);
    expect(received.current, delta);
    expect(events.first['payload'], {
      'mode': 'turn_based',
      'use_tts': false,
      'fc_duplex': false,
    });
    expect(events.last['metrics'], {'p_speak': 0.8, 'vision_tokens': 64});
    expect(jsonEncode(events), isNot(contains('private')));
    final clientDone = received.moveNext();
    final engineDone = sent.moveNext();
    await relay.close();
    expect(await clientDone, isFalse);
    expect(await engineDone, isFalse);
    expect(events.last['type'], 'session.closed');
  });
}
