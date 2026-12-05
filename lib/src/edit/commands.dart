import '../ids.dart';
import '../model/clip.dart';
import '../model/media_asset.dart';
import '../model/project.dart';
import '../model/track.dart';
import '../time.dart';
import 'placement.dart';

/// A single undoable change: a pure function from one project to the next.
///
/// Commands return the input project unchanged when they cannot apply (for
/// example a clip that no longer exists), and the history ignores those.
abstract class EditCommand {
  const EditCommand();

  /// Short, user-facing name shown in "Undo …".
  String get label;

  Project apply(Project project);
}

/// Several commands applied as one undo step.
class BatchEdit extends EditCommand {
  const BatchEdit(this.label, this.commands);

  @override
  final String label;
  final List<EditCommand> commands;

  @override
  Project apply(Project project) =>
      commands.fold(project, (p, command) => command.apply(p));
}

/// Adds [assets] to the pool and places them on the timeline at [atUs].
///
/// Visual media goes on the magnetic main track (or onto a free overlay
/// track when [asOverlay] is set); audio goes on the first free audio track.
class AddMedia extends EditCommand {
  AddMedia(
    this.assets, {
    required this.atUs,
    this.asOverlay = false,
    this.stillDurationUs = 3 * usPerSecond,
  }) : clipIds = [for (final _ in assets) newId('c')];

  final List<MediaAsset> assets;
  final int atUs;
  final bool asOverlay;
  final int stillDurationUs;

  /// Ids the created clips will get, so callers can select them.
  final List<String> clipIds;

  @override
  String get label =>
      assets.length == 1 ? 'Add media' : 'Add ${assets.length} items';

  @override
  Project apply(Project project) {
    var p = Placement.ensureMainTrack(
      project.copyWith(
        assets: {...project.assets, for (final a in assets) a.id: a},
      ),
    );
    var cursor = atUs < 0 ? 0 : atUs;
    for (var i = 0; i < assets.length; i++) {
      final asset = assets[i];
      final clip = Placement.clipForAsset(
        asset,
        id: clipIds[i],
        startUs: cursor,
        stillDurationUs: stillDurationUs,
      );
      if (asset.kind.isVisual && !asOverlay && !p.mainTrack!.locked) {
        final main = p.mainTrack!;
        final placed = Placement.place(main, clip);
        p = p.updateTrack(main.id, (_) => placed);
        cursor = placed.clips.firstWhere((c) => c.id == clip.id).endUs;
      } else {
        final kind = asset.kind.isVisual ? TrackKind.video : TrackKind.audio;
        var track = Placement.freeTrack(p, kind, clip.startUs, clip.endUs);
        if (track == null) {
          final (next, created) = Placement.addTrack(p, kind);
          p = next;
          track = created;
        }
        p = p.updateTrack(track.id, (t) => Placement.place(t, clip));
        cursor = clip.endUs;
      }
    }
    return p;
  }
}

/// Moves a clip to [startUs] on [toTrackId].
///
/// A `null` [toTrackId] creates a new track of the right kind. When the
/// destination is occupied the clip either cuts into what is there
/// ([overwrite]) or lands on a new track next to it.
class MoveClip extends EditCommand {
  const MoveClip(
    this.clipId, {
    required this.toTrackId,
    required this.startUs,
    this.overwrite = false,
  });

  final String clipId;
  final String? toTrackId;
  final int startUs;
  final bool overwrite;

  @override
  String get label => 'Move clip';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final kind = ref.track.kind;

    var target = toTrackId == null ? null : project.trackById(toTrackId!);
    if (target != null && (target.kind != kind || target.locked)) {
      return project;
    }

    // Lift the clip out of its track.
    var p = project.updateTrack(ref.track.id, (t) {
      final rest = t.copyWith(
        clips: [
          for (final c in t.clips)
            if (c.id != clipId) c,
        ],
      );
      return t.magnetic ? rest.packed() : rest;
    });

    final clip = ref.clip.copyWith(startUs: startUs < 0 ? 0 : startUs);
    if (target == null) {
      // The "new track" drop zone: top of the video stack / end of audio.
      final (next, created) = Placement.addTrack(p, kind);
      p = next;
      target = created;
    } else {
      target = p.trackById(target.id)!;
    }

    if (!target.magnetic &&
        !overwrite &&
        !target.isFree(clip.startUs, clip.endUs)) {
      final (next, created) = Placement.addTrack(
        p,
        kind,
        nextToTrackId: target.id,
      );
      p = next;
      target = created;
    }

    p = p.updateTrack(target.id, (t) => Placement.place(t, clip));
    return Placement.pruneEmpty(p, [ref.track.id]);
  }
}

enum TrimEdge { start, end }

/// Moves one edge of a clip to timeline time [toUs], clamped to the source
/// media and (on non-magnetic tracks without [ripple]) to its neighbours.
class TrimClip extends EditCommand {
  const TrimClip(this.clipId, this.edge, this.toUs, {this.ripple = false});

  final String clipId;
  final TrimEdge edge;
  final int toUs;
  final bool ripple;

  @override
  String get label => 'Trim clip';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final track = ref.track;
    final clip = ref.clip;
    final asset = project.assetOf(clip);
    final minDur = Placement.minDurationUs(project);
    final magnetic = track.magnetic;
    final prev = ref.clipIndex > 0 ? track.clips[ref.clipIndex - 1] : null;
    final next = ref.clipIndex + 1 < track.clips.length
        ? track.clips[ref.clipIndex + 1]
        : null;

    if (edge == TrimEdge.start) {
      var lo = clip.startUs - Placement.maxHeadExtensionUs(clip, asset);
      if (!magnetic && !ripple) {
        final floor = prev?.endUs ?? 0;
        if (lo < floor) lo = floor;
      }
      final hi = clip.endUs - minDur;
      if (hi < lo) return project;
      final newStart = toUs.clamp(lo, hi);
      final delta = newStart - clip.startUs;
      if (delta == 0) return project;
      var trimmed = Placement.trimStart(clip, delta);
      return project.updateTrack(track.id, (t) {
        var clips = [for (final c in t.clips) c.id == clipId ? trimmed : c];
        if (magnetic) return t.copyWith(clips: Placement.packOrdered(clips));
        if (!ripple) return t.copyWith(clips: clips);
        // Ripple: the clip keeps its start, everything after moves.
        trimmed = trimmed.copyWith(startUs: clip.startUs);
        clips = [
          for (final c in t.clips)
            if (c.id == clipId)
              trimmed
            else if (c.startUs >= clip.endUs)
              c.copyWith(startUs: c.startUs - delta)
            else
              c,
        ];
        return t.copyWith(clips: clips);
      });
    }

    var hi = clip.startUs + Placement.maxDurationUs(clip, asset);
    if (!magnetic && !ripple && next != null && next.startUs < hi) {
      hi = next.startUs;
    }
    final lo = clip.startUs + minDur;
    final newEnd = toUs.clamp(lo, hi < lo ? lo : hi);
    final delta = newEnd - clip.endUs;
    if (delta == 0) return project;
    final trimmed = Placement.withDuration(clip, clip.durationUs + delta);
    return project.updateTrack(track.id, (t) {
      final clips = [for (final c in t.clips) c.id == clipId ? trimmed : c];
      if (magnetic) return t.copyWith(clips: Placement.packOrdered(clips));
      final updated = t.copyWith(clips: clips);
      return ripple
          ? Placement.shiftFrom(updated, clip.endUs, delta, exceptId: clipId)
          : updated;
    });
  }
}

/// Splits one clip at [atUs].
class SplitClip extends EditCommand {
  SplitClip(this.clipId, this.atUs) : rightId = newId('c');

  final String clipId;
  final int atUs;

  /// Id of the new right-hand clip.
  final String rightId;

  @override
  String get label => 'Split';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final minDur = Placement.minDurationUs(project);
    final at = project.settings.frameRate.snap(atUs);
    if (at - ref.clip.startUs < minDur || ref.clip.endUs - at < minDur) {
      return project;
    }
    final parts = Placement.split(ref.clip, at, rightId: rightId);
    if (parts == null) return project;
    return project.updateTrack(ref.track.id, (t) {
      final clips = List<Clip>.of(t.clips)
        ..removeAt(ref.clipIndex)
        ..insertAll(ref.clipIndex, [parts.$1, parts.$2]);
      return t.copyWith(clips: clips);
    });
  }
}

/// Splits every clip under [atUs] on unlocked tracks, or only [clipIds].
class SplitAtTime extends EditCommand {
  const SplitAtTime(this.atUs, {this.clipIds});

  final int atUs;
  final Set<String>? clipIds;

  @override
  String get label => 'Split';

  @override
  Project apply(Project project) {
    var p = project;
    for (final track in project.tracks) {
      if (track.locked) continue;
      final clip = track.clipAt(atUs);
      if (clip == null) continue;
      if (clipIds != null && !clipIds!.contains(clip.id)) continue;
      p = SplitClip(clip.id, atUs).apply(p);
    }
    return p;
  }
}

/// Removes clips. With [ripple], later clips on the same track close the gap.
class DeleteClips extends EditCommand {
  const DeleteClips(this.clipIds, {this.ripple = false});

  final Set<String> clipIds;
  final bool ripple;

  @override
  String get label => clipIds.length == 1 ? 'Delete clip' : 'Delete clips';

  @override
  Project apply(Project project) {
    final touched = <String>{};
    final tracks = <Track>[];
    for (final t in project.tracks) {
      if (t.locked || !t.clips.any((c) => clipIds.contains(c.id))) {
        tracks.add(t);
        continue;
      }
      touched.add(t.id);
      if (t.magnetic) {
        tracks.add(
          t.copyWith(
            clips: Placement.packOrdered([
              for (final c in t.clips)
                if (!clipIds.contains(c.id)) c,
            ]),
          ),
        );
        continue;
      }
      var removedBefore = 0;
      final kept = <Clip>[];
      for (final c in t.clips) {
        if (clipIds.contains(c.id)) {
          if (ripple) removedBefore += c.durationUs;
        } else {
          kept.add(
            removedBefore == 0
                ? c
                : c.copyWith(startUs: c.startUs - removedBefore),
          );
        }
      }
      tracks.add(t.copyWith(clips: kept));
    }
    if (touched.isEmpty) return project;
    return Placement.pruneEmpty(project.copyWith(tracks: tracks), touched);
  }
}

/// Places a copy of a clip right after it.
class DuplicateClip extends EditCommand {
  DuplicateClip(this.clipId) : copyId = newId('c');

  final String clipId;
  final String copyId;

  @override
  String get label => 'Duplicate';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final copy = ref.clip.copyWith(id: copyId, startUs: ref.clip.endUs);
    final track = ref.track;
    if (track.magnetic) {
      final clips = List<Clip>.of(track.clips)..insert(ref.clipIndex + 1, copy);
      return project.updateTrack(
        track.id,
        (t) => t.copyWith(clips: Placement.packOrdered(clips)),
      );
    }
    if (track.isFree(copy.startUs, copy.endUs)) {
      return project.updateTrack(
        track.id,
        (t) => t.copyWith(clips: [...t.clips, copy]),
      );
    }
    final (p, created) = Placement.addTrack(
      project,
      track.kind,
      nextToTrackId: track.id,
    );
    return p.updateTrack(created.id, (t) => t.copyWith(clips: [copy]));
  }
}

/// Changes playback speed, keeping the same source range. Later clips on the
/// track move to make room (or close up) as the clip's length changes.
class SetClipSpeed extends EditCommand {
  const SetClipSpeed(this.clipId, this.speed);

  static const double minSpeed = 0.1;
  static const double maxSpeed = 100;

  final String clipId;
  final double speed;

  @override
  String get label => 'Speed';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final clip = ref.clip;
    final asset = project.assetOf(clip);
    if (asset != null && asset.isStill) return project;
    final newSpeed = speed.clamp(minSpeed, maxSpeed).toDouble();
    if (newSpeed == clip.speed) return project;
    final minDur = Placement.minDurationUs(project);
    var newDuration = (clip.sourceDurationUs * clip.rampFactor / newSpeed)
        .round();
    if (newDuration < minDur) newDuration = minDur;
    final factor = clip.speed / newSpeed;
    final updated = clip
        .copyWith(speed: newSpeed, durationUs: newDuration)
        .mapAnimated((v) => v.scaledTime(factor));
    final delta = newDuration - clip.durationUs;
    return project.updateTrack(ref.track.id, (t) {
      final clips = [for (final c in t.clips) c.id == clipId ? updated : c];
      if (t.magnetic) return t.copyWith(clips: Placement.packOrdered(clips));
      return Placement.shiftFrom(
        t.copyWith(clips: clips),
        clip.endUs,
        delta,
        exceptId: clipId,
      );
    });
  }
}

/// Generic property change on one clip (volume, transform, effects, …).
///
/// Timing fields must not be changed through this command; use the dedicated
/// commands so tracks stay consistent.
class UpdateClip extends EditCommand {
  const UpdateClip(this.clipId, this.update, {this.label = 'Edit clip'});

  final String clipId;
  final Clip Function(Clip clip) update;

  @override
  final String label;

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final updated = update(ref.clip);
    if (identical(updated, ref.clip)) return project;
    return project.updateClip(
      clipId,
      (_) => updated.copyWith(
        startUs: ref.clip.startUs,
        durationUs: ref.clip.durationUs,
      ),
    );
  }
}

class AddTrack extends EditCommand {
  const AddTrack(this.kind);

  final TrackKind kind;

  @override
  String get label => 'Add track';

  @override
  Project apply(Project project) => Placement.addTrack(project, kind).$1;
}

class DeleteTrack extends EditCommand {
  const DeleteTrack(this.trackId);

  final String trackId;

  @override
  String get label => 'Delete track';

  @override
  Project apply(Project project) {
    if (project.trackById(trackId) == null) return project;
    return Placement.ensureMainTrack(
      project.copyWith(
        tracks: [
          for (final t in project.tracks)
            if (t.id != trackId) t,
        ],
      ),
    );
  }
}

/// Track flags such as mute, hide, lock or volume.
class UpdateTrack extends EditCommand {
  const UpdateTrack(this.trackId, this.update, {this.label = 'Edit track'});

  final String trackId;
  final Track Function(Track track) update;

  @override
  final String label;

  @override
  Project apply(Project project) {
    final track = project.trackById(trackId);
    if (track == null) return project;
    final updated = update(track);
    if (identical(updated, track)) return project;
    return project.updateTrack(
      trackId,
      (_) => updated.magnetic ? updated.packed() : updated,
    );
  }
}

class UpdateSettings extends EditCommand {
  const UpdateSettings(this.settings, {this.label = 'Project settings'});

  final ProjectSettings settings;

  @override
  final String label;

  @override
  Project apply(Project project) => project.copyWith(settings: settings);
}

class RenameProject extends EditCommand {
  const RenameProject(this.name);

  final String name;

  @override
  String get label => 'Rename project';

  @override
  Project apply(Project project) => name.trim().isEmpty || name == project.name
      ? project
      : project.copyWith(name: name.trim());
}

class AddMarker extends EditCommand {
  AddMarker(this.timeUs, {this.label = ''}) : markerId = newId('m');

  final int timeUs;
  @override
  final String label;
  final String markerId;

  @override
  Project apply(Project project) => project.copyWith(
    markers: [
      ...project.markers,
      Marker(id: markerId, timeUs: timeUs, label: label),
    ]..sort((a, b) => a.timeUs.compareTo(b.timeUs)),
  );
}

class RemoveMarker extends EditCommand {
  const RemoveMarker(this.markerId);

  final String markerId;

  @override
  String get label => 'Remove marker';

  @override
  Project apply(Project project) => project.copyWith(
    markers: [
      for (final m in project.markers)
        if (m.id != markerId) m,
    ],
  );
}
