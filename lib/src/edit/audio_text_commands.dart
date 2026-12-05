import 'dart:math' as math;

import '../ids.dart';
import '../model/animated.dart';
import '../model/clip.dart';
import '../model/project.dart';
import '../model/track.dart';
import '../time.dart';
import 'commands.dart';
import 'placement.dart';

/// Adds a text or sticker clip at [atUs] on a free overlay track.
class AddGraphic extends EditCommand {
  AddGraphic.text(
    TextContent this.text, {
    required this.atUs,
    this.durationUs = 3 * usPerSecond,
  }) : sticker = null,
       adjustment = false,
       clipId = newId('c');

  AddGraphic.sticker(
    StickerContent this.sticker, {
    required this.atUs,
    this.durationUs = 3 * usPerSecond,
  }) : text = null,
       adjustment = false,
       clipId = newId('c');

  /// An adjustment layer: its effects grade everything beneath it.
  AddGraphic.adjustment({required this.atUs, this.durationUs = 3 * usPerSecond})
    : text = null,
      sticker = null,
      adjustment = true,
      clipId = newId('c');

  final TextContent? text;
  final StickerContent? sticker;
  final bool adjustment;
  final int atUs;
  final int durationUs;
  final String clipId;

  @override
  String get label => adjustment
      ? 'Add adjustment layer'
      : text != null
      ? 'Add text'
      : 'Add sticker';

  @override
  Project apply(Project project) {
    final start = math.max(0, atUs);
    final clip = adjustment
        ? Clip(
            id: clipId,
            kind: ClipKind.adjustment,
            name: 'Adjustment',
            startUs: start,
            durationUs: durationUs,
          )
        : Clip(
            id: clipId,
            kind: text != null ? ClipKind.text : ClipKind.sticker,
            name: text?.text ?? sticker!.value,
            startUs: start,
            durationUs: durationUs,
            text: text,
            sticker: sticker,
            transform: ClipTransform(
              fit: FitMode.none,
              // Stickers start a little above centre so they don't cover the subject.
              y: AnimatedValue(sticker != null ? -0.3 : 0),
            ),
          );
    var p = Placement.ensureMainTrack(project);
    var track = Placement.freeTrack(
      p,
      TrackKind.video,
      clip.startUs,
      clip.endUs,
    );
    if (track == null) {
      final (next, created) = Placement.addTrack(p, TrackKind.video);
      p = next;
      track = created;
    }
    return p.updateTrack(track.id, (t) => Placement.place(t, clip));
  }
}

/// Lowers [musicTrackId]'s volume wherever other sound plays (speech,
/// voice-over, clip audio): "auto ducking".
///
/// Writes volume keyframes on the music clips; ramps take [rampUs] and the
/// music drops to [duckTo] of its level.
class AutoDuck extends EditCommand {
  const AutoDuck(this.musicTrackId, {this.duckTo = 0.25, this.rampUs = 300000});

  final String musicTrackId;
  final double duckTo;
  final int rampUs;

  @override
  String get label => 'Auto duck';

  @override
  Project apply(Project project) {
    final music = project.trackById(musicTrackId);
    if (music == null || music.locked) return project;

    // Merged time ranges where anything else is audible.
    final ranges = <(int, int)>[];
    for (final track in project.tracks) {
      if (track.id == musicTrackId || track.muted) continue;
      for (final clip in track.clips) {
        final asset = project.assetOf(clip);
        if (asset == null || !asset.hasAudio || clip.muted) continue;
        ranges.add((clip.startUs, clip.endUs));
      }
    }
    if (ranges.isEmpty) return project;
    ranges.sort((a, b) => a.$1.compareTo(b.$1));
    final merged = <(int, int)>[ranges.first];
    for (final r in ranges.skip(1)) {
      final last = merged.last;
      if (r.$1 <= last.$2 + rampUs * 2) {
        merged[merged.length - 1] = (last.$1, math.max(last.$2, r.$2));
      } else {
        merged.add(r);
      }
    }

    return project.updateTrack(
      musicTrackId,
      (t) =>
          t.copyWith(clips: [for (final clip in t.clips) _duck(clip, merged)]),
    );
  }

  Clip _duck(Clip clip, List<(int, int)> ranges) {
    final base = clip.volume.isAnimated
        ? clip.volume.keyframes.first.value
        : clip.volume.value;
    final low = base * duckTo;
    final keys = <Keyframe>[];
    void key(int timelineUs, double value) {
      final local = (timelineUs - clip.startUs).clamp(0, clip.durationUs);
      keys.removeWhere((k) => k.timeUs == local);
      keys.add(Keyframe(local, value));
    }

    for (final (start, end) in ranges) {
      if (end <= clip.startUs || start >= clip.endUs) continue;
      key(start - rampUs, base);
      key(start, low);
      key(end, low);
      key(end + rampUs, base);
    }
    if (keys.isEmpty) return clip;
    keys.sort((a, b) => a.timeUs.compareTo(b.timeUs));
    return clip.copyWith(volume: AnimatedValue(base, List.unmodifiable(keys)));
  }
}

/// Adds markers at [timesUs] (e.g. detected beats), skipping duplicates.
class AddMarkers extends EditCommand {
  const AddMarkers(
    this.timesUs, {
    this.label = 'Add markers',
    this.markerLabel = '',
  });

  final List<int> timesUs;
  @override
  final String label;
  final String markerLabel;

  @override
  Project apply(Project project) {
    final existing = {for (final m in project.markers) m.timeUs};
    final added = [
      for (final t in timesUs)
        if (!existing.contains(t))
          Marker(id: newId('m'), timeUs: t, label: markerLabel),
    ];
    if (added.isEmpty) return project;
    return project.copyWith(
      markers: [...project.markers, ...added]
        ..sort((a, b) => a.timeUs.compareTo(b.timeUs)),
    );
  }
}

/// Removes all markers.
class ClearMarkers extends EditCommand {
  const ClearMarkers();

  @override
  String get label => 'Clear markers';

  @override
  Project apply(Project project) =>
      project.markers.isEmpty ? project : project.copyWith(markers: const []);
}
