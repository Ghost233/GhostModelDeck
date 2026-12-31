import 'dart:collection';

import 'omni_engine_models.dart';

/// One session. Engine logs, completed WS units and CSV rows share 1-based indices.
class OmniFrameTracker {
  final _rows = SplayTreeMap<int, OmniFrameMetric>();
  List<OmniFrameMetric> get frames => _rows.values.toList(growable: false);
  OmniSessionObservation? session;
  String? directory;
  bool ended = false;
  int inputTokens = 0, outputTokens = 0;
  int _lastLog = 0, _lastResponse = 0;
  int? _index, _input, _audioTokens, _imageTokens;
  double? _vision, _audio, _prefill, _probability;
  static final _encoder = RegExp(
    r'\[prof\] encoder index=(\d+) VPM=([\d.]+)ms APM=([\d.]+)ms',
  );
  static final _media = RegExp(
    r'\[prof2\] fused_ntok=\d+ has_vision=\d+ thumb=(\d+) audio=(\d+)',
  );
  static final _prefillLine = RegExp(
    r'\[prof\] llm prefill .*?tokens=(\d+) ms=([\d.]+)',
  );
  static final _decode = RegExp(
    r'\[prof\] llm decode n_past=\d+->(\d+) tokens=(\d+) ms=([\d.]+) listen=([01])',
  );
  static final _ls = RegExp(
    r'Duplex LS: p_speak=([\d.]+) decision=\d+ threshold=([\d.]+)',
  );
  static final _response = RegExp(r'_resp_(\d+)$');

  void close() {
    ended = true;
    session = session?.copyWith(relayConnected: false);
  }

  void add(OmniFrameMetric f, {bool fallback = false}) {
    final old = _rows[f.frame];
    if (old == f) return;
    final primary = fallback && old != null ? old : f;
    final secondary = fallback ? f : old;
    final profile = primary.profile ?? secondary?.profile;
    _rows[f.frame] = OmniFrameMetric(
      frame: f.frame,
      kind: primary.kind,
      rawKind: primary.rawKind,
      prefillMs: profile?.prefill ?? primary.prefillMs ?? secondary?.prefillMs,
      generateMs:
          profile?.decode ?? primary.generateMs ?? secondary?.generateMs,
      wallMs: primary.wallMs ?? secondary?.wallMs,
      nPast: primary.nPast ?? secondary?.nPast,
      ttsTokens: primary.ttsTokens ?? secondary?.ttsTokens,
      queueMs: primary.queueMs ?? secondary?.queueMs,
      profile: profile,
    );
    if (_rows.length > 64) _rows.remove(_rows.firstKey());
  }

  void event(Map<String, Object?> event) {
    if (event['type'] == 'session.closed') {
      close();
      return;
    }
    session = OmniSessionObservation.applyRelayEvent(session, event) ?? session;
    final m = event['metrics'];
    final listen =
        event['type'] == 'response.output.delta' && event['kind'] == 'listen';
    if (m is! Map ||
        (!listen && event['type'] != 'response.done') ||
        session?.fcDuplex == true ||
        session?.mode == 'turn_based') {
      return;
    }
    final id = event['response_id'];
    final seq = id is String ? _response.firstMatch(id)?.group(1) : null;
    final n = seq == null ? _lastResponse + 1 : int.tryParse(seq);
    if (n == null || n <= _lastResponse) return;
    _lastResponse = n;
    double? time(String key) {
      final v = m[key];
      return v is num && v.isFinite && v >= 0 ? v.toDouble() : null;
    }

    final kind = listen ? OmniFrameKind.listen : OmniFrameKind.speak;
    add(
      OmniFrameMetric(
        frame: n,
        kind: kind,
        rawKind: kind.name,
        prefillMs: time('prefill_ms'),
        generateMs: time('generate_ms'),
        wallMs: time('wall_clock_ms'),
        nPast: time('kv_cache_length')?.toInt(),
        ttsTokens: time('n_tts_tokens')?.toInt(),
      ),
    );
  }

  void log(String line) {
    session = OmniSessionObservation.applyLogLine(session, line) ?? session;
    if (line.contains('WS /backend: session ') &&
        line.endsWith(' disconnected')) {
      close();
      return;
    }
    if (session?.fc == true || session?.mode == 'turn_based') return;
    if (_media.firstMatch(line) case final m?) {
      _imageTokens = int.tryParse(m[1]!);
      _audioTokens = int.tryParse(m[2]!);
    }
    if (_encoder.firstMatch(line) case final m?) {
      _index = int.tryParse(m[1]!);
      _vision = double.tryParse(m[2]!);
      _audio = double.tryParse(m[3]!);
      _input = null;
      _prefill = null;
      _probability = null;
    }
    if (_prefillLine.firstMatch(line) case final m?) {
      _input = int.tryParse(m[1]!);
      _prefill = double.tryParse(m[2]!);
    }
    if (_ls.firstMatch(line) case final m?) {
      _probability = double.tryParse(m[1]!);
      session = (session ?? const OmniSessionObservation()).copyWith(
        pSpeak: _probability,
        lsThreshold: double.tryParse(m[2]!),
      );
    }
    final d = _decode.firstMatch(line);
    final n = _index, input = _input, pre = _prefill;
    if (d == null ||
        n == null ||
        n <= _lastLog ||
        input == null ||
        pre == null) {
      return;
    }
    final output = int.tryParse(d[2]!), ms = double.tryParse(d[3]!);
    if (output == null || ms == null) return;
    _lastLog = n;
    inputTokens += input;
    outputTokens += output;
    final kind = d[4] == '1' ? OmniFrameKind.listen : OmniFrameKind.speak;
    add(
      OmniFrameMetric(
        frame: n,
        kind: kind,
        rawKind: kind.name,
        nPast: int.tryParse(d[1]!),
        prefillMs: pre,
        generateMs: ms,
        profile: (
          input: input,
          output: output,
          prefill: pre,
          decode: ms,
          vision: _vision,
          audio: _audio,
          audioTokens: _audioTokens,
          imageTokens: _imageTokens,
          probability: _probability,
        ),
      ),
      fallback: true,
    );
    _audioTokens = null;
    _imageTokens = null;
  }
}
