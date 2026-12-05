import 'dart:math' as math;

import 'package:just_video_core/just_video_core.dart';

/// Placement of a layer for one frame, in model units: [x]/[y] in
/// half-canvas units (y down), [rotation] clockwise degrees.
class Pose {
  Pose(this.x, this.y, this.scale, this.rotation, this.alpha);

  double x;
  double y;
  double scale;
  double rotation;
  double alpha;

  /// [segment]'s transform and transitions at timeline time [timeUs].
  static Pose of(RenderSegment segment, int timeUs) {
    final local = timeUs - segment.startUs;
    final t = segment.transform;
    final pose = Pose(t.x.at(local), t.y.at(local), t.scale.at(local), t.rotation.at(local), t.opacity.at(local));
    final tin = segment.transitionIn;
    if (tin != null && local < tin.durationUs) Transitions.apply(tin, local / tin.durationUs, true, pose);
    final tout = segment.transitionOut;
    if (tout != null) {
      final start = segment.durationUs - tout.durationUs;
      if (local >= start) Transitions.apply(tout, (local - start) / tout.durationUs, false, pose);
    }
    return pose;
  }
}

/// Transition animations, applied to both overlapping segments. A port of the
/// Android engine's `Transitions`; keep the two in step.
abstract final class Transitions {
  static double _smooth(double p) => p * p * (3 - 2 * p);

  static void apply(RenderTransition t, double progress, bool incoming, Pose pose) {
    final p = progress.clamp(0.0, 1.0);
    final e = _smooth(p);
    switch (t.type) {
      case 'dissolve':
        if (t.onTop) pose.alpha *= incoming ? p : 1 - p;
      case 'dipBlack':
        pose.alpha *= incoming ? ((p - 0.5) * 2).clamp(0.0, 1.0) : (1 - p * 2).clamp(0.0, 1.0);
      case 'pushLeft':
        pose.x += incoming ? 2 * (1 - e) : -2 * e;
      case 'pushRight':
        pose.x += incoming ? -2 * (1 - e) : 2 * e;
      case 'pushUp':
        pose.y += incoming ? 2 * (1 - e) : -2 * e;
      case 'pushDown':
        pose.y += incoming ? -2 * (1 - e) : 2 * e;
      case 'zoomIn':
        pose.scale *= incoming ? 0.6 + 0.4 * e : 1 + 0.6 * e;
        if (t.onTop) pose.alpha *= incoming ? p : 1 - p;
      case 'zoomOut':
        pose.scale *= incoming ? 1.5 - 0.5 * e : 1 - 0.5 * e;
        if (t.onTop) pose.alpha *= incoming ? p : 1 - p;
      case 'spin':
        pose.rotation += incoming ? -180 * (1 - e) : 180 * e;
        pose.scale *= incoming ? 0.3 + 0.7 * e : 1 - 0.7 * e;
        if (t.onTop) pose.alpha *= incoming ? p : 1 - p;
      case 'text.fade':
        pose.alpha *= incoming ? p : 1 - p;
      case 'text.slideUp':
        _slide(pose, incoming, p, e, 0, 0.25);
      case 'text.slideDown':
        _slide(pose, incoming, p, e, 0, -0.25);
      case 'text.slideLeft':
        _slide(pose, incoming, p, e, 0.35, 0);
      case 'text.slideRight':
        _slide(pose, incoming, p, e, -0.35, 0);
      case 'text.pop':
        pose.scale *= incoming ? _backOut(p) : 1 - 0.4 * e;
        pose.alpha *= incoming ? (p * 3).clamp(0.0, 1.0) : 1 - p;
      case 'text.zoom':
        pose.scale *= incoming ? 0.3 + 0.7 * e : 1 + 0.5 * e;
        pose.alpha *= incoming ? p : 1 - p;
      case 'text.spin':
        pose.rotation += incoming ? -90 * (1 - e) : 90 * e;
        pose.scale *= incoming ? 0.5 + 0.5 * e : 1 - 0.5 * e;
        pose.alpha *= incoming ? p : 1 - p;
    }
  }

  /// Entrance moves from (dx, dy) to place; exit moves on beyond it.
  static void _slide(Pose pose, bool incoming, double p, double e, double dx, double dy) {
    final k = incoming ? 1 - e : -e;
    pose.x += dx * k;
    pose.y += dy * k;
    pose.alpha *= incoming ? p : 1 - p;
  }

  static double _backOut(double p) {
    const c1 = 1.70158;
    const c3 = c1 + 1;
    final x = p - 1;
    return 1 + c3 * x * x * x + c1 * x * x;
  }
}

/// Audio gain of [segment] at segment-local time [localUs]: volume keyframes,
/// fades and equal-power transition crossfades (as on Android).
double segmentGain(RenderSegment segment, int localUs) {
  var gain = segment.volume.at(localUs);
  if (segment.fadeInUs > 0 && localUs < segment.fadeInUs) gain *= localUs / segment.fadeInUs;
  final fadeOutStart = segment.durationUs - segment.fadeOutUs;
  if (segment.fadeOutUs > 0 && localUs > fadeOutStart) {
    gain *= (segment.durationUs - localUs).clamp(0, segment.fadeOutUs) / segment.fadeOutUs;
  }
  final tin = segment.transitionIn;
  if (tin != null && localUs < tin.durationUs) gain *= _sinQuarter(localUs / tin.durationUs);
  final tout = segment.transitionOut;
  if (tout != null) {
    final start = segment.durationUs - tout.durationUs;
    if (localUs > start) gain *= _sinQuarter(1 - (localUs - start) / tout.durationUs);
  }
  return gain.clamp(0.0, 4.0);
}

double _sinQuarter(double x) => math.sin(x.clamp(0.0, 1.0) * math.pi / 2);
