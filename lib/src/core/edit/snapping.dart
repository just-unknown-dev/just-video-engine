import '../model/project.dart';

/// Times a dragged edge can snap to: clip edges, markers, the playhead and
/// zero.
class SnapTargets {
  SnapTargets._(this._times);

  factory SnapTargets.of(
    Project project, {
    Set<String> excludeClipIds = const {},
    int? playheadUs,
  }) {
    final times = <int>{0};
    for (final clip in project.allClips) {
      if (excludeClipIds.contains(clip.id)) continue;
      times
        ..add(clip.startUs)
        ..add(clip.endUs);
    }
    for (final m in project.markers) {
      times.add(m.timeUs);
    }
    if (playheadUs != null) times.add(playheadUs);
    return SnapTargets._(times.toList()..sort());
  }

  final List<int> _times;

  List<int> get times => _times;

  /// Nearest target within [thresholdUs] of [timeUs], or `null`.
  int? snap(int timeUs, int thresholdUs) {
    if (_times.isEmpty) return null;
    var lo = 0;
    var hi = _times.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      if (_times[mid] < timeUs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    int? best;
    for (final i in [lo - 1, lo]) {
      if (i < 0 || i >= _times.length) continue;
      final d = (_times[i] - timeUs).abs();
      if (d <= thresholdUs && (best == null || d < (best - timeUs).abs())) {
        best = _times[i];
      }
    }
    return best;
  }

  /// Snaps a span of [durationUs] starting at [startUs] by whichever of its
  /// edges is closest to a target. Returns the adjusted start and the time
  /// that was snapped to.
  ({int startUs, int? snappedTo}) snapSpan(
    int startUs,
    int durationUs,
    int thresholdUs,
  ) {
    final head = snap(startUs, thresholdUs);
    final tail = snap(startUs + durationUs, thresholdUs);
    if (head == null && tail == null) {
      return (startUs: startUs, snappedTo: null);
    }
    final headDist = head == null ? 1 << 62 : (head - startUs).abs();
    final tailDist = tail == null
        ? 1 << 62
        : (tail - (startUs + durationUs)).abs();
    return headDist <= tailDist
        ? (startUs: head!, snappedTo: head)
        : (startUs: tail! - durationUs, snappedTo: tail);
  }
}
