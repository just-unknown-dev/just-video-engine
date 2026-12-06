import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';

import 'fixtures.dart';

void main() {
  group('Transitions', () {
    test('overlap the previous clip and shorten the timeline', () {
      final (:project, :ids) = mainTrackProject();
      final p = SetTransition(
        ids[1],
        const Transition(TransitionType.dissolve, s),
      ).apply(project);
      expect(spans(p.mainTrack!), [(0, 4000), (3000, 9000), (9000, 14000)]);
      expect(p.durationUs, 14 * s);
    });

    test(
      'are clamped to half of either neighbour and dropped on the first clip',
      () {
        final (:project, :ids) = mainTrackProject();
        var p = SetTransition(
          ids[1],
          const Transition(TransitionType.dissolve, 10 * s),
        ).apply(project);
        expect(
          p.clipById(ids[1])!.transitionIn!.durationUs,
          2 * s,
          reason: 'clip a is 4s long',
        );
        p = DeleteClips({ids[0]}).apply(p);
        expect(p.clipById(ids[1])!.transitionIn, isNull);
      },
    );

    test('apply to all cuts', () {
      final (:project, :ids) = mainTrackProject();
      final p = SetTransition(
        ids[0],
        const Transition(TransitionType.pushLeft, 500000),
        applyToAll: true,
      ).apply(project);
      expect(p.mainTrack!.clips.where((c) => c.transitionIn != null).length, 2);
      expect(p.durationUs, 14 * s);
    });

    test(
      'render clips back to back with only overlap tails on a second layer',
      () {
        final (:project, :ids) = mainTrackProject(); // a 4 s, b 6 s, c 5 s
        final p = SetTransition(
          ids[0],
          const Transition(TransitionType.dissolve, s),
          applyToAll: true,
        ).apply(project);
        final plan = RenderPlan.compile(p);
        expect(plan.videoLayers.length, 2);
        final base = plan.videoLayers[0].segments;
        final tails = plan.videoLayers[1].segments;
        // Packed: a 0-4, b 3-9, c 8-13.
        expect(
          [
            for (final x in base)
              (x.clipId, x.startUs ~/ 1000, x.endUs ~/ 1000),
          ],
          [(ids[0], 0, 3000), (ids[1], 3000, 8000), (ids[2], 8000, 13000)],
        );
        expect(
          [
            for (final x in tails)
              (x.clipId, x.startUs ~/ 1000, x.endUs ~/ 1000),
          ],
          [(ids[0], 3000, 4000), (ids[1], 8000, 9000)],
        );
        // Tails continue their clip's source and fade out on top.
        expect(tails.first.sourceStartUs, 3 * s);
        expect(tails.first.transitionOut!.onTop, isTrue);
        expect(tails.first.transitionIn, isNull);
        expect(base[1].transitionIn!.onTop, isFalse);
        expect(base[1].transitionIn!.durationUs, s);
        expect(
          base[0].transitionOut,
          isNull,
          reason: 'the head ends where the tail takes over',
        );
        expect(base[1].sourceDurationUs, 5 * s);
      },
    );
  });

  group('Speed ramps', () {
    test('keep the source range and change the timeline length', () {
      final (:project, :ids) = mainTrackProject();
      final ramp = SpeedRamp(const [SpeedPoint(0, 2), SpeedPoint(0.5, 0.5)]);
      final p = SetSpeedRamp(ids[1], ramp).apply(project);
      final b = p.clipById(ids[1])!;
      // 3s of source at 2x + 3s at 0.5x = 1.5s + 6s.
      expect(b.durationUs, 7500000);
      expect(b.sourceDurationUs, closeTo(6 * s, 2));
      expect(b.sourceTimeAt(b.startUs + 1500000), closeTo(3 * s, 2));
      expect(spans(p.mainTrack!).last, (11500, 16500));
    });

    test('split keeps playback identical on both halves', () {
      final (:project, :ids) = mainTrackProject();
      final ramp = SpeedRamp(const [SpeedPoint(0, 2), SpeedPoint(0.5, 0.5)]);
      var p = SetSpeedRamp(ids[1], ramp).apply(project);
      final whole = p.clipById(ids[1])!;
      final cut = whole.startUs + 3 * s;
      final expected = whole.sourceTimeAt(cut + s);
      final split = SplitClip(ids[1], cut);
      p = split.apply(p);
      final right = p.clipById(split.rightId)!;
      final left = p.clipById(ids[1])!;
      expect(right.sourceTimeAt(cut + s), closeTo(expected, 2000));
      expect(left.sourceEndUs, closeTo(right.sourceStartUs, 2000));
    });

    test('reversed curve mirrors positions', () {
      final ramp = SpeedRamp(const [SpeedPoint(0, 2), SpeedPoint(0.25, 0.5)]);
      final r = ramp.reversed();
      expect(r.points.map((p) => (p.position, p.rate)), [
        (0.0, 0.5),
        (0.75, 2.0),
      ]);
      expect(r.timeFactor, closeTo(ramp.timeFactor, 1e-9));
    });
  });

  test('DetachAudio moves sound to an audio track and mutes the video', () {
    final (:project, :ids) = mainTrackProject();
    final detach = DetachAudio(ids[1]);
    final p = detach.apply(project);
    expect(p.clipById(ids[1])!.muted, isTrue);
    final audio = p.clipById(detach.audioClipId)!;
    expect((audio.startUs, audio.durationUs), (4 * s, 6 * s));
    expect(p.audioTracks.single.clips.single.id, detach.audioClipId);
    final plan = RenderPlan.compile(p);
    expect(plan.audioLayers.single.segments.single.kind, SegmentKind.audio);
    expect(plan.videoLayers.single.segments[1].includeAudio, isFalse);
  });

  test('SlipClip shifts the source inside its bounds', () {
    final (:project, :ids) = mainTrackProject();
    var p = TrimClip(
      ids[1],
      TrimEdge.end,
      7 * s,
    ).apply(project); // b uses 3s of 6s
    p = SlipClip(ids[1], 2 * s).apply(p);
    expect(p.clipById(ids[1])!.sourceStartUs, 2 * s);
    p = SlipClip(ids[1], 99 * s).apply(p);
    expect(p.clipById(ids[1])!.sourceStartUs, 3 * s);
    expect(
      p.clipById(ids[1])!.startUs,
      4 * s,
      reason: 'timeline position unchanged',
    );
  });

  test('RollEdit moves a cut within available media', () {
    final (:project, :ids) = mainTrackProject();
    var p = TrimClip(
      ids[0],
      TrimEdge.end,
      3 * s,
    ).apply(project); // a: 0..3 (1s spare)
    p = RollEdit(ids[0], 5 * s).apply(p);
    expect(spans(p.mainTrack!).take(2), [
      (0, 4000),
      (4000, 9000),
    ], reason: 'a only has 4s of media');
    expect(p.clipById(ids[1])!.sourceStartUs, s);
  });

  test('copy and paste keeps relative timing and assets', () {
    final (:project, :ids) = mainTrackProject();
    final clipboard = ClipboardContent.of(project, {ids[0], ids[1]});
    final paste = PasteClips(clipboard, 15 * s);
    final p = paste.apply(project);
    expect(p.mainTrack!.clips.length, 5);
    expect(p.clipById(paste.newIds[0])!.startUs, 15 * s);
    expect(p.clipById(paste.newIds[1])!.startUs, 19 * s);
  });

  test('InsertFreezeFrame splits and inserts a still on the main track', () {
    final (:project, :ids) = mainTrackProject();
    final still = image('frame');
    final freeze = InsertFreezeFrame(ids[1], 6 * s, still);
    final p = freeze.apply(project);
    final main = p.mainTrack!;
    expect(main.clips.length, 5);
    expect(main.clips[2].id, freeze.freezeClipId);
    expect(spans(main), [
      (0, 4000),
      (4000, 6000),
      (6000, 8000),
      (8000, 12000),
      (12000, 17000),
    ]);
  });

  test('ReverseClip swaps the asset and back again', () {
    final (:project, :ids) = mainTrackProject();
    var p = TrimClip(ids[1], TrimEdge.start, 5 * s).apply(project);
    final reversed = video('b_rev', seconds: 5);
    p = ReverseClip(ids[1], reversed).apply(p);
    final clip = p.clipById(ids[1])!;
    expect(clip.assetId, 'b_rev');
    expect(clip.sourceStartUs, 0);
    expect(clip.reversedFrom!.sourceStartUs, s);
    p = ReverseClip(ids[1], null).apply(p);
    expect(p.clipById(ids[1])!.assetId, 'b');
    expect(p.clipById(ids[1])!.sourceStartUs, s);
  });

  test('crop and transitions survive a save round trip', () {
    final (:project, :ids) = mainTrackProject();
    var p = SetTransition(
      ids[1],
      const Transition(TransitionType.zoomIn, 400000),
    ).apply(project);
    p = SetSpeedRamp(ids[2], SpeedRamp.hero).apply(p);
    p = UpdateClip(
      ids[0],
      (c) => c.copyWith(crop: const CropRect(left: 0.1, top: 0.2)),
    ).apply(p);
    final decoded = ProjectCodec.decodeString(ProjectCodec.encodeString(p));
    expect(ProjectCodec.encodeString(decoded), ProjectCodec.encodeString(p));
    expect(decoded.clipById(ids[1])!.transitionIn!.type, TransitionType.zoomIn);
    expect(decoded.clipById(ids[2])!.speedRamp!.name, 'Hero');
  });
}
