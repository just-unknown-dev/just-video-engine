import 'dart:math' as math;

import '../ids.dart';
import '../model/animated.dart';
import '../model/clip.dart';
import '../model/project.dart';
import '../model/track.dart';
import 'commands.dart';
import 'placement.dart';

/// Quiet stretches in a clip's sound, from its waveform peaks.
abstract final class SilenceDetector {
  /// Source-time ranges inside `[startUs, endUs)` whose level stays below
  /// [thresholdDb] for at least [minSilenceUs]. Each range is shrunk by
  /// [keepUs] at both ends so word onsets and tails survive.
  ///
  /// [peaks] are 0..255 amplitudes at [peaksPerSecond].
  static List<(int, int)> find(
    List<int> peaks,
    int peaksPerSecond, {
    required int startUs,
    required int endUs,
    double thresholdDb = -38,
    int minSilenceUs = 600000,
    int keepUs = 120000,
  }) {
    final limit = math.pow(10, thresholdDb / 20) * 255;
    final perUs = peaksPerSecond / 1e6;
    final first = math.max(0, (startUs * perUs).floor());
    final last = math.min(peaks.length, (endUs * perUs).ceil());
    final out = <(int, int)>[];
    int? runStart;
    void close(int i) {
      final s = runStart;
      runStart = null;
      if (s == null) return;
      final a = (s / perUs).round() + keepUs;
      final b = (i / perUs).round() - keepUs;
      if (b - a >= minSilenceUs - 2 * keepUs && b > a) {
        out.add((math.max(a, startUs), math.min(b, endUs)));
      }
    }

    for (var i = first; i < last; i++) {
      if (peaks[i] <= limit) {
        runStart ??= i;
      } else {
        close(i);
      }
    }
    close(last);
    return out;
  }
}

/// Removes timeline ranges from a clip: it is split around each range and the
/// pieces inside are deleted; the track closes up behind them.
class CutRanges extends EditCommand {
  CutRanges(this.clipId, List<(int, int)> ranges)
    : ranges = List.unmodifiable(ranges);

  final String clipId;

  /// Timeline times.
  final List<(int, int)> ranges;

  @override
  String get label => 'Remove silences';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final minDur = Placement.minDurationUs(project);
    final sorted = [
      for (final (a, b) in ranges)
        if (b - a >= minDur)
          (math.max(a, ref.clip.startUs), math.min(b, ref.clip.endUs)),
    ]..sort((x, y) => y.$1.compareTo(x.$1));

    var p = project;
    final current = clipId;
    final remove = <String>{};
    // Latest range first, so the clip being cut always keeps its id and start.
    for (final (a, b) in sorted) {
      final clip = p.clipById(current);
      if (clip == null || b <= clip.startUs || a >= clip.endUs) continue;
      if (b < clip.endUs - minDur ~/ 2) {
        p = SplitClip(current, b).apply(p);
      }
      if (a <= clip.startUs + minDur ~/ 2) {
        // The range reaches the clip's start: drop what is left of it.
        if ((p.clipById(current)?.endUs ?? 0) <= b + minDur) {
          remove.add(current);
        }
        break;
      }
      final split = SplitClip(current, a);
      p = split.apply(p);
      if (p.clipById(split.rightId) != null) remove.add(split.rightId);
    }
    return remove.isEmpty ? p : DeleteClips(remove, ripple: true).apply(p);
  }
}

/// Splits a clip at several timeline times (scene cuts).
class SplitAtTimes extends EditCommand {
  SplitAtTimes(this.clipId, List<int> times) : times = List.unmodifiable(times);

  final String clipId;
  final List<int> times;

  @override
  String get label => 'Split at scenes';

  @override
  Project apply(Project project) {
    var p = project;
    // Latest first, so [clipId] stays the left-most piece.
    for (final t in [...times]..sort((a, b) => b.compareTo(a))) {
      p = SplitClip(clipId, t).apply(p);
    }
    return p;
  }
}

/// One caption on the timeline.
typedef CaptionCue = ({int startUs, int endUs, String text});

/// Adds captions as text clips on a new track above everything.
class AddCaptions extends EditCommand {
  AddCaptions(
    this.cues, {
    this.style = captionStyle,
    this.maxWords = 7,
    this.y = 0.62,
  });

  final List<CaptionCue> cues;
  final TextContent style;

  /// Longer phrases are split into chunks of at most this many words.
  final int maxWords;

  /// Vertical position (half-canvas units, positive is down).
  final double y;

  static const captionStyle = TextContent(
    fontSize: 0.045,
    strokeWidth: 0.14,
    shadow: true,
    animationIn: TextAnimation.none,
    animationOut: TextAnimation.none,
  );

  @override
  String get label => 'Add captions';

  /// Splits a phrase into chunks of up to [maxWords], timed by length.
  static List<CaptionCue> chunk(CaptionCue cue, int maxWords) {
    final words = cue.text
        .trim()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .toList();
    if (words.length <= maxWords) return [cue];
    final parts = <String>[];
    final count = (words.length / maxWords).ceil();
    final per = (words.length / count).ceil();
    for (var i = 0; i < words.length; i += per) {
      parts.add(words.sublist(i, math.min(words.length, i + per)).join(' '));
    }
    final total = parts.fold<int>(0, (s, p) => s + p.length);
    final out = <CaptionCue>[];
    var t = cue.startUs;
    for (var i = 0; i < parts.length; i++) {
      final end = i == parts.length - 1
          ? cue.endUs
          : t + ((cue.endUs - cue.startUs) * parts[i].length / total).round();
      out.add((startUs: t, endUs: end, text: parts[i]));
      t = end;
    }
    return out;
  }

  @override
  Project apply(Project project) {
    final chunks = [for (final c in cues) ...chunk(c, maxWords)]
      ..sort((a, b) => a.startUs.compareTo(b.startUs));
    final clips = <Clip>[];
    var lastEnd = 0;
    for (final c in chunks) {
      final start = math.max(c.startUs, lastEnd);
      final end = c.endUs;
      if (end - start < 150000 || c.text.trim().isEmpty) continue;
      clips.add(
        Clip(
          id: newId('c'),
          kind: ClipKind.text,
          name: c.text,
          startUs: start,
          durationUs: end - start,
          text: style.copyWith(text: c.text),
          transform: ClipTransform(fit: FitMode.none, y: AnimatedValue(y)),
        ),
      );
      lastEnd = end;
    }
    if (clips.isEmpty) return project;
    final p = Placement.ensureMainTrack(project);
    final (withTrack, track) = Placement.addTrack(p, TrackKind.video);
    return withTrack.updateTrack(
      track.id,
      (t) => t.copyWith(name: 'Captions', clips: clips),
    );
  }
}

/// Keeps a moving subject in frame when a clip is shown on a canvas of a
/// different shape: the clip fills the canvas and its offset follows the
/// subject (smoothed), never uncovering the canvas.
class ApplyReframe extends EditCommand {
  ApplyReframe(
    this.clipId,
    List<({int sourceUs, double x, double y})> subject, {
    this.smoothUs = 1200000,
  }) : subject = List.unmodifiable(subject);

  final String clipId;

  /// Subject centre over time (fractions of the displayed source frame).
  final List<({int sourceUs, double x, double y})> subject;
  final int smoothUs;

  @override
  String get label => 'Auto reframe';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final clip = ref.clip;
    final asset = project.assetOf(clip);
    if (asset == null || !asset.kind.isVisual || asset.displayWidth == 0) {
      return project;
    }
    final cw = project.settings.width.toDouble();
    final ch = project.settings.height.toDouble();
    final sw = asset.displayWidth * clip.crop.widthFactor;
    final sh = asset.displayHeight * clip.crop.heightFactor;
    final f = math.max(cw / sw, ch / sh);
    final w = sw * f;
    final h = sh * f;
    final maxX = (w - cw) / cw;
    final maxY = (h - ch) / ch;

    // Subject samples in clip-local time, inside the clip.
    final samples = <(int, double, double)>[];
    for (final s in subject) {
      final local = ((s.sourceUs - clip.sourceStartUs) / clip.speed).round();
      if (local < 0 || local > clip.durationUs) continue;
      samples.add((local, s.x, s.y));
    }
    samples.sort((a, b) => a.$1.compareTo(b.$1));

    double offset(double v, double size, double canvas, double max) =>
        (-(v - 0.5) * size / (canvas / 2)).clamp(-max, max);

    AnimatedValue track(
      double Function((int, double, double) s) pick,
      double size,
      double canvas,
      double max,
    ) {
      if (samples.isEmpty) return const AnimatedValue(0);
      // Moving average, then a keyframe about every half second.
      final keys = <Keyframe>[];
      var lastKey = -1 << 40;
      for (final s in samples) {
        if (s.$1 - lastKey < 450000 && s != samples.last) continue;
        final window = samples.where(
          (o) => (o.$1 - s.$1).abs() <= smoothUs ~/ 2,
        );
        final mean =
            window.fold<double>(0, (sum, o) => sum + pick(o)) / window.length;
        keys.add(
          Keyframe(
            s.$1,
            offset(mean, size, canvas, max),
            easing: Easing.easeInOut,
          ),
        );
        lastKey = s.$1;
      }
      return keys.length == 1
          ? AnimatedValue(keys.single.value)
          : AnimatedValue(keys.first.value, keys);
    }

    return project.updateClip(
      clipId,
      (c) => c.copyWith(
        transform: c.transform.copyWith(
          fit: FitMode.fill,
          scale: const AnimatedValue(1),
          rotation: const AnimatedValue(0),
          x: track((s) => s.$2, w, cw, maxX),
          y: track((s) => s.$3, h, ch, maxY),
        ),
      ),
    );
  }
}

/// Makes a clip follow a tracked path: x/y keyframes that keep its offset
/// from the tracked point at the first sample.
class FollowPath extends EditCommand {
  FollowPath(
    this.clipId,
    List<({int localUs, double x, double y, double confidence})> path,
  ) : path = List.unmodifiable(path);

  final String clipId;

  /// Clip-local times; positions as fractions of the canvas (y down).
  final List<({int localUs, double x, double y, double confidence})> path;

  @override
  String get label => 'Track motion';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final points = [
      for (final p in path)
        if (p.confidence >= 0.4 &&
            p.localUs >= 0 &&
            p.localUs <= ref.clip.durationUs)
          p,
    ];
    if (points.length < 2) return project;
    final t = ref.clip.transform;
    final first = points.first;
    final x0 = t.x.at(first.localUs);
    final y0 = t.y.at(first.localUs);
    final xs = <Keyframe>[];
    final ys = <Keyframe>[];
    double? lastX;
    double? lastY;
    for (final p in points) {
      final x = x0 + (p.x - first.x) * 2;
      final y = y0 + (p.y - first.y) * 2;
      final moved =
          lastX == null ||
          (x - lastX).abs() > 0.004 ||
          (y - lastY!).abs() > 0.004;
      if (!moved && p != points.last) continue;
      xs.add(Keyframe(p.localUs, x));
      ys.add(Keyframe(p.localUs, y));
      lastX = x;
      lastY = y;
    }
    return project.updateClip(
      clipId,
      (c) => c.copyWith(
        transform: c.transform.copyWith(
          x: AnimatedValue(xs.first.value, xs),
          y: AnimatedValue(ys.first.value, ys),
        ),
      ),
    );
  }
}
