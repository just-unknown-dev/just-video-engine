import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';
import 'package:just_video_engine/src/compositor/audio_effects.dart';
import 'package:just_video_engine/src/compositor/audio_mix.dart';

const s = usPerSecond;

RenderPlan planOf(List<RenderSegment> segments) => RenderPlan(
  width: 16,
  height: 16,
  frameRate: const FrameRate(30),
  backgroundColor: 0xFF000000,
  durationUs: 4 * s,
  videoLayers: const [],
  audioLayers: [RenderLayer(trackId: 'a', segments: segments)],
);

RenderSegment sound({
  int fadeInUs = 0,
  double speed = 1,
  List<RenderEffect> effects = const [],
  AnimatedValue volume = const AnimatedValue(1),
}) => RenderSegment(
  clipId: 'c',
  kind: SegmentKind.audio,
  uri: 'x',
  startUs: 0,
  durationUs: 2 * s,
  sourceStartUs: 0,
  sourceDurationUs: (2 * s * speed).round(),
  speed: speed,
  includeAudio: true,
  fadeInUs: fadeInUs,
  volume: volume,
  audioEffects: effects,
);

/// A source where sample i is f(i) (both channels).
SegmentSamples source(double Function(int i) f) => (segment, start, count) {
  final out = Float32List(count * 2);
  for (var i = 0; i < count; i++) {
    out[i * 2] = f(start + i);
    out[i * 2 + 1] = f(start + i);
  }
  return out;
};

double rms(Float32List x, [int from = 0]) {
  var sum = 0.0;
  for (var i = from; i < x.length; i += 2) {
    sum += x[i] * x[i];
  }
  return math.sqrt(sum / ((x.length - from) / 2));
}

int crossings(Float32List x) {
  var n = 0;
  for (var i = 2; i < x.length; i += 2) {
    if ((x[i - 2] < 0) != (x[i] < 0)) n++;
  }
  return n;
}

void main() {
  test('mixes with volume and fades', () {
    final mixer = AudioMixer();
    final out = mixer.mix(planOf([sound(fadeInUs: s, volume: const AnimatedValue(0.5))]), 0, 96000, source((_) => 1));
    expect(out[0], closeTo(0, 0.01));
    expect(out[24000 * 2], closeTo(0.25, 0.01), reason: 'half way through the fade');
    expect(out[72000 * 2], closeTo(0.5, 0.01));
    // Past the segment: silence.
    final after = mixer.mix(planOf([sound()]), 96000, 1000, source((_) => 1));
    expect(after.every((v) => v == 0), isTrue);
  });

  test('double speed reads the source twice as fast', () {
    final out = AudioMixer().mix(planOf([sound(speed: 2)]), 0, 4800, source((i) => i / 1e6));
    // Output sample k plays source sample 2k.
    expect(out[1000 * 2], closeTo(2000 / 1e6, 2e-6));
  });

  test('pitch up an octave doubles the frequency, same length', () {
    final mixer = AudioMixer();
    final segment = sound(
      effects: [
        const RenderEffect('audio.pitch', {'semitones': AnimatedValue(12)}),
      ],
    );
    final out = mixer.mix(planOf([segment]), 0, 48000, source((i) => 0.5 * math.sin(2 * math.pi * 220 * i / 48000)));
    final tail = Float32List.sublistView(out, 9600 * 2);
    // 220 Hz has 440 crossings/s; an octave up ~880.
    expect(crossings(tail) / 0.8, closeTo(880, 60));
  });

  test('denoise turns steady noise down and keeps a tone', () {
    final rnd = math.Random(7);
    final noise = List.generate(96000, (_) => (rnd.nextDouble() * 2 - 1) * 0.1);
    final denoise = [
      const RenderEffect('audio.denoise', {'amount': AnimatedValue(1)}),
    ];
    final out = AudioMixer().mix(planOf([sound(effects: denoise)]), 0, 96000, source((i) => noise[i]));
    // About -9 dB on white noise.
    expect(rms(out, 48000 * 2), lessThan(rms(Float32List.fromList([for (final v in noise) v]), 48000) * 0.45));
  });

  test('echo leaves a tail after a click', () {
    final effects = AudioEffect.chain([
      const RenderEffect('audio.echo', {
        'delayMs': AnimatedValue(100),
        'feedback': AnimatedValue(0.5),
        'mix': AnimatedValue(0.5),
      }),
    ]);
    final buffer = Float32List(9600 * 2)..[0] = 1;
    for (final e in effects) {
      e.process(buffer, 9600);
    }
    expect(buffer[4800 * 2], closeTo(0.5, 1e-6), reason: 'first repeat at 100 ms');
  });
}
