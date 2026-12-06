import 'dart:math' as math;
import 'dart:typed_data';

/// A 3D colour lookup table from a `.cube` file (red varies fastest).
///
/// Used for look previews and by engines without a native parser; the GPU
/// engines sample the same data with trilinear interpolation.
class CubeLut {
  CubeLut(this.size, this.data, {this.title})
    : assert(size >= 2),
      assert(data.length == size * size * size * 3);

  final int size;

  /// `size³` RGB triples in 0..1, red fastest, then green, then blue.
  final Float32List data;
  final String? title;

  /// Parses `.cube` text. Throws [FormatException] for anything but a
  /// well-formed 3D LUT.
  static CubeLut parse(String source) {
    var size = 0;
    String? title;
    final min = [0.0, 0.0, 0.0];
    final max = [1.0, 1.0, 1.0];
    Float32List? data;
    var count = 0;
    for (final raw in source.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty || line.startsWith('#')) continue;
      final first = line.codeUnitAt(0);
      final isLetter = (first | 0x20) >= 0x61 && (first | 0x20) <= 0x7A;
      final parts = line.split(RegExp(r'\s+'));
      if (isLetter) {
        switch (parts[0].toUpperCase()) {
          case 'TITLE':
            title = line.substring(5).trim().replaceAll('"', '');
          case 'LUT_3D_SIZE':
            size = int.parse(parts[1]);
            if (size < 2 || size > 128) {
              throw FormatException('Unsupported LUT size $size');
            }
            data = Float32List(size * size * size * 3);
          case 'LUT_1D_SIZE':
            throw const FormatException('1D LUTs are not supported');
          case 'DOMAIN_MIN':
            for (var i = 0; i < 3; i++) {
              min[i] = double.parse(parts[i + 1]);
            }
          case 'DOMAIN_MAX':
            for (var i = 0; i < 3; i++) {
              max[i] = double.parse(parts[i + 1]);
            }
        }
        continue;
      }
      final d = data;
      if (d == null) throw const FormatException('Data before LUT_3D_SIZE');
      if (parts.length < 3 || count >= d.length) continue;
      for (var i = 0; i < 3; i++) {
        d[count + i] = (double.parse(parts[i]) - min[i]) / (max[i] - min[i]);
      }
      count += 3;
    }
    final d = data;
    if (d == null) throw const FormatException('Missing LUT_3D_SIZE');
    if (count != d.length) {
      throw FormatException(
        'LUT has ${count ~/ 3} entries, expected ${d.length ~/ 3}',
      );
    }
    return CubeLut(size, d, title: title);
  }

  /// Trilinear lookup; writes the result into [out] (length 3).
  void apply(double r, double g, double b, List<double> out) {
    final n = size - 1;
    final x = r.clamp(0.0, 1.0) * n;
    final y = g.clamp(0.0, 1.0) * n;
    final z = b.clamp(0.0, 1.0) * n;
    final x0 = x.floor().clamp(0, n);
    final y0 = y.floor().clamp(0, n);
    final z0 = z.floor().clamp(0, n);
    final x1 = math.min(x0 + 1, n);
    final y1 = math.min(y0 + 1, n);
    final z1 = math.min(z0 + 1, n);
    final fx = x - x0;
    final fy = y - y0;
    final fz = z - z0;
    for (var c = 0; c < 3; c++) {
      double at(int xi, int yi, int zi) =>
          data[((zi * size + yi) * size + xi) * 3 + c];
      final c00 = at(x0, y0, z0) + (at(x1, y0, z0) - at(x0, y0, z0)) * fx;
      final c10 = at(x0, y1, z0) + (at(x1, y1, z0) - at(x0, y1, z0)) * fx;
      final c01 = at(x0, y0, z1) + (at(x1, y0, z1) - at(x0, y0, z1)) * fx;
      final c11 = at(x0, y1, z1) + (at(x1, y1, z1) - at(x0, y1, z1)) * fx;
      final c0 = c00 + (c10 - c00) * fy;
      final c1 = c01 + (c11 - c01) * fy;
      out[c] = c0 + (c1 - c0) * fz;
    }
  }

  /// Applies the LUT to RGBA8 [pixels] in place, mixed by [intensity].
  void applyToRgba(Uint8List pixels, {double intensity = 1}) {
    final out = [0.0, 0.0, 0.0];
    for (var i = 0; i + 3 < pixels.length; i += 4) {
      final r = pixels[i] / 255;
      final g = pixels[i + 1] / 255;
      final b = pixels[i + 2] / 255;
      apply(r, g, b, out);
      pixels[i] = ((r + (out[0] - r) * intensity) * 255).round().clamp(0, 255);
      pixels[i + 1] = ((g + (out[1] - g) * intensity) * 255).round().clamp(
        0,
        255,
      );
      pixels[i + 2] = ((b + (out[2] - b) * intensity) * 255).round().clamp(
        0,
        255,
      );
    }
  }
}

/// Fritsch–Carlson monotone cubic through points at evenly spaced inputs
/// (0, 1/(n-1), …, 1): the definition of each `color.curves` channel.
class MonotoneCurve {
  MonotoneCurve(List<double> outputs)
    : assert(outputs.length >= 2),
      _y = List.of(outputs),
      _m = List.filled(outputs.length, 0) {
    final n = _y.length;
    final h = 1 / (n - 1);
    final d = [for (var i = 0; i < n - 1; i++) (_y[i + 1] - _y[i]) / h];
    _m[0] = d.first;
    _m[n - 1] = d.last;
    for (var i = 1; i < n - 1; i++) {
      _m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2;
    }
    for (var i = 0; i < n - 1; i++) {
      if (d[i] == 0) {
        _m[i] = 0;
        _m[i + 1] = 0;
        continue;
      }
      final a = _m[i] / d[i];
      final b = _m[i + 1] / d[i];
      final s = a * a + b * b;
      if (s > 9) {
        final t = 3 / math.sqrt(s);
        _m[i] = t * a * d[i];
        _m[i + 1] = t * b * d[i];
      }
    }
  }

  final List<double> _y;
  final List<double> _m;

  double at(double x) {
    final n = _y.length;
    final h = 1 / (n - 1);
    final cx = x.clamp(0.0, 1.0);
    final i = math.min(n - 2, (cx / h).floor());
    final t = (cx - i * h) / h;
    final t2 = t * t;
    final t3 = t2 * t;
    final v =
        (2 * t3 - 3 * t2 + 1) * _y[i] +
        (t3 - 2 * t2 + t) * h * _m[i] +
        (-2 * t3 + 3 * t2) * _y[i + 1] +
        (t3 - t2) * h * _m[i + 1];
    return v.clamp(0.0, 1.0);
  }
}
