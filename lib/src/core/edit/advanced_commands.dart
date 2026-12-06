import '../ids.dart';
import '../model/clip.dart';
import '../model/media_asset.dart';
import '../model/project.dart';
import '../model/track.dart';
import '../time.dart';
import 'commands.dart';
import 'placement.dart';

/// Sets (or clears, with `null`) the transition into a main-track clip.
///
/// With [applyToAll] every cut on that track gets the same transition.
class SetTransition extends EditCommand {
  const SetTransition(this.clipId, this.transition, {this.applyToAll = false});

  final String clipId;
  final Transition? transition;
  final bool applyToAll;

  @override
  String get label => transition == null ? 'Remove transition' : 'Transition';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked || !ref.track.magnetic) return project;
    if (!applyToAll && ref.clipIndex == 0) return project;
    return project.updateTrack(ref.track.id, (t) {
      final clips = [
        for (var i = 0; i < t.clips.length; i++)
          if (i > 0 && (applyToAll || t.clips[i].id == clipId))
            t.clips[i].copyWith(transitionIn: transition)
          else
            t.clips[i],
      ];
      return t.copyWith(clips: Placement.packOrdered(clips));
    });
  }
}

/// Applies (or clears) a speed ramp, keeping the same source range.
class SetSpeedRamp extends EditCommand {
  const SetSpeedRamp(this.clipId, this.ramp);

  final String clipId;
  final SpeedRamp? ramp;

  @override
  String get label => ramp == null ? 'Remove speed curve' : 'Speed curve';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final clip = ref.clip;
    final asset = project.assetOf(clip);
    if (asset == null || asset.isStill) return project;
    final source = clip.sourceDurationUs;
    final updated = clip.copyWith(speedRamp: ramp);
    final newDuration = updated
        .timelineDurationFor(source)
        .clamp(Placement.minDurationUs(project), 1 << 40);
    final scaled = updated
        .copyWith(durationUs: newDuration)
        .mapAnimated((v) => v.scaledTime(newDuration / clip.durationUs));
    final delta = newDuration - clip.durationUs;
    return project.updateTrack(ref.track.id, (t) {
      final clips = [for (final c in t.clips) c.id == clipId ? scaled : c];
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

/// Copies a video clip's sound onto an audio track and mutes the original.
class DetachAudio extends EditCommand {
  DetachAudio(this.clipId) : audioClipId = newId('c');

  final String clipId;
  final String audioClipId;

  @override
  String get label => 'Detach audio';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked || ref.track.kind != TrackKind.video) {
      return project;
    }
    final clip = ref.clip;
    final asset = project.assetOf(clip);
    if (asset == null || !asset.hasAudio || clip.muted) return project;
    final audio = Clip(
      id: audioClipId,
      assetId: clip.assetId,
      name: '${clip.name.isEmpty ? asset.name : clip.name} (audio)',
      startUs: clip.startUs,
      durationUs: clip.durationUs,
      sourceStartUs: clip.sourceStartUs,
      speed: clip.speed,
      speedRamp: clip.speedRamp,
      volume: clip.volume,
      fadeInUs: clip.fadeInUs,
      fadeOutUs: clip.fadeOutUs,
    );
    var p = project.updateClip(clipId, (c) => c.copyWith(muted: true));
    var track = Placement.freeTrack(
      p,
      TrackKind.audio,
      audio.startUs,
      audio.endUs,
    );
    if (track == null) {
      final (next, created) = Placement.addTrack(p, TrackKind.audio);
      p = next;
      track = created;
    }
    return p.updateTrack(track.id, (t) => Placement.place(t, audio));
  }
}

/// Moves which part of the source a clip shows, without moving the clip.
class SlipClip extends EditCommand {
  const SlipClip(this.clipId, this.sourceStartUs);

  final String clipId;
  final int sourceStartUs;

  @override
  String get label => 'Slip';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final asset = project.assetOf(ref.clip);
    if (asset == null || asset.isStill) return project;
    final maxStart = asset.durationUs - ref.clip.sourceDurationUs;
    if (maxStart <= 0) return project;
    final start = sourceStartUs.clamp(0, maxStart);
    if (start == ref.clip.sourceStartUs) return project;
    return project.updateClip(clipId, (c) => c.copyWith(sourceStartUs: start));
  }
}

/// Moves the cut between [leftClipId] and the clip right after it to [cutUs],
/// lengthening one and shortening the other (a roll edit).
class RollEdit extends EditCommand {
  const RollEdit(this.leftClipId, this.cutUs);

  final String leftClipId;
  final int cutUs;

  @override
  String get label => 'Roll edit';

  @override
  Project apply(Project project) {
    final ref = project.findClip(leftClipId);
    if (ref == null || ref.track.locked) return project;
    final clips = ref.track.clips;
    if (ref.clipIndex + 1 >= clips.length) return project;
    final left = ref.clip;
    final right = clips[ref.clipIndex + 1];
    if (right.startUs != left.endUs) return project;
    final minDur = Placement.minDurationUs(project);
    final lo = [
      left.startUs + minDur,
      right.startUs -
          Placement.maxHeadExtensionUs(right, project.assetOf(right)),
    ].reduce((a, b) => a > b ? a : b);
    final hi = [
      right.endUs - minDur,
      left.startUs + Placement.maxDurationUs(left, project.assetOf(left)),
    ].reduce((a, b) => a < b ? a : b);
    if (hi < lo) return project;
    final cut = cutUs.clamp(lo, hi);
    final delta = cut - left.endUs;
    if (delta == 0) return project;
    return project.updateTrack(
      ref.track.id,
      (t) => t.copyWith(
        clips: [
          for (final c in t.clips)
            if (c.id == left.id)
              Placement.withDuration(c, c.durationUs + delta)
            else if (c.id == right.id)
              Placement.trimStart(c, delta)
            else
              c,
        ],
      ),
    );
  }
}

/// Clips copied to the clipboard, with the assets they need.
class ClipboardContent {
  const ClipboardContent({required this.clips, required this.assets});

  /// Each copied clip with the kind of track it came from and whether that
  /// was the main track.
  final List<({Clip clip, TrackKind kind, bool fromMain})> clips;
  final Map<String, MediaAsset> assets;

  bool get isEmpty => clips.isEmpty;

  static ClipboardContent of(Project project, Set<String> clipIds) {
    final clips = <({Clip clip, TrackKind kind, bool fromMain})>[];
    final assets = <String, MediaAsset>{};
    for (final track in project.tracks) {
      for (final clip in track.clips) {
        if (!clipIds.contains(clip.id)) continue;
        clips.add((
          clip: clip,
          kind: track.kind,
          fromMain: track.id == project.mainTrack?.id,
        ));
        final asset = project.assetOf(clip);
        if (asset != null) assets[asset.id] = asset;
      }
    }
    clips.sort((a, b) => a.clip.startUs.compareTo(b.clip.startUs));
    return ClipboardContent(clips: clips, assets: assets);
  }
}

/// Pastes clipboard clips at [atUs], keeping their relative timing.
///
/// Main-track clips are inserted into the main track; everything else goes on
/// free tracks of the same kind.
class PasteClips extends EditCommand {
  PasteClips(this.content, this.atUs)
    : newIds = [for (final _ in content.clips) newId('c')];

  final ClipboardContent content;
  final int atUs;
  final List<String> newIds;

  @override
  String get label => 'Paste';

  @override
  Project apply(Project project) {
    if (content.isEmpty) return project;
    var p = Placement.ensureMainTrack(
      project.copyWith(assets: {...content.assets, ...project.assets}),
    );
    final origin = content.clips.first.clip.startUs;
    var mainCursor = atUs;
    for (var i = 0; i < content.clips.length; i++) {
      final entry = content.clips[i];
      final offset = entry.clip.startUs - origin;
      if (entry.fromMain && entry.kind == TrackKind.video) {
        final clip = entry.clip.copyWith(
          id: newIds[i],
          startUs: mainCursor,
          transitionIn: null,
        );
        final main = p.mainTrack!;
        final placed = Placement.place(main, clip);
        p = p.updateTrack(main.id, (_) => placed);
        mainCursor = placed.clips.firstWhere((c) => c.id == clip.id).endUs;
        continue;
      }
      final clip = entry.clip.copyWith(
        id: newIds[i],
        startUs: atUs + offset,
        transitionIn: null,
      );
      var track = Placement.freeTrack(p, entry.kind, clip.startUs, clip.endUs);
      if (track == null) {
        final (next, created) = Placement.addTrack(p, entry.kind);
        p = next;
        track = created;
      }
      p = p.updateTrack(track.id, (t) => Placement.place(t, clip));
    }
    return p;
  }
}

/// Splits a clip at [atUs] and inserts a still of that frame between the
/// halves. [still] is an image asset the engine extracted.
class InsertFreezeFrame extends EditCommand {
  InsertFreezeFrame(
    this.clipId,
    this.atUs,
    this.still, {
    this.durationUs = 2 * usPerSecond,
  }) : freezeClipId = newId('c'),
       _split = SplitClip(clipId, atUs);

  final String clipId;
  final int atUs;
  final MediaAsset still;
  final int durationUs;
  final String freezeClipId;
  final SplitClip _split;

  @override
  String get label => 'Freeze frame';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked || ref.track.kind != TrackKind.video) {
      return project;
    }
    var p = project.copyWith(assets: {...project.assets, still.id: still});
    final original = ref.clip;
    final freeze = Clip(
      id: freezeClipId,
      assetId: still.id,
      name: 'Freeze frame',
      startUs: atUs,
      durationUs: durationUs,
      transform: original.transform.mapValues(
        (v) => v.clearKeyframes(original.localTime(atUs)),
      ),
      crop: original.crop,
      effects: original.effects,
    );
    final split = _split.apply(p);
    final splitHappened = !identical(split, p);
    p = split;
    return p.updateTrack(ref.track.id, (t) {
      final clips = List<Clip>.of(t.clips);
      final leftIndex = clips.indexWhere((c) => c.id == clipId);
      if (t.magnetic) {
        // After the left half (or after the clip when the cut was at an edge).
        final insertAt = splitHappened || atUs >= original.endUs - 1
            ? leftIndex + 1
            : leftIndex;
        clips.insert(insertAt, freeze);
        return t.copyWith(clips: Placement.packOrdered(clips));
      }
      final shifted = Placement.shiftFrom(t, atUs, durationUs);
      return shifted.copyWith(clips: [...shifted.clips, freeze]);
    });
  }
}

/// Swaps a clip to a reversed render of its source range ([reversed] covers
/// exactly `[sourceStartUs, sourceEndUs)` of the original), or back again
/// when [reversed] is null and the clip was reversed before.
class ReverseClip extends EditCommand {
  const ReverseClip(this.clipId, this.reversed);

  final String clipId;
  final MediaAsset? reversed;

  @override
  String get label => 'Reverse';

  @override
  Project apply(Project project) {
    final ref = project.findClip(clipId);
    if (ref == null || ref.track.locked) return project;
    final clip = ref.clip;
    final from = clip.reversedFrom;
    if (reversed == null) {
      if (from == null) return project;
      return project.updateClip(
        clipId,
        (c) => c.copyWith(
          assetId: from.assetId,
          sourceStartUs: from.sourceStartUs,
          speedRamp: c.speedRamp?.reversed(),
          reversedFrom: null,
        ),
      );
    }
    final asset = reversed!;
    return project
        .copyWith(assets: {...project.assets, asset.id: asset})
        .updateClip(
          clipId,
          (c) => c.copyWith(
            assetId: asset.id,
            sourceStartUs: 0,
            speedRamp: c.speedRamp?.reversed(),
            reversedFrom: ReversedFrom(c.assetId!, c.sourceStartUs),
          ),
        );
  }
}
