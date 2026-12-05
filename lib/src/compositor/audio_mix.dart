import 'dart:math' as math;
import 'dart:typed_data';

import 'package:just_video_core/just_video_core.dart';

import 'audio_effects.dart';
import 'compositor.dart' show sourceTimeOf;
import 'pose.dart' show segmentGain;

/// Reads [count] interleaved stereo frames at [AudioMixer.sampleRate] from
/// sample [start] of [segment]'s source file.
typedef SegmentSamples = Float32List Function(RenderSegment segment, int start, int count);

/// Mixes a plan's sound in software: every audible segment of every layer,
/// following speed changes and ramps (by resampling, so pitch follows speed),
/// through the clip's audio effects, with volume keyframes, fades and
/// transition crossfades. Used by the desktop and web engines.
///
/// Effects keep state between calls, so mix consecutive ranges with one
/// mixer; a jump restarts them.
class AudioMixer {
  static const sampleRate = 48000;
  static const _block = 256;

  final Map<String, _SegmentState> _states = {};

  /// All segments of [plan] that make sound.
  static List<RenderSegment> audibleSegments(RenderPlan plan) => [
    for (final layer in [...plan.videoLayers, ...plan.audioLayers])
      for (final s in layer.segments)
        if (s.includeAudio && s.kind != SegmentKind.image && s.kind != SegmentKind.solid) s,
  ];

  /// [count] interleaved stereo frames of the mix from timeline sample [start].
  Float32List mix(RenderPlan plan, int start, int count, SegmentSamples read, {List<RenderSegment>? segments}) {
    final out = Float32List(count * 2);
    final end = start + count;
    final live = <String>{};
    for (final s in segments ?? audibleSegments(plan)) {
      final segStart = _toSample(s.startUs);
      final segEnd = _toSample(s.endUs);
      final from = math.max(start, segStart);
      final to = math.min(end, segEnd);
      if (to <= from) continue;
      final key = '${s.clipId}|${s.startUs}';
      live.add(key);
      var state = _states[key];
      if (state == null || state.next != from) {
        state = _states[key] = _SegmentState(AudioEffect.chain(s.audioEffects, sampleRate: sampleRate));
      }
      _add(s, segStart, from, to, start, out, read, state);
      state.next = to;
    }
    _states.removeWhere((k, _) => !live.contains(k));
    for (var i = 0; i < out.length; i++) {
      final v = out[i];
      if (v > 1) {
        out[i] = 1;
      } else if (v < -1) {
        out[i] = -1;
      }
    }
    return out;
  }

  static int _toSample(int us) => (us * sampleRate / 1000000).round();
  static int _toUs(int sample) => (sample * 1000000 / sampleRate).round();

  static void _add(
    RenderSegment s,
    int segStart,
    int from,
    int to,
    int outStart,
    Float32List out,
    SegmentSamples read,
    _SegmentState state,
  ) {
    final constant = s.speedRamp == null && (s.speed - 1).abs() < 1e-6;
    final buffer = Float32List(_block * 2);
    for (var b = from; b < to; b += _block) {
      final n = math.min(_block, to - b);
      final localA = _toUs(b - segStart);
      final localB = _toUs(b + n - segStart);
      if (constant) {
        buffer.setRange(0, n * 2, read(s, _toSample(s.sourceStartUs) + (b - segStart), n));
      } else {
        // Varying speed: the source span of this block, resampled linearly.
        final srcA = sourceTimeOf(s, localA) * sampleRate / 1000000;
        final srcB = sourceTimeOf(s, localB) * sampleRate / 1000000;
        final first = srcA.floor();
        final span = math.max(1, (srcB.ceil() - first) + 2);
        final src = read(s, first, span);
        for (var i = 0; i < n; i++) {
          final pos = srcA + (srcB - srcA) * i / n - first;
          final k = pos.floor().clamp(0, span - 2);
          final f = (pos - k).clamp(0.0, 1.0);
          buffer[i * 2] = src[k * 2] + (src[k * 2 + 2] - src[k * 2]) * f;
          buffer[i * 2 + 1] = src[k * 2 + 1] + (src[k * 2 + 3] - src[k * 2 + 1]) * f;
        }
      }
      // Effects run even through silence so their tails and state carry on.
      for (final e in state.effects) {
        e.process(buffer, n);
      }
      final gainA = segmentGain(s, localA);
      final gainB = segmentGain(s, localB);
      if (gainA <= 0 && gainB <= 0) continue;
      final o = (b - outStart) * 2;
      for (var i = 0; i < n; i++) {
        final g = gainA + (gainB - gainA) * i / n;
        out[o + i * 2] += buffer[i * 2] * g;
        out[o + i * 2 + 1] += buffer[i * 2 + 1] * g;
      }
    }
  }
}

class _SegmentState {
  _SegmentState(this.effects);

  final List<AudioEffect> effects;

  /// Timeline sample the next contiguous read starts at.
  int next = -1;
}
