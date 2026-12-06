import '../model/clip.dart';
import '../model/media_asset.dart';
import '../model/project.dart';
import 'commands.dart';

/// The clips of a template that take the user's own media: media clips on
/// video tracks, main track first, each track in time order.
abstract final class TemplateSlots {
  static List<Clip> of(Project project) => [
    for (final track in project.videoTracks)
      ...(track.clips
          .where(
            (c) =>
                c.kind == ClipKind.media &&
                (project.assetOf(c)?.kind.isVisual ?? false),
          )
          .toList()
        ..sort((a, b) => a.startUs.compareTo(b.startUs))),
  ];
}

/// Puts new media into template slots, keeping each slot's timing, effects,
/// keyframes, mask and transitions. Video plays from its start; video shorter
/// than its slot shortens the slot (main-track clips after it move up).
class FillTemplate extends EditCommand {
  FillTemplate(this.media);

  /// Slot clip id → the asset to show in it.
  final Map<String, MediaAsset> media;

  @override
  String get label => 'Use template';

  @override
  Project apply(Project project) {
    if (media.isEmpty) return project;
    final replaced = <String>{};
    var p = project.copyWith(
      assets: {...project.assets, for (final a in media.values) a.id: a},
    );
    for (final MapEntry(key: clipId, value: asset) in media.entries) {
      final clip = p.clipById(clipId);
      if (clip == null || clip.kind != ClipKind.media) continue;
      if (clip.assetId != null) replaced.add(clip.assetId!);
      var duration = clip.durationUs;
      if (!asset.isStill && asset.durationUs > 0) {
        final available = (asset.durationUs * clip.rampFactor / clip.speed)
            .floor();
        if (available < duration) duration = available;
      }
      p = p.updateClip(
        clipId,
        (c) => c.copyWith(
          assetId: asset.id,
          name: asset.name,
          sourceStartUs: 0,
          durationUs: duration,
          reversedFrom: null,
        ),
      );
    }
    p = p.copyWith(
      tracks: [for (final t in p.tracks) t.magnetic ? t.packed() : t],
    );
    final used = {for (final c in p.allClips) ?c.assetId};
    return p.copyWith(
      assets: {
        for (final e in p.assets.entries)
          if (!replaced.contains(e.key) || used.contains(e.key)) e.key: e.value,
      },
    );
  }
}
