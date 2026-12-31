import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/omni_encoders.dart';

void main() {
  test('Omni encoders retry, verify and update independently', () async {
    final dir = Directory(
      await (await Directory.systemTemp.createTemp('gmd-enc-'))
          .resolveSymbolicLinks(),
    );
    addTearDown(() => dir.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final url = Uri.parse('http://127.0.0.1:${server.port}');
    final bytes = {
      for (final kind in OmniEncoder.values)
        kind: utf8.encode('GGUF-${kind.name}'),
    };
    var failAudio = true;
    var failVision = false;
    final requests = <String>[];
    server.listen((req) async {
      final r = req.response;
      final path = req.uri.path;
      if (path.startsWith('/api/')) {
        r.headers.contentType = ContentType.json;
        r.write(
          jsonEncode({
            'id': OmniEncoderDownload.repository,
            'sha': 'a' * 40,
            'siblings': [
              for (final e in bytes.entries)
                {
                  'rfilename': e.key.path,
                  'size': e.value.length,
                  'lfs': {'sha256': sha256.convert(e.value).toString()},
                },
            ],
          }),
        );
      } else {
        requests.add(path);
        final k = OmniEncoder.values.singleWhere((k) => path.endsWith(k.path));
        if ((failAudio && k == OmniEncoder.audio) ||
            (failVision && k == OmniEncoder.vision)) {
          r.statusCode = 503;
        } else {
          r.contentLength = bytes[k]!.length;
          r.add(bytes[k]!);
        }
      }
      await r.close();
    });
    OmniEncoderDownload open(OmniEncoder kind) {
      final d = OmniEncoderDownload(dir, kind, () {}, endpoint: url);
      addTearDown(d.close);
      return d;
    }

    final v = open(OmniEncoder.vision), a = open(OmniEncoder.audio);
    await Future.wait([v.ensureInstalled(), a.ensureInstalled()]);
    expect(a.error, isNotNull);
    expect(v.error, isNull);
    final first = (await v.verified())!;
    failAudio = false;
    await a.run();
    expect(a.error, isNull);
    expect(await a.verified(), isNotNull);
    expect(
      requests.where((p) => p.endsWith(OmniEncoder.vision.path)),
      hasLength(1),
    );
    final audioHash = a.installed;
    bytes[OmniEncoder.vision] = utf8.encode('GGUF-new');
    await v.run(checkOnly: true);
    expect(v.updateAvailable, true);
    expect((await v.verified())!.path, first.path);
    failVision = true;
    await v.run();
    expect(v.error, isNotNull);
    expect((await v.verified())!.path, first.path);
    failVision = false;
    await v.run();
    expect((await v.verified())!.path, isNot(first.path));
    expect(await first.exists(), true);
    expect(a.installed, audioHash);
    final reopened = open(OmniEncoder.audio);
    final file = await reopened.verified();
    expect(file, isNotNull);
    await file!.writeAsString('damaged');
    expect(await reopened.verified(), isNull);
    await reopened.run();
    expect(reopened.error, isNull);
    expect(await reopened.verified(), isNotNull);
  });
}
