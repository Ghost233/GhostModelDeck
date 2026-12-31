import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_model_deck/engines/omni_frame_tracker.dart';
import 'package:ghost_model_deck/engines/omni_engine_models.dart';

void main() {
  group('OmniFrameTracker', () {
    test('同一帧的分片、完成事件、日志和 CSV 只计一次', () {
      final tracker = OmniFrameTracker();
      const done = {
        'type': 'response.done',
        'response_id': 's_resp_1',
        'metrics': {
          'wall_clock_ms': 390.5,
          'prefill_ms': 0.01,
          'generate_ms': 388.0,
          'kv_cache_length': 270,
          'vision_tokens': 64,
        },
      };
      tracker.event({...done, 'type': 'response.output.delta', 'kind': 'text'});
      expect(tracker.frames, isEmpty);
      tracker.event(done);
      tracker.event(done);
      expect(tracker.frames.single.wallMs, 390.5);
      for (final line in [
        '[prof2] fused_ntok=77 has_vision=1 thumb=64 audio=10 n_batch=2048',
        '[prof] encoder index=1 VPM=68.8ms APM=24.2ms wall=68.8ms',
        '[prof] llm prefill (fused) n_past=186->263 pos=+77 tokens=77 ms=203.0',
        'Duplex LS: p_speak=1.0000 decision=3 threshold=0.500',
        '[prof] llm decode n_past=263->270 tokens=7 ms=168.8 listen=0',
        '[prof] llm decode n_past=263->270 tokens=7 ms=168.8 listen=0',
      ]) {
        tracker.log(line);
      }
      tracker.add(
        OmniFrameMetric.tryParseCsvLine('1,speak,0,388,390.5,270,0,0')!,
      );
      tracker.close();
      final frame = tracker.frames.single;
      expect(frame.profile?.audioTokens, 10);
      expect(frame.profile?.imageTokens, 64);
      expect(frame.profile?.vision, 68.8);
      expect(frame.profile?.audio, 24.2);
      expect(frame.prefillMs, 203);
      expect(frame.generateMs, 168.8);
      expect(frame.wallMs, 390.5);
      expect(frame.nPast, 270);
      expect(tracker.inputTokens, 77);
      expect(tracker.outputTokens, 7);
      expect(tracker.session?.lsThreshold, 0.5);
      expect(tracker.session?.pSpeak, 1);
      expect(tracker.ended, true);
    });
    test('仅监听也完成一帧，保留最近64帧', () {
      final tracker = OmniFrameTracker();
      for (var i = 1; i <= 70; i++) {
        tracker.event({
          'type': 'response.output.delta',
          'kind': 'listen',
          'response_id': 's_resp_$i',
          'metrics': {'wall_clock_ms': 100, 'kv_cache_length': i},
        });
      }
      expect(tracker.frames.length, 64);
      expect(tracker.frames.first.frame, 7);
      expect(tracker.frames.last.kind, OmniFrameKind.listen);
      expect(tracker.frames.last.nPast, 70);
    });
  });
}
