import 'dart:math' as math;

/// One step of a speed ramp: from [position] (0..1 of the clip's source range)
/// until the next point, play at [rate] times the clip's base speed.
class SpeedPoint {
  const SpeedPoint(this.position, this.rate);

  final double position;
  final double rate;

  List<double> toJson() => [position, rate];

  @override
  bool operator ==(Object other) =>
      other is SpeedPoint && other.position == position && other.rate == rate;

  @override
  int get hashCode => Object.hash(position, rate);
}

/// Piecewise-constant speed curve over a clip's source range.
///
/// Engines change speed at each point's boundary, so smooth-looking ramps are
/// sampled into enough steps. Positions are relative, so trimming a clip
/// stretches its ramp with it.
class SpeedRamp {
  SpeedRamp(List<SpeedPoint> points, {this.name = 'Custom'})
    : points = List.unmodifiable(_normalise(points));

  final String name;

  /// Sorted, first at 0, rates clamped to 0.05..20.
  final List<SpeedPoint> points;

  static List<SpeedPoint> _normalise(List<SpeedPoint> input) {
    final sorted = [...input]..sort((a, b) => a.position.compareTo(b.position));
    final out = <SpeedPoint>[];
    for (final p in sorted) {
      final pos = p.position.clamp(0.0, 1.0);
      final rate = p.rate.clamp(0.05, 20.0);
      if (out.isNotEmpty && (pos - out.last.position).abs() < 1e-6) {
        out[out.length - 1] = SpeedPoint(pos, rate);
      } else {
        out.add(SpeedPoint(pos, rate));
      }
    }
    if (out.isEmpty || out.first.position > 0) {
      out.insert(0, SpeedPoint(0, out.isEmpty ? 1 : out.first.rate));
    }
    return out;
  }

  double _end(int i) => i + 1 < points.length ? points[i + 1].position : 1.0;

  /// Timeline length per unit of source at base speed 1: Σ fraction / rate.
  double get timeFactor {
    var sum = 0.0;
    for (var i = 0; i < points.length; i++) {
      sum += (_end(i) - points[i].position) / points[i].rate;
    }
    return sum;
  }

  /// Rate at source fraction [f].
  double rateAt(double f) {
    var rate = points.first.rate;
    for (final p in points) {
      if (p.position <= f) rate = p.rate;
    }
    return rate;
  }

  /// Source fraction reached after timeline fraction [t] (both 0..1).
  double sourceFractionAt(double t) {
    final total = timeFactor;
    var elapsed = 0.0;
    final target = t.clamp(0.0, 1.0) * total;
    for (var i = 0; i < points.length; i++) {
      final span = _end(i) - points[i].position;
      final time = span / points[i].rate;
      if (elapsed + time >= target) {
        return points[i].position + (target - elapsed) * points[i].rate;
      }
      elapsed += time;
    }
    return 1;
  }

  /// Timeline fraction at which source fraction [f] plays.
  double timelineFractionAt(double f) {
    final total = timeFactor;
    var elapsed = 0.0;
    for (var i = 0; i < points.length; i++) {
      final start = points[i].position;
      final end = _end(i);
      if (f <= end) {
        return (elapsed + (f.clamp(start, end) - start) / points[i].rate) /
            total;
      }
      elapsed += (end - start) / points[i].rate;
    }
    return 1;
  }

  /// The part of the curve between source fractions [from] and [to],
  /// re-normalised to 0..1 (used when a clip is split).
  SpeedRamp slice(double from, double to) {
    final span = math.max(1e-9, to - from);
    final out = <SpeedPoint>[SpeedPoint(0, rateAt(from))];
    for (final p in points) {
      if (p.position > from && p.position < to) {
        out.add(SpeedPoint((p.position - from) / span, p.rate));
      }
    }
    return SpeedRamp(out, name: name);
  }

  /// The curve played backwards (used when a clip is reversed).
  SpeedRamp reversed() {
    final out = <SpeedPoint>[];
    for (var i = points.length - 1; i >= 0; i--) {
      out.add(SpeedPoint(1 - _end(i), points[i].rate));
    }
    return SpeedRamp(out, name: name);
  }

  List<List<double>> toJson() => [for (final p in points) p.toJson()];

  Map<String, Object?> toJsonWithName() => {'name': name, 'points': toJson()};

  static SpeedRamp? fromJson(Object? json) {
    if (json is! Map) return null;
    final points = [
      for (final p in (json['points'] as List? ?? const []))
        SpeedPoint((p[0] as num).toDouble(), (p[1] as num).toDouble()),
    ];
    if (points.isEmpty) return null;
    return SpeedRamp(points, name: json['name'] as String? ?? 'Custom');
  }

  @override
  bool operator ==(Object other) {
    if (other is! SpeedRamp || other.points.length != points.length) {
      return false;
    }
    for (var i = 0; i < points.length; i++) {
      if (other.points[i] != points[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hashAll(points);

  // ---------------------------------------------------------------------------
  // Presets, sampled from smooth curves.
  // ---------------------------------------------------------------------------

  static SpeedRamp _sample(
    String name,
    double Function(double x) curve, {
    int steps = 16,
  }) => SpeedRamp([
    for (var i = 0; i < steps; i++)
      SpeedPoint(i / steps, curve((i + 0.5) / steps)),
  ], name: name);

  /// Slow in the middle, fast at both ends.
  static final montage = _sample(
    'Montage',
    (x) => 0.4 + 2.6 * math.pow((x - 0.5).abs() * 2, 1.6),
  );

  /// Fast, dramatic slow-motion moment, fast again.
  static final hero = _sample('Hero', (x) => x < 0.35 || x > 0.65 ? 3.0 : 0.3);

  /// Gradual slow-down to a near freeze and back.
  static final bullet = _sample(
    'Bullet',
    (x) => 0.15 + 2.85 * math.pow((x - 0.5).abs() * 2, 2.2),
  );

  /// Speeds up at the start.
  static final flashIn = _sample('Flash in', (x) => 4 - 3.4 * x);

  /// Speeds up towards the end.
  static final flashOut = _sample('Flash out', (x) => 0.6 + 3.4 * x);

  /// Normal, then a fast skip, then normal.
  static final jumpCut = SpeedRamp(const [
    SpeedPoint(0, 1),
    SpeedPoint(0.4, 6),
    SpeedPoint(0.6, 1),
  ], name: 'Jump cut');

  static final presets = [montage, hero, bullet, jumpCut, flashIn, flashOut];
}
