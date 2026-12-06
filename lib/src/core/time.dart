/// Time in the core is always integer microseconds, matching Media3.
const int usPerSecond = 1000000;
const int usPerMillisecond = 1000;

/// A frame rate as an exact rational, e.g. 30000/1001 for NTSC 29.97.
class FrameRate {
  const FrameRate(this.numerator, [this.denominator = 1])
    : assert(numerator > 0 && denominator > 0);

  final int numerator;
  final int denominator;

  static const fps24 = FrameRate(24);
  static const fps25 = FrameRate(25);
  static const fps30 = FrameRate(30);
  static const fps50 = FrameRate(50);
  static const fps60 = FrameRate(60);
  static const ntsc30 = FrameRate(30000, 1001);
  static const ntsc60 = FrameRate(60000, 1001);

  static const common = [fps24, fps25, fps30, fps50, fps60];

  double get fps => numerator / denominator;

  /// Duration of a single frame, rounded to the nearest microsecond.
  int get frameDurationUs => (usPerSecond * denominator / numerator).round();

  /// Index of the frame displayed at [timeUs].
  int frameAt(int timeUs) =>
      (timeUs * numerator / (denominator * usPerSecond) + 1e-9).floor();

  /// Start time of frame [frame].
  int timeOfFrame(int frame) =>
      (frame * denominator * usPerSecond / numerator).round();

  /// Rounds [timeUs] to the nearest frame boundary.
  int snap(int timeUs) =>
      timeOfFrame((timeUs * numerator / (denominator * usPerSecond)).round());

  /// Rounds [timeUs] down to the frame boundary at or before it.
  int floor(int timeUs) => timeOfFrame(frameAt(timeUs));

  Object toJson() => denominator == 1 ? numerator : '$numerator/$denominator';

  static FrameRate fromJson(Object? json) {
    if (json is int) return FrameRate(json);
    if (json is double) return FrameRate(json.round());
    if (json is String) {
      final parts = json.split('/');
      return FrameRate(
        int.parse(parts[0]),
        parts.length > 1 ? int.parse(parts[1]) : 1,
      );
    }
    return fps30;
  }

  @override
  bool operator ==(Object other) =>
      other is FrameRate &&
      other.numerator * denominator == numerator * other.denominator;

  @override
  int get hashCode => fps.hashCode;

  @override
  String toString() =>
      denominator == 1 ? '${numerator}fps' : '${fps.toStringAsFixed(2)}fps';
}

/// A half-open range of time `[startUs, endUs)`.
class TimeRange {
  const TimeRange(this.startUs, this.endUs) : assert(endUs >= startUs);

  const TimeRange.ofDuration(this.startUs, int durationUs)
    : endUs = startUs + durationUs;

  final int startUs;
  final int endUs;

  int get durationUs => endUs - startUs;
  bool get isEmpty => endUs <= startUs;

  bool contains(int timeUs) => timeUs >= startUs && timeUs < endUs;

  bool overlaps(TimeRange other) =>
      startUs < other.endUs && other.startUs < endUs;

  TimeRange shift(int deltaUs) => TimeRange(startUs + deltaUs, endUs + deltaUs);

  @override
  bool operator ==(Object other) =>
      other is TimeRange && other.startUs == startUs && other.endUs == endUs;

  @override
  int get hashCode => Object.hash(startUs, endUs);

  @override
  String toString() => 'TimeRange($startUs, $endUs)';
}

/// `m:ss` / `h:mm:ss` clock string, with optional tenths: `0:12.3`.
String formatClock(int timeUs, {bool tenths = false}) {
  final negative = timeUs < 0;
  var us = timeUs.abs();
  final hours = us ~/ (3600 * usPerSecond);
  us -= hours * 3600 * usPerSecond;
  final minutes = us ~/ (60 * usPerSecond);
  us -= minutes * 60 * usPerSecond;
  final seconds = us ~/ usPerSecond;
  us -= seconds * usPerSecond;
  final buffer = StringBuffer(negative ? '-' : '');
  if (hours > 0) {
    buffer
      ..write(hours)
      ..write(':')
      ..write(minutes.toString().padLeft(2, '0'));
  } else {
    buffer.write(minutes.toString().padLeft(2, '0'));
  }
  buffer
    ..write(':')
    ..write(seconds.toString().padLeft(2, '0'));
  if (tenths) {
    buffer
      ..write('.')
      ..write(us ~/ 100000);
  }
  return buffer.toString();
}

/// SMPTE-style `hh:mm:ss:ff` timecode.
String formatTimecode(int timeUs, FrameRate rate) {
  final totalFrames = rate.frameAt(timeUs.abs());
  final fps = rate.fps.round();
  final frames = totalFrames % fps;
  final totalSeconds = totalFrames ~/ fps;
  final s = totalSeconds % 60;
  final m = (totalSeconds ~/ 60) % 60;
  final h = totalSeconds ~/ 3600;
  String two(int v) => v.toString().padLeft(2, '0');
  return '${timeUs < 0 ? '-' : ''}${two(h)}:${two(m)}:${two(s)}:${two(frames)}';
}
