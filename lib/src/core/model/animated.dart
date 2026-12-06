import 'dart:math' as math;

/// How a value travels from one keyframe to the next.
enum Easing {
  linear,

  /// Keeps the keyframe's value until the next keyframe (step).
  hold,
  easeIn,
  easeOut,
  easeInOut;

  double apply(double t) => switch (this) {
    Easing.linear => t,
    Easing.hold => 0,
    Easing.easeIn => t * t * t,
    Easing.easeOut => 1 - math.pow(1 - t, 3).toDouble(),
    Easing.easeInOut =>
      t < 0.5 ? 4 * t * t * t : 1 - math.pow(-2 * t + 2, 3).toDouble() / 2,
  };

  static Easing fromName(Object? name) => Easing.values.firstWhere(
    (e) => e.name == name,
    orElse: () => Easing.linear,
  );
}

/// A keyframe at [timeUs], relative to the start of the owning clip.
class Keyframe {
  const Keyframe(this.timeUs, this.value, {this.easing = Easing.linear});

  final int timeUs;
  final double value;

  /// Easing used between this keyframe and the next one.
  final Easing easing;

  Keyframe copyWith({int? timeUs, double? value, Easing? easing}) => Keyframe(
    timeUs ?? this.timeUs,
    value ?? this.value,
    easing: easing ?? this.easing,
  );

  List<Object> toJson() => [
    timeUs,
    value,
    if (easing != Easing.linear) easing.name,
  ];

  static Keyframe fromJson(List<dynamic> json) => Keyframe(
    (json[0] as num).toInt(),
    (json[1] as num).toDouble(),
    easing: json.length > 2 ? Easing.fromName(json[2]) : Easing.linear,
  );

  @override
  bool operator ==(Object other) =>
      other is Keyframe &&
      other.timeUs == timeUs &&
      other.value == value &&
      other.easing == easing;

  @override
  int get hashCode => Object.hash(timeUs, value, easing);
}

/// A scalar that is either constant or animated by keyframes.
///
/// Keyframe times are relative to the start of the clip that owns the value,
/// so moving a clip never touches its keyframes.
class AnimatedValue {
  const AnimatedValue(this.value, [this.keyframes = const []]);

  /// Used when there are no keyframes.
  final double value;

  /// Sorted by [Keyframe.timeUs], no duplicate times.
  final List<Keyframe> keyframes;

  bool get isAnimated => keyframes.isNotEmpty;

  double at(int timeUs) {
    final frames = keyframes;
    if (frames.isEmpty) return value;
    if (timeUs <= frames.first.timeUs) return frames.first.value;
    if (timeUs >= frames.last.timeUs) return frames.last.value;
    var lo = 0;
    var hi = frames.length - 1;
    while (hi - lo > 1) {
      final mid = (lo + hi) >> 1;
      if (frames[mid].timeUs <= timeUs) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    final a = frames[lo];
    final b = frames[hi];
    final t = (timeUs - a.timeUs) / (b.timeUs - a.timeUs);
    return a.value + (b.value - a.value) * a.easing.apply(t);
  }

  /// Sets the constant value, or the value at [timeUs] when animated.
  AnimatedValue withValueAt(int timeUs, double newValue) =>
      isAnimated ? setKeyframe(timeUs, newValue) : AnimatedValue(newValue);

  AnimatedValue setKeyframe(
    int timeUs,
    double newValue, {
    Easing? easing,
    int toleranceUs = 0,
  }) {
    final frames = List<Keyframe>.of(keyframes);
    final index = frames.indexWhere(
      (k) => (k.timeUs - timeUs).abs() <= toleranceUs,
    );
    if (index >= 0) {
      frames[index] = frames[index].copyWith(value: newValue, easing: easing);
    } else {
      frames.add(Keyframe(timeUs, newValue, easing: easing ?? Easing.linear));
      frames.sort((a, b) => a.timeUs.compareTo(b.timeUs));
    }
    return AnimatedValue(value, List.unmodifiable(frames));
  }

  AnimatedValue removeKeyframeNear(int timeUs, {int toleranceUs = 0}) {
    final frames = keyframes
        .where((k) => (k.timeUs - timeUs).abs() > toleranceUs)
        .toList();
    if (frames.length == keyframes.length) return this;
    // Keep the curve's value when the last keyframe goes away.
    final base = frames.isEmpty ? at(timeUs) : value;
    return AnimatedValue(base, List.unmodifiable(frames));
  }

  Keyframe? keyframeNear(int timeUs, {int toleranceUs = 0}) {
    for (final k in keyframes) {
      if ((k.timeUs - timeUs).abs() <= toleranceUs) return k;
    }
    return null;
  }

  AnimatedValue clearKeyframes(int timeUs) =>
      isAnimated ? AnimatedValue(at(timeUs)) : this;

  /// Moves every keyframe by [deltaUs] (used when a clip's start is trimmed).
  AnimatedValue shifted(int deltaUs) => !isAnimated || deltaUs == 0
      ? this
      : AnimatedValue(value, [
          for (final k in keyframes) k.copyWith(timeUs: k.timeUs + deltaUs),
        ]);

  /// Scales keyframe times (used when clip speed changes).
  AnimatedValue scaledTime(double factor) => !isAnimated || factor == 1
      ? this
      : AnimatedValue(value, [
          for (final k in keyframes)
            k.copyWith(timeUs: (k.timeUs * factor).round()),
        ]);

  /// The part of the curve inside `[startUs, endUs]`, re-based to start at 0.
  ///
  /// Boundary keyframes are added where needed so the sliced curve plays back
  /// exactly like the original over that range.
  AnimatedValue sliced(int startUs, int endUs) {
    if (!isAnimated) return this;
    final inside = keyframes
        .where((k) => k.timeUs > startUs && k.timeUs < endUs)
        .toList();
    final frames = <Keyframe>[
      Keyframe(0, at(startUs), easing: _easingAt(startUs)),
      for (final k in inside) k.copyWith(timeUs: k.timeUs - startUs),
      Keyframe(endUs - startUs, at(endUs)),
    ];
    return AnimatedValue(value, List.unmodifiable(frames));
  }

  Easing _easingAt(int timeUs) {
    var easing = Easing.linear;
    for (final k in keyframes) {
      if (k.timeUs <= timeUs) easing = k.easing;
    }
    return easing;
  }

  Object toJson() => isAnimated
      ? {
          'v': value,
          'k': [for (final k in keyframes) k.toJson()],
        }
      : value;

  static AnimatedValue fromJson(Object? json, [double fallback = 0]) {
    if (json is num) return AnimatedValue(json.toDouble());
    if (json is Map) {
      final frames = [
        for (final k in (json['k'] as List? ?? const []))
          Keyframe.fromJson(k as List),
      ]..sort((a, b) => a.timeUs.compareTo(b.timeUs));
      return AnimatedValue(
        (json['v'] as num?)?.toDouble() ?? fallback,
        List.unmodifiable(frames),
      );
    }
    return AnimatedValue(fallback);
  }

  @override
  bool operator ==(Object other) {
    if (other is! AnimatedValue || other.value != value) return false;
    if (other.keyframes.length != keyframes.length) return false;
    for (var i = 0; i < keyframes.length; i++) {
      if (other.keyframes[i] != keyframes[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(value, Object.hashAll(keyframes));

  @override
  String toString() =>
      isAnimated ? 'AnimatedValue(${keyframes.length} keys)' : '$value';
}
