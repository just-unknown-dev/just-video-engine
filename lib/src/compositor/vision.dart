import 'dart:math' as math;
import 'dart:typed_data';

/// A downscaled luma frame for analysis, in display orientation.
class LumaFrame {
  LumaFrame(this.luma, this.width, this.height, this.timeUs);

  /// From RGBA pixels (rows top first).
  factory LumaFrame.fromRgba(Uint8List rgba, int width, int height, int timeUs) {
    final luma = Uint8List(width * height);
    for (var i = 0; i < luma.length; i++) {
      final p = i * 4;
      luma[i] = (rgba[p] * 54 + rgba[p + 1] * 183 + rgba[p + 2] * 19) >> 8;
    }
    return LumaFrame(luma, width, height, timeUs);
  }

  final Uint8List luma;
  final int width;
  final int height;
  final int timeUs;

  int lumaAt(int x, int y) => luma[y * width + x];
}

/// Finds hard cuts: a frame whose luma histogram and coarse layout differ
/// from the previous frame much more than recent frames differed from each
/// other. A port of the Android engine's `SceneDetector`.
class SceneDetector {
  SceneDetector(double sensitivity)
    : _absolute = 0.55 - 0.35 * sensitivity.clamp(0.0, 1.0),
      _relative = 4.0 - 2.2 * sensitivity.clamp(0.0, 1.0);

  final double _absolute;
  final double _relative;
  static const _minSceneUs = 500000;
  static const _hist = 32;

  List<double>? _previous;
  final List<double> _recent = [];
  int _lastCutUs = -(1 << 40);
  final List<int> cuts = [];

  void add(LumaFrame frame) {
    final signature = _signature(frame);
    final prev = _previous;
    _previous = signature;
    if (prev == null) return;
    var hist = 0.0;
    for (var i = 0; i < _hist; i++) {
      hist += (signature[i] - prev[i]).abs();
    }
    var grid = 0.0;
    for (var i = _hist; i < signature.length; i++) {
      grid += (signature[i] - prev[i]).abs();
    }
    final d = hist / 2 + grid / (signature.length - _hist);
    final mean = _recent.isEmpty ? 0.0 : _recent.reduce((a, b) => a + b) / _recent.length;
    if (d > _absolute && d > mean * _relative && frame.timeUs - _lastCutUs >= _minSceneUs) {
      cuts.add(frame.timeUs);
      _lastCutUs = frame.timeUs;
      _recent.clear();
    } else {
      _recent.add(d);
      if (_recent.length > 12) _recent.removeAt(0);
    }
  }

  /// 32-bin normalised luma histogram + 4×4 grid of mean luma (0..1).
  static List<double> _signature(LumaFrame f) {
    final out = List<double>.filled(_hist + 16, 0);
    final gridSum = List<double>.filled(16, 0);
    final gridCount = List<int>.filled(16, 0);
    for (var y = 0; y < f.height; y++) {
      final gy = math.min<int>(3, y * 4 ~/ f.height);
      for (var x = 0; x < f.width; x++) {
        final l = f.lumaAt(x, y);
        out[l * _hist ~/ 256] += 1;
        final g = gy * 4 + math.min<int>(3, x * 4 ~/ f.width);
        gridSum[g] += l;
        gridCount[g]++;
      }
    }
    final total = (f.width * f.height).toDouble();
    for (var i = 0; i < _hist; i++) {
      out[i] /= total;
    }
    for (var i = 0; i < 16; i++) {
      out[_hist + i] = gridSum[i] / math.max(1, gridCount[i]) / 255;
    }
    return out;
  }
}

/// Follows a rectangle through frames by normalised cross-correlation of a
/// luma template in a search window around its last position; the template
/// adapts slowly while matches are confident. A port of the Android engine's
/// `RegionTracker`.
class RegionTracker {
  RegionTracker(LumaFrame first, double x, double y, double w, double h)
    : _tw = (w * first.width).round().clamp(6, math.max(6, first.width ~/ 2)),
      _th = (h * first.height).round().clamp(6, math.max(6, first.height ~/ 2)),
      _cx = x * first.width,
      _cy = y * first.height {
    _template = _patch(first, (_cx - _tw / 2).round(), (_cy - _th / 2).round());
  }

  final int _tw;
  final int _th;
  late Float32List _template;
  double _cx;
  double _cy;

  /// Centre (0..1) and match confidence (0..1) in [frame].
  (double, double, double) track(LumaFrame frame) {
    final rx = math.max(_tw, 12);
    final ry = math.max(_th, 12);
    final x0 = (_cx - _tw / 2).round();
    final y0 = (_cy - _th / 2).round();
    var best = -2.0;
    var bx = x0;
    var by = y0;
    // Coarse pass every 2 px, then refine around the best.
    for (var pass = 0; pass < 2; pass++) {
      final step = pass == 0 ? 2 : 1;
      final cxs = pass == 0 ? x0 : bx;
      final cys = pass == 0 ? y0 : by;
      final r = pass == 0 ? rx : 2;
      final rY = pass == 0 ? ry : 2;
      for (var py = cys - rY; py <= cys + rY; py += step) {
        for (var px = cxs - r; px <= cxs + r; px += step) {
          if (px >= 0 && py >= 0 && px + _tw <= frame.width && py + _th <= frame.height) {
            final score = _ncc(frame, px, py);
            if (score > best) {
              best = score;
              bx = px;
              by = py;
            }
          }
        }
      }
    }
    if (best > 0.5) {
      _cx = bx + _tw / 2;
      _cy = by + _th / 2;
      if (best > 0.75) {
        final fresh = _patch(frame, bx, by);
        for (var i = 0; i < _template.length; i++) {
          _template[i] = _template[i] * 0.9 + fresh[i] * 0.1;
        }
      }
    }
    return (_cx / frame.width, _cy / frame.height, best.clamp(0.0, 1.0));
  }

  Float32List _patch(LumaFrame f, int px, int py) {
    final out = Float32List(_tw * _th);
    for (var y = 0; y < _th; y++) {
      for (var x = 0; x < _tw; x++) {
        out[y * _tw + x] = f.lumaAt((px + x).clamp(0, f.width - 1), (py + y).clamp(0, f.height - 1)).toDouble();
      }
    }
    return out;
  }

  double _ncc(LumaFrame f, int px, int py) {
    var sumA = 0.0, sumB = 0.0, sumAA = 0.0, sumBB = 0.0, sumAB = 0.0;
    final n = _tw * _th;
    for (var y = 0; y < _th; y++) {
      final row = (py + y) * f.width + px;
      for (var x = 0; x < _tw; x++) {
        final a = _template[y * _tw + x];
        final b = f.luma[row + x].toDouble();
        sumA += a;
        sumB += b;
        sumAA += a * a;
        sumBB += b * b;
        sumAB += a * b;
      }
    }
    final cov = sumAB - sumA * sumB / n;
    final va = sumAA - sumA * sumA / n;
    final vb = sumBB - sumB * sumB / n;
    if (va <= 1e-6 || vb <= 1e-6) return 0;
    return cov / math.sqrt(va * vb);
  }
}
