import 'package:flutter_test/flutter_test.dart';
import 'package:pure_music/page/now_playing_page/component/audio_reactive_flow.dart';

const _dt = 1 / 23;

void main() {
  test('kick dominance controls reference rejection in expected range', () {
    expect(audioReactiveFlowBeatDominance(0.2, 0.8), 0);
    expect(audioReactiveFlowBeatDominance(0.8, 0.4), greaterThan(0.75));
    expect(
      audioReactiveFlowBeatRejection(audioReactiveFlowBeatDominance(0.8, 0.4)),
      closeTo(0.7 - 0.35 * audioReactiveFlowBeatDominance(0.8, 0.4), 1e-9),
    );
    expect(audioReactiveFlowBeatRejection(0), closeTo(0.7, 1e-9));
    expect(audioReactiveFlowBeatRejection(1), closeTo(0.35, 1e-9));
  });

  test('mid-heavy vocal rise does not fire a beat', () {
    final engine = AudioReactiveFlowEngine();
    var peak = 0.0;
    for (var frame = 0; frame < 23 * 4; frame++) {
      final hit = frame % 12;
      final vocal = hit < 2;
      engine.update(
        vocal
            ? const AudioReactiveFlowResponse(0.30, 0.85, 0.50)
            : const AudioReactiveFlowResponse(0.18, 0.10, 0.05),
        dtSeconds: _dt,
      );
      if (engine.beatPulse > peak) peak = engine.beatPulse;
    }
    expect(peak, lessThan(0.001));
  });

  test('isolated moderate rise is rejected by 3-point median', () {
    final engine = AudioReactiveFlowEngine();
    var peak = 0.0;
    for (var frame = 0; frame < 23 * 2; frame++) {
      final hit = frame == 20;
      engine.update(
        hit
            ? const AudioReactiveFlowResponse(0.60, 0.45, 0.20)
            : const AudioReactiveFlowResponse(0.10, 0.05, 0.02),
        dtSeconds: _dt,
      );
      if (engine.beatPulse > peak) peak = engine.beatPulse;
    }
    expect(peak, lessThan(0.001));
  });

  test('two-frame rising attack is confirmed by 3-point median', () {
    final engine = AudioReactiveFlowEngine();
    var peak = 0.0;
    for (var frame = 0; frame < 23 * 2; frame++) {
      final AudioReactiveFlowResponse input;
      if (frame == 20) {
        input = const AudioReactiveFlowResponse(0.55, 0.45, 0.22);
      } else if (frame == 21) {
        input = const AudioReactiveFlowResponse(0.78, 0.55, 0.25);
      } else {
        input = const AudioReactiveFlowResponse(0.10, 0.08, 0.04);
      }
      engine.update(input, dtSeconds: _dt);
      if (engine.beatPulse > peak) peak = engine.beatPulse;
    }
    expect(peak, greaterThan(0.1));
  });
}
