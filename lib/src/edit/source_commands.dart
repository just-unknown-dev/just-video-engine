import '../ids.dart';
import '../model/clip.dart';
import '../model/media_asset.dart';
import '../model/project.dart';
import '../model/track.dart';
import '../time.dart';
import 'commands.dart';
import 'placement.dart';

/// How a source range goes into the timeline (Premiere's three-point edits).
enum SourceEditMode {
  /// Splits the track at the edit point and pushes later clips along.
  insert,

  /// Replaces whatever the range covers; nothing moves.
  overwrite,
}

/// Puts `[sourceStartUs, sourceEndUs)` of [asset] at [atUs] on a track:
/// the main track for pictures and video, the first sound track for audio
/// (made if missing), or [trackId].
class EditSourceRange extends EditCommand {
  EditSourceRange({
    required this.asset,
    required this.sourceStartUs,
    required this.sourceEndUs,
    required this.atUs,
    required this.mode,
    this.trackId,
    this.stillDurationUs = 3 * usPerSecond,
  }) : clipId = newId('c');

  final MediaAsset asset;
  final int sourceStartUs;
  final int sourceEndUs;
  final int atUs;
  final SourceEditMode mode;
  final String? trackId;
  final int stillDurationUs;

  /// The id the new clip gets.
  final String clipId;

  @override
  String get label => mode == SourceEditMode.insert ? 'Insert' : 'Overwrite';

  int get durationUs => asset.isStill || asset.durationUs <= 0
      ? stillDurationUs
      : sourceEndUs - sourceStartUs;

  @override
  Project apply(Project project) {
    var p = Placement.ensureMainTrack(
      project.copyWith(assets: {...project.assets, asset.id: asset}),
    );
    final duration = durationUs;
    if (duration <= 0) return project;
    final at = atUs < 0 ? 0 : atUs;
    final clip =
        Placement.clipForAsset(
          asset,
          id: clipId,
          startUs: at,
          stillDurationUs: stillDurationUs,
        ).copyWith(
          sourceStartUs: asset.isStill ? 0 : sourceStartUs,
          durationUs: duration,
        );

    Track? target;
    if (trackId != null) {
      target = p.trackById(trackId!);
    } else if (asset.kind.isVisual) {
      target = p.mainTrack;
    } else {
      target = p.tracks
          .where((t) => t.kind == TrackKind.audio && !t.locked)
          .firstOrNull;
      if (target == null) {
        final (next, created) = Placement.addTrack(p, TrackKind.audio);
        p = next;
        target = created;
      }
    }
    if (target == null || target.locked) return project;

    final placed = target.magnetic
        ? _magnetic(target, clip, at)
        : _free(target, clip, at);
    return p.updateTrack(target.id, (_) => placed);
  }

  /// Main track: clips stay end to end, so an overwrite removes the covered
  /// span and an insert opens a gap that the new clip fills.
  Track _magnetic(Track track, Clip clip, int at) {
    var clips = _splitAt(track.clips, at);
    if (mode == SourceEditMode.overwrite) {
      clips = _splitAt(clips, at + clip.durationUs);
      clips = [
        for (final c in clips)
          if (c.endUs <= at || c.startUs >= at + clip.durationUs) c,
      ];
    }
    final index = clips.where((c) => c.endUs <= at).length;
    final ordered = [...clips]..insert(index, clip);
    return track.copyWith(clips: Placement.packOrdered(ordered));
  }

  Track _free(Track track, Clip clip, int at) {
    if (mode == SourceEditMode.overwrite) {
      return Placement.overwrite(track, clip);
    }
    final split = track.copyWith(clips: _splitAt(track.clips, at));
    return Placement.overwrite(
      Placement.shiftFrom(split, at, clip.durationUs),
      clip,
    );
  }

  /// [clips] with the one spanning [at] cut in two there.
  static List<Clip> _splitAt(List<Clip> clips, int at) => [
    for (final c in clips)
      if (Placement.split(c, at) case (final left, final right)) ...[
        left,
        right,
      ] else
        c,
  ];
}
