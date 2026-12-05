import 'dart:math' as math;

import 'package:just_video_core/just_video_core.dart';

/// Colour effects of a layer at one moment, as shader inputs: affine
/// adjustments folded into one 3×4 matrix and the parameters of every other
/// grading stage.
///
/// A port of the Android engine's `ColorTransform` and `Grade`, which define
/// these effects for every engine; keep them in step.
class Grade {
  /// Rows of `rgb' = M · rgb + o` (offset in the 4th column).
  final List<double> matrix = List.filled(12, 0);

  /// Gaussian blur sigma in source pixels at 1080p (0 = none).
  double blurSigma = 0;

  /// rgb + type (0 none, 1 chroma, 2 luma).
  final List<double> key = List.filled(4, 0);
  final List<double> keyParams = List.filled(4, 0);
  double sharpen = 0;

  /// Exposure multiplier, black point, white point, vibrance.
  final List<double> tone = [1, 0, 1, 0];
  double highlights = 0;
  double shadows = 0;
  bool wheelsOn = false;
  final List<double> lift = List.filled(3, 0);
  final List<double> gammaInv = List.filled(3, 1);
  final List<double> gain = List.filled(3, 1);
  bool hslOn = false;
  final List<double> hslH = List.filled(8, 0);
  final List<double> hslS = List.filled(8, 0);
  final List<double> hslL = List.filled(8, 0);

  /// 4 channels × 5 points (master, red, green, blue), or null when flat.
  List<double>? curves;
  String? lutResource;
  double lutMix = 0;

  /// Amount (-1..1), size, feather.
  final List<double> vignette = List.filled(3, 0);

  /// Amount (0..1), size in output pixels.
  final List<double> grain = [0, 1];
  String? matteResource;

  /// Threshold, softness, invert.
  final List<double> matte = List.filled(3, 0);

  static const hslBands = ['red', 'orange', 'yellow', 'green', 'aqua', 'blue', 'purple', 'magenta'];
  static const curveChannels = ['master', 'red', 'green', 'blue'];

  final List<double> _m = List.filled(9, 0);
  final List<double> _o = List.filled(3, 0);

  /// Evaluates [effects] at clip-local time [localUs]; [outputScale] is the
  /// output height / 1080.
  Grade build(List<RenderEffect> effects, int localUs, {double outputScale = 1}) {
    _reset();
    for (final e in effects) {
      double p(String key, [double fallback = 0]) => e.params[key]?.at(localUs) ?? fallback;
      switch (e.type) {
        case 'adjust.brightness':
          for (var i = 0; i < 3; i++) {
            _o[i] += p('amount') * 0.4;
          }
        case 'adjust.contrast':
          final c = p('amount').clamp(-1.0, 1.0);
          _scaleAround(c >= 0 ? 1 / math.max(0.1, 1 - c * 0.9) : 1 + c, 0.5);
        case 'adjust.saturation':
          _saturate(1 + p('amount') / 100);
        case 'adjust.hue':
          _hueRotate(p('degrees'));
        case 'adjust.lightness':
          final k = (p('amount') / 100).clamp(-1.0, 1.0);
          if (k >= 0) {
            _scaleAround(1 - k, 1);
          } else {
            _scaleAround(1 + k, 0);
          }
        case 'adjust.temperature':
          final t = p('amount').clamp(-1.0, 1.0);
          _multiply([1 + 0.2 * t, 0, 0, 0, 1, 0, 0, 0, 1 - 0.2 * t], const [0, 0, 0]);
        case 'adjust.tint':
          final t = p('amount').clamp(-1.0, 1.0);
          _multiply([1 + 0.1 * t, 0, 0, 0, 1 - 0.2 * t, 0, 0, 0, 1 + 0.1 * t], const [0, 0, 0]);
        case 'adjust.fade':
          final f = (p('amount') / 100).clamp(0.0, 1.0);
          _multiply([1 - 0.25 * f, 0, 0, 0, 1 - 0.25 * f, 0, 0, 0, 1 - 0.25 * f], [0.15 * f, 0.15 * f, 0.15 * f]);
        case 'filter.mono':
          _saturate(0);
        case 'filter.sepia':
          _multiply(const [0.393, 0.769, 0.189, 0.349, 0.686, 0.168, 0.272, 0.534, 0.131], const [0, 0, 0]);
        case 'filter.invert':
          _multiply(const [-1, 0, 0, 0, -1, 0, 0, 0, -1], const [1, 1, 1]);
        case 'blur.gaussian':
          blurSigma = math.max(blurSigma, p('sigma', 8));
        case 'adjust.exposure':
          tone[0] = math.pow(2, p('stops').clamp(-3.0, 3.0)).toDouble();
        case 'adjust.whites':
          tone[2] = 1 - p('amount') / 100 * 0.15;
        case 'adjust.blacks':
          tone[1] = -p('amount') / 100 * 0.12;
        case 'adjust.highlights':
          highlights = p('amount') / 100;
        case 'adjust.shadows':
          shadows = p('amount') / 100;
        case 'adjust.vibrance':
          tone[3] = p('amount') / 100;
        case 'detail.sharpen':
          sharpen = p('amount') / 100 * 1.5;
        case 'detail.vignette':
          vignette[0] = p('amount', 50) / 100;
          vignette[1] = p('size', 50) / 100;
          vignette[2] = p('feather', 60) / 100;
        case 'detail.grain':
          grain[0] = p('amount', 35) / 100;
          grain[1] = math.max(1, p('size', 1.5) * outputScale);
        case 'color.wheels':
          _wheels(p);
        case 'color.hsl':
          for (var i = 0; i < 8; i++) {
            final band = hslBands[i];
            hslH[i] = p('${band}H') / 100 * 30;
            hslS[i] = p('${band}S') / 100;
            hslL[i] = p('${band}L') / 100;
          }
          hslOn = [...hslH, ...hslS, ...hslL].any((v) => v != 0);
        case 'color.curves':
          final values = <double>[];
          var flat = true;
          for (final channel in curveChannels) {
            for (var i = 0; i < 5; i++) {
              final v = p('$channel$i', i / 4);
              values.add(v);
              if ((v - i / 4).abs() > 1e-4) flat = false;
            }
          }
          curves = flat ? null : values;
        case 'color.lut':
          lutResource = e.resource;
          lutMix = e.resource == null ? 0 : p('intensity', 1).clamp(0.0, 1.0);
        case 'key.chroma':
          key
            ..[0] = p('r')
            ..[1] = p('g', 0.85)
            ..[2] = p('b', 0.25)
            ..[3] = 1;
          keyParams
            ..[0] = p('similarity', 0.3)
            ..[1] = p('smoothness', 0.1)
            ..[2] = p('spill', 0.5);
        case 'key.matte':
          matteResource = e.resource;
          matte
            ..[0] = p('threshold', 0.5)
            ..[1] = math.max(0.001, p('softness', 0.15))
            ..[2] = p('invert');
        case 'key.luma':
          key[3] = 2;
          keyParams
            ..[0] = p('threshold', 0.2)
            ..[1] = p('smoothness', 0.1)
            ..[3] = p('invert');
      }
    }
    for (var r = 0; r < 3; r++) {
      for (var c = 0; c < 3; c++) {
        matrix[r * 4 + c] = _m[r * 3 + c];
      }
      matrix[r * 4 + 3] = _o[r];
    }
    return this;
  }

  void _reset() {
    for (var i = 0; i < 9; i++) {
      _m[i] = i % 4 == 0 ? 1 : 0;
    }
    _o.fillRange(0, 3, 0);
    blurSigma = 0;
    key.fillRange(0, 4, 0);
    keyParams.fillRange(0, 4, 0);
    sharpen = 0;
    tone
      ..[0] = 1
      ..[1] = 0
      ..[2] = 1
      ..[3] = 0;
    highlights = 0;
    shadows = 0;
    wheelsOn = false;
    lift.fillRange(0, 3, 0);
    gammaInv.fillRange(0, 3, 1);
    gain.fillRange(0, 3, 1);
    hslOn = false;
    hslH.fillRange(0, 8, 0);
    hslS.fillRange(0, 8, 0);
    hslL.fillRange(0, 8, 0);
    curves = null;
    lutResource = null;
    lutMix = 0;
    vignette.fillRange(0, 3, 0);
    grain
      ..[0] = 0
      ..[1] = 1;
    matteResource = null;
    matte.fillRange(0, 3, 0);
  }

  /// Lift adds at the blacks, gain multiplies, gamma bends the mids.
  void _wheels(double Function(String, [double]) p) {
    List<double> tint(double x, double y, double scale) {
      final cb = x * scale;
      final cr = y * scale;
      return [1.5748 * cr, -0.1873 * cb - 0.4681 * cr, 1.8556 * cb];
    }

    final l = tint(p('liftX'), p('liftY'), 0.12);
    final liftL = p('liftL') * 0.15;
    final g = tint(p('gainX'), p('gainY'), 0.25);
    final gainL = p('gainL') * 0.5;
    final m = tint(p('gammaX'), p('gammaY'), 0.25);
    final gammaL = p('gammaL') * 0.5;
    for (var i = 0; i < 3; i++) {
      lift[i] = l[i] + liftL;
      gain[i] = math.max(0, 1 + g[i] + gainL);
      gammaInv[i] = 1 / (1 + m[i] + gammaL).clamp(0.2, 5.0);
    }
    wheelsOn = lift.any((v) => v != 0) || gain.any((v) => v != 1) || gammaInv.any((v) => v != 1);
  }

  void _scaleAround(double f, double pivot) =>
      _multiply([f, 0, 0, 0, f, 0, 0, 0, f], [pivot * (1 - f), pivot * (1 - f), pivot * (1 - f)]);

  void _saturate(double s) {
    const lr = 0.2126;
    const lg = 0.7152;
    const lb = 0.0722;
    _multiply(
      [
        lr * (1 - s) + s, lg * (1 - s), lb * (1 - s), //
        lr * (1 - s), lg * (1 - s) + s, lb * (1 - s),
        lr * (1 - s), lg * (1 - s), lb * (1 - s) + s,
      ],
      const [0, 0, 0],
    );
  }

  /// Rotation around the grey axis.
  void _hueRotate(double degrees) {
    final a = degrees * math.pi / 180;
    final c = math.cos(a);
    final s = math.sin(a);
    const k = 1 / 3;
    final sq = math.sqrt(k);
    _multiply(
      [
        c + (1 - c) * k, k * (1 - c) - sq * s, k * (1 - c) + sq * s, //
        k * (1 - c) + sq * s, c + k * (1 - c), k * (1 - c) - sq * s,
        k * (1 - c) - sq * s, k * (1 - c) + sq * s, c + k * (1 - c),
      ],
      const [0, 0, 0],
    );
  }

  /// Applies `x' = a·x + b` after the current transform.
  void _multiply(List<double> a, List<double> b) {
    final nm = List<double>.filled(9, 0);
    final no = List<double>.filled(3, 0);
    for (var r = 0; r < 3; r++) {
      for (var c = 0; c < 3; c++) {
        var sum = 0.0;
        for (var k = 0; k < 3; k++) {
          sum += a[r * 3 + k] * _m[k * 3 + c];
        }
        nm[r * 3 + c] = sum;
      }
      var off = b[r];
      for (var k = 0; k < 3; k++) {
        off += a[r * 3 + k] * _o[k];
      }
      no[r] = off;
    }
    _m.setAll(0, nm);
    _o.setAll(0, no);
  }
}
