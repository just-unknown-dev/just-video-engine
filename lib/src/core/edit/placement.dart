import '../ids.dart';
import '../model/animated.dart';
import '../model/clip.dart';
import '../model/media_asset.dart';
import '../model/project.dart';
import '../model/track.dart';

/// Low-level timeline helpers shared by the edit commands.
///
/// All of them are pure: they take values and return new values.
abstract final class Placement {
  /// Shortest clip the editor allows: one frame.
  static int minDurationUs(Project project) =>
      project.settings.frameRate.frameDurationUs;

  /// Moves [clip]'s in-point later by [deltaUs] (negative extends its head),
  /// keeping the source frames under the rest of the clip where they were.
  static Clip trimStart(Clip clip, int deltaUs) {
    if (deltaUs == 0) return clip;
    return clip
        .copyWith(
          startUs: clip.startUs + deltaUs,
          durationUs: clip.durationUs - deltaUs,
          sourceStartUs:
              clip.sourceStartUs +
              (deltaUs * clip.speed / clip.rampFactor).round(),
        )
        .mapAnimated((v) => v.shifted(-deltaUs));
  }

  static Clip withDuration(Clip clip, int durationUs) =>
      durationUs == clip.durationUs
      ? clip
      : clip.copyWith(durationUs: durationUs);

  /// Splits [clip] at timeline time [atUs] into two clips that play back
  /// exactly like the original. Returns `null` if [atUs] is not inside.
  static (Clip, Clip)? split(Clip clip, int atUs, {String? rightId}) {
    if (atUs <= clip.startUs || atUs >= clip.endUs) return null;
    final local = atUs - clip.startUs;
    final ramp = clip.speedRamp;
    final cutFraction = ramp?.sourceFractionAt(local / clip.durationUs) ?? 0;
    final left = clip
        .copyWith(
          durationUs: local,
          fadeOutUs: 0,
          speedRamp: ramp?.slice(0, cutFraction),
        )
        .mapAnimated((v) => v.sliced(0, local));
    final right = clip
        .copyWith(
          id: rightId ?? newId('c'),
          startUs: atUs,
          durationUs: clip.endUs - atUs,
          sourceStartUs: clip.sourceTimeAt(atUs),
          fadeInUs: 0,
          transitionIn: null,
          speedRamp: ramp?.slice(cutFraction, 1),
        )
        .mapAnimated((v) => v.sliced(local, clip.durationUs));
    return (left, right);
  }

  /// Places [clip] on a non-magnetic [track], cutting away whatever it covers.
  static Track overwrite(Track track, Clip clip) {
    final result = <Clip>[];
    for (final c in track.clips) {
      if (c.endUs <= clip.startUs || c.startUs >= clip.endUs) {
        result.add(c);
      } else if (c.startUs < clip.startUs && c.endUs > clip.endUs) {
        final (left, rest) = split(c, clip.startUs)!;
        result.add(left);
        result.add(trimStart(rest, clip.endUs - rest.startUs));
      } else if (c.startUs < clip.startUs) {
        result.add(withDuration(c, clip.startUs - c.startUs));
      } else if (c.endUs > clip.endUs) {
        result.add(trimStart(c, clip.endUs - c.startUs));
      }
      // Fully covered clips are dropped.
    }
    result.add(clip);
    return track.copyWith(clips: result);
  }

  /// Inserts [clip] into a magnetic [track] at the clip boundary closest to
  /// [atUs], then re-packs the track.
  static Track insertMagnetic(Track track, Clip clip, int atUs) {
    final clips = List<Clip>.of(track.clips);
    var index = clips.indexWhere((c) => atUs <= c.startUs + c.durationUs ~/ 2);
    if (index < 0) index = clips.length;
    clips.insert(index, clip);
    return track.copyWith(clips: packOrdered(clips));
  }

  /// Lays [ordered] clips end to end from zero (see [Track.packClips]).
  static List<Clip> packOrdered(List<Clip> ordered) => Track.packClips(ordered);

  /// Shifts every clip starting at or after [fromUs] by [deltaUs].
  static Track shiftFrom(
    Track track,
    int fromUs,
    int deltaUs, {
    String? exceptId,
  }) {
    if (deltaUs == 0) return track;
    return track.copyWith(
      clips: [
        for (final c in track.clips)
          c.id != exceptId && c.startUs >= fromUs
              ? c.copyWith(startUs: c.startUs + deltaUs)
              : c,
      ],
    );
  }

  /// Puts [clip] on [track] at its own start, honouring magnetic tracks.
  static Track place(Track track, Clip clip) => track.magnetic
      ? insertMagnetic(track, clip, clip.startUs)
      : overwrite(track, clip);

  static Track newTrack(TrackKind kind, {bool magnetic = false}) =>
      Track(id: newId('t'), kind: kind, magnetic: magnetic);

  /// Inserts a new track of [kind] into [project], directly after
  /// [nextToTrackId] when given (above it for video, below it for audio),
  /// otherwise on top of the video tracks or at the end of the audio tracks.
  static (Project, Track) addTrack(
    Project project,
    TrackKind kind, {
    String? nextToTrackId,
    bool magnetic = false,
  }) {
    final track = newTrack(kind, magnetic: magnetic);
    final tracks = List<Track>.of(project.tracks);
    var index = -1;
    if (nextToTrackId != null) {
      final ref = project.trackIndex(nextToTrackId);
      if (ref >= 0 && tracks[ref].kind == kind) index = ref + 1;
    }
    if (index < 0) {
      if (kind == TrackKind.video) {
        final lastVideo = tracks.lastIndexWhere(
          (t) => t.kind == TrackKind.video,
        );
        index = lastVideo + 1;
      } else {
        index = tracks.length;
      }
    }
    tracks.insert(index, track);
    return (project.copyWith(tracks: tracks), track);
  }

  /// First track of [kind] (excluding magnetic ones unless [allowMagnetic])
  /// that is free over `[startUs, endUs)`.
  static Track? freeTrack(
    Project project,
    TrackKind kind,
    int startUs,
    int endUs, {
    bool allowMagnetic = false,
    String? ignoreClipId,
  }) {
    for (final t in project.tracks) {
      if (t.kind != kind || t.locked) continue;
      if (t.magnetic && !allowMagnetic) continue;
      if (t.isFree(startUs, endUs, ignoreClipId: ignoreClipId)) return t;
    }
    return null;
  }

  /// Drops the given tracks if they became empty, keeping the main track.
  static Project pruneEmpty(Project project, Iterable<String> trackIds) {
    final ids = trackIds.toSet();
    final main = project.mainTrack?.id;
    final kept = [
      for (final t in project.tracks)
        if (!(ids.contains(t.id) && t.isEmpty && t.id != main)) t,
    ];
    return kept.length == project.tracks.length
        ? project
        : project.copyWith(tracks: kept);
  }

  /// Makes sure the project has a magnetic main video track.
  static Project ensureMainTrack(Project project) {
    if (project.mainTrack != null) return project;
    return project.copyWith(
      tracks: [newTrack(TrackKind.video, magnetic: true), ...project.tracks],
    );
  }

  /// Longest timeline duration [clip] may have given its source.
  static int maxDurationUs(Clip clip, MediaAsset? asset) {
    if (asset == null || asset.isStill || asset.durationUs <= 0) {
      return 1 << 40;
    }
    return ((asset.durationUs - clip.sourceStartUs) *
            clip.rampFactor /
            clip.speed)
        .floor();
  }

  /// How far the head of [clip] may be extended (as a positive amount).
  static int maxHeadExtensionUs(Clip clip, MediaAsset? asset) {
    if (asset == null || asset.isStill) return 1 << 40;
    return (clip.sourceStartUs * clip.rampFactor / clip.speed).floor();
  }

  static Clip clipForAsset(
    MediaAsset asset, {
    required String id,
    required int startUs,
    required int stillDurationUs,
  }) => Clip(
    id: id,
    assetId: asset.id,
    name: asset.name,
    startUs: startUs,
    durationUs: asset.isStill || asset.durationUs <= 0
        ? stillDurationUs
        : asset.durationUs,
    volume: const AnimatedValue(1),
  );
}
