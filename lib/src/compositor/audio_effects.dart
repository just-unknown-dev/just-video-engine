import 'dart:math' as math;
import 'dart:typed_data';

import 'package:just_video_core/just_video_core.dart';

/// Clip audio effects on interleaved stereo float samples, for the software
/// mixer (desktop, web). Ports of the Android engine's `AudioEffects` and
/// `Denoise`; pitch uses a two-tap delay-line shifter instead of Sonic.
abstract class AudioEffect {
  /// Processes [frames] stereo frames of [samples] in place.
  void process(Float32List samples, int frames);

  /// The chain for [effects] (at 48 kHz stereo), with the parameters at the
  /// segment's start (audio effect parameters are not keyframed).
  static List<AudioEffect> chain(List<RenderEffect> effects, {int sampleRate = 48000}) {
    double p(RenderEffect e, String key, double fallback) => e.params[key]?.at(0) ?? fallback;
    return [
      for (final e in effects)
        ?switch (e.type) {
          'audio.pitch' =>
            p(e, 'semitones', 0) == 0
                ? null
                : _PitchShift(math.pow(2, p(e, 'semitones', 0) / 12).toDouble(), sampleRate),
          'audio.bass' => _Filtered.shelf(true, sampleRate, 200, p(e, 'gainDb', 4)),
          'audio.treble' => _Filtered.shelf(false, sampleRate, 4000, p(e, 'gainDb', 4)),
          'audio.reverb' => _Reverb(p(e, 'mix', 0.3), p(e, 'room', 0.6), sampleRate),
          'audio.echo' => _Echo(p(e, 'delayMs', 250), p(e, 'feedback', 0.35), p(e, 'mix', 0.35), sampleRate),
          'audio.robot' => _Robot(sampleRate),
          'audio.telephone' => _Filtered.telephone(sampleRate),
          'audio.denoise' => p(e, 'amount', 0.7) > 0 ? _Denoise(p(e, 'amount', 0.7)) : null,
          _ => null,
        },
    ];
  }
}

/// RBJ biquad.
class _Biquad {
  _Biquad(this.b0, this.b1, this.b2, this.a1, this.a2);

  factory _Biquad._norm(double b0, double b1, double b2, double a0, double a1, double a2) =>
      _Biquad(b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0);

  factory _Biquad.shelf(bool low, int rate, double freq, double gainDb) {
    final a = math.pow(10, gainDb / 40).toDouble();
    final w = 2 * math.pi * freq / rate;
    final cw = math.cos(w);
    final alpha = math.sin(w) / 2 * math.sqrt(2);
    final s = 2 * math.sqrt(a) * alpha;
    return low
        ? _Biquad._norm(
            a * ((a + 1) - (a - 1) * cw + s),
            2 * a * ((a - 1) - (a + 1) * cw),
            a * ((a + 1) - (a - 1) * cw - s),
            (a + 1) + (a - 1) * cw + s,
            -2 * ((a - 1) + (a + 1) * cw),
            (a + 1) + (a - 1) * cw - s,
          )
        : _Biquad._norm(
            a * ((a + 1) + (a - 1) * cw + s),
            -2 * a * ((a - 1) + (a + 1) * cw),
            a * ((a + 1) + (a - 1) * cw - s),
            (a + 1) - (a - 1) * cw + s,
            2 * ((a - 1) - (a + 1) * cw),
            (a + 1) - (a - 1) * cw - s,
          );
  }

  factory _Biquad.pass(bool high, int rate, double freq, [double q = 0.707]) {
    final w = 2 * math.pi * freq / rate;
    final cw = math.cos(w);
    final alpha = math.sin(w) / (2 * q);
    return high
        ? _Biquad._norm((1 + cw) / 2, -(1 + cw), (1 + cw) / 2, 1 + alpha, -2 * cw, 1 - alpha)
        : _Biquad._norm((1 - cw) / 2, 1 - cw, (1 - cw) / 2, 1 + alpha, -2 * cw, 1 - alpha);
  }

  final double b0, b1, b2, a1, a2;
  double _x1 = 0, _x2 = 0, _y1 = 0, _y2 = 0;

  double step(double x) {
    final y = b0 * x + b1 * _x1 + b2 * _x2 - a1 * _y1 - a2 * _y2;
    _x2 = _x1;
    _x1 = x;
    _y2 = _y1;
    _y1 = y;
    return y;
  }
}

/// Per-channel filter chains (shelf EQ, telephone band-pass).
class _Filtered extends AudioEffect {
  _Filtered(this._chains, this._gain);

  factory _Filtered.shelf(bool low, int rate, double freq, double gainDb) => _Filtered([
    for (var c = 0; c < 2; c++) [_Biquad.shelf(low, rate, freq, gainDb)],
  ], 1);

  factory _Filtered.telephone(int rate) => _Filtered([
    for (var c = 0; c < 2; c++) [_Biquad.pass(true, rate, 300), _Biquad.pass(false, rate, 3400)],
  ], 1.6);

  final List<List<_Biquad>> _chains;
  final double _gain;

  @override
  void process(Float32List samples, int frames) {
    for (var f = 0; f < frames; f++) {
      for (var c = 0; c < 2; c++) {
        var v = samples[f * 2 + c].toDouble();
        for (final b in _chains[c]) {
          v = b.step(v);
        }
        samples[f * 2 + c] = v * _gain;
      }
    }
  }
}

/// Ring modulation at a low carrier: the classic metallic voice.
class _Robot extends AudioEffect {
  _Robot(this._rate);

  final int _rate;
  double _phase = 0;

  @override
  void process(Float32List samples, int frames) {
    final step = 2 * math.pi * 60 / _rate;
    for (var f = 0; f < frames; f++) {
      final m = math.sin(_phase) * 1.4;
      _phase += step;
      samples[f * 2] *= m;
      samples[f * 2 + 1] *= m;
    }
    if (_phase > 2 * math.pi) _phase %= 2 * math.pi;
  }
}

class _Echo extends AudioEffect {
  _Echo(double delayMs, this._feedback, this._mix, int rate)
    : _line = Float32List(math.max(1, (delayMs / 1000 * rate).round()) * 2);

  final double _feedback;
  final double _mix;
  final Float32List _line;
  int _pos = 0;

  @override
  void process(Float32List samples, int frames) {
    for (var i = 0; i < frames * 2; i++) {
      final delayed = _line[_pos];
      final dry = samples[i];
      _line[_pos] = dry + delayed * _feedback;
      samples[i] = dry + delayed * _mix;
      _pos = (_pos + 1) % _line.length;
    }
  }
}

/// Schroeder reverb: four parallel combs into two series all-passes, per channel.
class _Reverb extends AudioEffect {
  _Reverb(this._mix, double room, int rate) {
    final k = rate / 44100;
    final fb = 0.7 + 0.28 * room.clamp(0.0, 1.0);
    for (var ch = 0; ch < 2; ch++) {
      _combs.add([
        for (final n in const [1116, 1188, 1277, 1356]) _Comb(((n + ch * 23) * k).round(), fb),
      ]);
      _allPasses.add([
        for (final n in const [556, 441]) _AllPass(((n + ch * 23) * k).round()),
      ]);
    }
  }

  final double _mix;
  final List<List<_Comb>> _combs = [];
  final List<List<_AllPass>> _allPasses = [];

  @override
  void process(Float32List samples, int frames) {
    final wet = _mix.clamp(0.0, 1.0);
    for (var f = 0; f < frames; f++) {
      for (var c = 0; c < 2; c++) {
        final i = f * 2 + c;
        final x = samples[i];
        var y = 0.0;
        for (final comb in _combs[c]) {
          y += comb.step(x * 0.25);
        }
        for (final ap in _allPasses[c]) {
          y = ap.step(y);
        }
        samples[i] = x * (1 - wet * 0.5) + y * wet;
      }
    }
  }
}

class _Comb {
  _Comb(int size, this.feedback) : buf = Float32List(math.max(1, size));
  final Float32List buf;
  final double feedback;
  int i = 0;

  double step(double x) {
    final y = buf[i];
    buf[i] = x + y * feedback;
    i = (i + 1) % buf.length;
    return y;
  }
}

class _AllPass {
  _AllPass(int size) : buf = Float32List(math.max(1, size));
  final Float32List buf;
  int i = 0;

  double step(double x) {
    final b = buf[i];
    final y = -x + b;
    buf[i] = x + b * 0.5;
    i = (i + 1) % buf.length;
    return y;
  }
}

/// Pitch without tempo change: two read taps sweep through a delay line at
/// the pitch ratio, cross-faded so each restarts while silent.
class _PitchShift extends AudioEffect {
  _PitchShift(this._ratio, int rate) : _window = (rate * 0.06).round();

  final double _ratio;
  final int _window;
  late final Float32List _line = Float32List(_window * 4 * 2);
  int _write = 0;
  double _phase = 0;

  @override
  void process(Float32List samples, int frames) {
    final size = _line.length ~/ 2;
    for (var f = 0; f < frames; f++) {
      _line[_write * 2] = samples[f * 2];
      _line[_write * 2 + 1] = samples[f * 2 + 1];
      // Delay of each tap moves by (1 - ratio) samples per sample.
      _phase = (_phase + (1 - _ratio)) % _window;
      if (_phase < 0) _phase += _window;
      final d1 = _phase;
      final d2 = (_phase + _window / 2) % _window;
      final g1 = math.sin(math.pi * d1 / _window);
      final g2 = math.sin(math.pi * d2 / _window);
      for (var c = 0; c < 2; c++) {
        samples[f * 2 + c] = _tap(d1 + 2, c, size) * g1 * g1 + _tap(d2 + 2, c, size) * g2 * g2;
      }
      _write = (_write + 1) % size;
    }
  }

  double _tap(double delay, int c, int size) {
    final pos = _write - delay;
    final i0 = pos.floor();
    final t = pos - i0;
    final a = _line[((i0 % size + size) % size) * 2 + c];
    final b = _line[(((i0 + 1) % size + size) % size) * 2 + c];
    return a + (b - a) * t;
  }
}

/// Short-time spectral gating (see the Android `DenoiseProcessor`).
class _Denoise extends AudioEffect {
  _Denoise(this._amount);

  /// The minimum of the smoothed spectrum underestimates the mean noise
  /// power (about threefold for white noise); compensate.
  static const _noiseBias = 3.0;

  static const _n = 1024;
  static const _hop = _n ~/ 2;
  static const _bins = _n ~/ 2 + 1;
  final double _amount;
  final Float32List _window = Float32List.fromList([
    for (var i = 0; i < _n; i++) math.sqrt(0.5 - 0.5 * math.cos(2 * math.pi * i / _n)),
  ]);
  final _Fft _fft = _Fft(_n);
  final List<_DenoiseChannel> _ch = [_DenoiseChannel(), _DenoiseChannel()];
  final Float32List _re = Float32List(_n);
  final Float32List _im = Float32List(_n);

  @override
  void process(Float32List samples, int frames) {
    for (var f = 0; f < frames; f++) {
      for (var c = 0; c < 2; c++) {
        final ch = _ch[c];
        final i = f * 2 + c;
        ch.input[ch.write] = samples[i];
        ch.write = (ch.write + 1) % _n;
        samples[i] = ch.ready[ch.readIndex++];
        if (++ch.filled == _hop) {
          _analyse(ch);
          ch.filled = 0;
          ch.readIndex = 0;
        }
      }
    }
  }

  void _analyse(_DenoiseChannel ch) {
    for (var k = 0; k < _n; k++) {
      _re[k] = ch.input[(ch.write + k) % _n] * _window[k];
      _im[k] = 0;
    }
    _fft.transform(_re, _im, inverse: false);
    final strength = _amount.clamp(0.0, 1.0);
    final floor = 1 - 0.92 * strength;
    final overSubtract = 1.5 + strength;
    final first = ch.frames == 0;
    ch.frames++;
    for (var k = 0; k < _bins; k++) {
      final power = _re[k] * _re[k] + _im[k] * _im[k];
      final s = first ? power : 0.75 * ch.smoothed[k] + 0.25 * power;
      ch.smoothed[k] = s;
      ch.noise[k] = first ? s : math.min(s, ch.noise[k] * 1.0025 + 1e-12);
      final snrGain = power <= 1e-12 ? 1.0 : 1 - overSubtract * _noiseBias * ch.noise[k] / power;
      final target = math.max(floor, snrGain);
      final g = target > ch.gain[k] ? 0.3 * ch.gain[k] + 0.7 * target : 0.7 * ch.gain[k] + 0.3 * target;
      ch.gain[k] = g;
      _re[k] *= g;
      _im[k] *= g;
      if (k >= 1 && k < _n ~/ 2) {
        _re[_n - k] *= g;
        _im[_n - k] *= g;
      }
    }
    _fft.transform(_re, _im, inverse: true);
    for (var k = 0; k < _n; k++) {
      ch.overlap[k] += _re[k] * _window[k];
    }
    ch.ready.setRange(0, _hop, ch.overlap);
    ch.overlap
      ..setRange(0, _hop, ch.overlap, _hop)
      ..fillRange(_hop, _n, 0);
  }
}

class _DenoiseChannel {
  final Float32List input = Float32List(_Denoise._n);
  int write = 0;
  final Float32List overlap = Float32List(_Denoise._n);
  final Float32List ready = Float32List(_Denoise._hop);
  int filled = 0;
  int readIndex = 0;
  final Float32List smoothed = Float32List(_Denoise._bins);
  final Float32List noise = Float32List(_Denoise._bins);
  final Float32List gain = Float32List(_Denoise._bins)..fillRange(0, _Denoise._bins, 1);
  int frames = 0;
}

/// In-place iterative radix-2 complex FFT.
class _Fft {
  _Fft(this.n)
    : _cos = Float32List.fromList([for (var i = 0; i < n ~/ 2; i++) math.cos(2 * math.pi * i / n)]),
      _sin = Float32List.fromList([for (var i = 0; i < n ~/ 2; i++) math.sin(2 * math.pi * i / n)]) {
    final bits = (math.log(n) / math.ln2).round();
    for (var i = 0; i < n; i++) {
      var r = 0;
      for (var b = 0; b < bits; b++) {
        if (i & (1 << b) != 0) r |= 1 << (bits - 1 - b);
      }
      _reversed[i] = r;
    }
  }

  final int n;
  final Float32List _cos;
  final Float32List _sin;
  late final Int32List _reversed = Int32List(n);

  void transform(Float32List re, Float32List im, {required bool inverse}) {
    for (var i = 0; i < n; i++) {
      final j = _reversed[i];
      if (j > i) {
        final tr = re[i];
        re[i] = re[j];
        re[j] = tr;
        final ti = im[i];
        im[i] = im[j];
        im[j] = ti;
      }
    }
    final sign = inverse ? 1.0 : -1.0;
    for (var size = 2; size <= n; size *= 2) {
      final half = size ~/ 2;
      final step = n ~/ size;
      for (var start = 0; start < n; start += size) {
        var t = 0;
        for (var k = start; k < start + half; k++) {
          final wr = _cos[t];
          final wi = sign * _sin[t];
          final l = k + half;
          final xr = re[l] * wr - im[l] * wi;
          final xi = re[l] * wi + im[l] * wr;
          re[l] = re[k] - xr;
          im[l] = im[k] - xi;
          re[k] += xr;
          im[k] += xi;
          t += step;
        }
      }
    }
    if (inverse) {
      for (var i = 0; i < n; i++) {
        re[i] /= n;
        im[i] /= n;
      }
    }
  }
}
