import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';

import 'fixtures.dart';

void main() {
  group('AddMedia', () {
    test('appends visual media to the magnetic main track', () {
      final (:project, :ids) = mainTrackProject();
      final main = project.mainTrack!;
      expect(main.magnetic, isTrue);
      expect(main.clips.map((c) => c.id), ids);
      expect(spans(main), [(0, 4000), (4000, 10000), (10000, 15000)]);
      expect(project.durationUs, 15 * s);
    });

    test('inserts at the nearest boundary on the main track', () {
      final (:project, ids: _) = mainTrackProject();
      final add = AddMedia([image('img')], atUs: 5 * s);
      final p = add.apply(project);
      final main = p.mainTrack!;
      // 5s is before the middle of clip b (4s..10s), so it lands before b.
      expect(main.clips[1].id, add.clipIds.single);
      expect(spans(main), [
        (0, 4000),
        (4000, 7000),
        (7000, 13000),
        (13000, 18000),
      ]);
    });

    test('puts overlays and audio on free tracks, creating them as needed', () {
      final (:project, ids: _) = mainTrackProject();
      final overlay1 = AddMedia([image('o1')], atUs: 1 * s, asOverlay: true);
      final overlay2 = AddMedia([image('o2')], atUs: 2 * s, asOverlay: true);
      final music = AddMedia([audio('m')], atUs: 0);
      var p = overlay1.apply(project);
      p = overlay2.apply(p);
      p = music.apply(p);
      expect(
        p.videoTracks.length,
        3,
        reason: 'overlap needs a second overlay track',
      );
      expect(p.audioTracks.length, 1);
      expect(p.tracks.last.kind, TrackKind.audio);
      expect(p.clipById(music.clipIds.single)!.durationUs, 30 * s);
    });
  });

  group('MoveClip', () {
    test('reorders clips on the magnetic main track', () {
      final (:project, :ids) = mainTrackProject();
      final main = project.mainTrack!;
      final p = MoveClip(ids[2], toTrackId: main.id, startUs: 0).apply(project);
      expect(p.mainTrack!.clips.map((c) => c.id), [ids[2], ids[0], ids[1]]);
      expect(spans(p.mainTrack!), [(0, 5000), (5000, 9000), (9000, 15000)]);
    });

    test(
      'moving off the main track closes the gap and creates an overlay track',
      () {
        final (:project, :ids) = mainTrackProject();
        final p = MoveClip(
          ids[1],
          toTrackId: null,
          startUs: 2 * s,
        ).apply(project);
        expect(spans(p.mainTrack!), [(0, 4000), (4000, 9000)]);
        final overlay = p.videoTracks.elementAt(1);
        expect(spans(overlay), [(2000, 8000)]);
      },
    );

    test('lands on a new track instead of overlapping, unless overwriting', () {
      final (:project, :ids) = mainTrackProject();
      var p = MoveClip(ids[0], toTrackId: null, startUs: 0).apply(project);
      p = MoveClip(ids[1], toTrackId: null, startUs: 10 * s).apply(p);
      final overlay = p.videoTracks.elementAt(1);
      expect(spans(overlay), [(0, 4000)]);
      final secondOverlay = p.videoTracks.elementAt(2);
      expect(spans(secondOverlay), [(10000, 16000)]);

      // Drag clip b onto the first overlay track where it would overlap.
      final noOverwrite = MoveClip(
        ids[1],
        toTrackId: overlay.id,
        startUs: 2 * s,
      ).apply(p);
      expect(spans(noOverwrite.trackById(overlay.id)!), [(0, 4000)]);

      final overwrite = MoveClip(
        ids[1],
        toTrackId: overlay.id,
        startUs: 2 * s,
        overwrite: true,
      ).apply(p);
      expect(spans(overwrite.trackById(overlay.id)!), [
        (0, 2000),
        (2000, 8000),
      ]);
      expect(
        overwrite.trackById(secondOverlay.id),
        isNull,
        reason: 'empty track pruned',
      );
    });

    test('keeps clips on tracks of the matching kind', () {
      final (:project, :ids) = mainTrackProject();
      final music = AddMedia([audio('m')], atUs: 0);
      final p = music.apply(project);
      final audioTrack = p.audioTracks.single;
      expect(
        MoveClip(ids[0], toTrackId: audioTrack.id, startUs: 0).apply(p),
        same(p),
      );
    });
  });

  group('TrimClip', () {
    test('trimming on the main track ripples the following clips', () {
      final (:project, :ids) = mainTrackProject();
      final p = TrimClip(ids[0], TrimEdge.end, 3 * s).apply(project);
      expect(spans(p.mainTrack!), [(0, 3000), (3000, 9000), (9000, 14000)]);

      final head = TrimClip(ids[1], TrimEdge.start, 5 * s).apply(p);
      final b = head.clipById(ids[1])!;
      expect(b.sourceStartUs, 2 * s);
      expect(spans(head.mainTrack!), [(0, 3000), (3000, 7000), (7000, 12000)]);
    });

    test('clamps to the source media length', () {
      final (:project, :ids) = mainTrackProject();
      final longer = TrimClip(ids[0], TrimEdge.end, 100 * s).apply(project);
      expect(
        longer,
        same(project),
        reason: 'clip a already uses all 4s of its source',
      );

      final shorter = TrimClip(ids[0], TrimEdge.start, 1 * s).apply(project);
      final back = TrimClip(ids[0], TrimEdge.start, -5 * s).apply(shorter);
      expect(back.clipById(ids[0])!.sourceStartUs, 0);
      expect(back.clipById(ids[0])!.durationUs, 4 * s);
    });

    test('stills can be stretched to any length', () {
      final add = AddMedia([image('i')], atUs: 0);
      final p = add.apply(emptyProject());
      final longer = TrimClip(
        add.clipIds.single,
        TrimEdge.end,
        60 * s,
      ).apply(p);
      expect(longer.clipById(add.clipIds.single)!.durationUs, 60 * s);
    });

    test('stops at neighbours on free tracks unless rippling', () {
      final (:project, :ids) = mainTrackProject();
      var p = MoveClip(ids[0], toTrackId: null, startUs: 0).apply(project);
      final overlay = p.videoTracks.elementAt(1);
      p = MoveClip(ids[2], toTrackId: overlay.id, startUs: 6 * s).apply(p);
      // a: 0..4, c: 6..11. Trim a's head to 2s and drag its end right.
      p = TrimClip(ids[0], TrimEdge.end, 3 * s).apply(p);
      final blocked = TrimClip(ids[0], TrimEdge.end, 9 * s).apply(p);
      expect(spans(blocked.trackById(overlay.id)!), [(0, 4000), (6000, 11000)]);

      final rippled = TrimClip(
        ids[0],
        TrimEdge.end,
        2 * s,
        ripple: true,
      ).apply(p);
      expect(spans(rippled.trackById(overlay.id)!), [(0, 2000), (5000, 10000)]);
    });
  });

  group('SplitClip', () {
    test('splits into two clips that play the same source', () {
      final (:project, :ids) = mainTrackProject();
      final split = SplitClip(ids[1], 7 * s);
      final p = split.apply(project);
      final left = p.clipById(ids[1])!;
      final right = p.clipById(split.rightId)!;
      expect((left.startUs, left.endUs), (4 * s, 7 * s));
      expect((right.startUs, right.endUs), (7 * s, 10 * s));
      expect(right.sourceStartUs, 3 * s);
      expect(p.mainTrack!.clips.length, 4);
    });

    test('keeps the keyframe curve intact across the cut', () {
      final (:project, :ids) = mainTrackProject();
      var p = UpdateClip(
        ids[1],
        (c) => c.copyWith(
          transform: c.transform.copyWith(
            scale: const AnimatedValue(1, [Keyframe(0, 1), Keyframe(6 * s, 2)]),
          ),
        ),
      ).apply(project);
      final split = SplitClip(ids[1], 7 * s);
      p = split.apply(p);
      final left = p.clipById(ids[1])!.transform.scale;
      final right = p.clipById(split.rightId)!.transform.scale;
      expect(left.at(3 * s), closeTo(1.5, 1e-9));
      expect(right.at(0), closeTo(1.5, 1e-9));
      expect(right.at(3 * s), closeTo(2, 1e-9));
    });

    test('refuses cuts closer than a frame to an edge', () {
      final (:project, :ids) = mainTrackProject();
      expect(SplitClip(ids[0], 1000).apply(project), same(project));
    });

    test('SplitAtTime cuts every track under the playhead', () {
      final (:project, ids: _) = mainTrackProject();
      final p = AddMedia([audio('m')], atUs: 0).apply(project);
      final split = const SplitAtTime(2 * s).apply(p);
      expect(split.mainTrack!.clips.length, 4);
      expect(split.audioTracks.single.clips.length, 2);
    });
  });

  group('DeleteClips', () {
    test('closes gaps on the main track', () {
      final (:project, :ids) = mainTrackProject();
      final p = DeleteClips({ids[1]}).apply(project);
      expect(spans(p.mainTrack!), [(0, 4000), (4000, 9000)]);
    });

    test('ripple delete on free tracks', () {
      final (:project, :ids) = mainTrackProject();
      var p = MoveClip(ids[0], toTrackId: null, startUs: 0).apply(project);
      final overlay = p.videoTracks.elementAt(1);
      p = MoveClip(ids[2], toTrackId: overlay.id, startUs: 6 * s).apply(p);
      final plain = DeleteClips({ids[0]}).apply(p);
      expect(spans(plain.trackById(overlay.id)!), [(6000, 11000)]);
      final ripple = DeleteClips({ids[0]}, ripple: true).apply(p);
      expect(spans(ripple.trackById(overlay.id)!), [(2000, 7000)]);
    });
  });

  test('DuplicateClip inserts the copy right after the original', () {
    final (:project, :ids) = mainTrackProject();
    final dup = DuplicateClip(ids[0]);
    final p = dup.apply(project);
    expect(p.mainTrack!.clips.map((c) => c.id), [
      ids[0],
      dup.copyId,
      ids[1],
      ids[2],
    ]);
    expect(p.durationUs, 19 * s);
  });

  test('SetClipSpeed rescales duration and keyframes', () {
    final (:project, :ids) = mainTrackProject();
    var p = UpdateClip(
      ids[1],
      (c) => c.copyWith(volume: const AnimatedValue(1, [Keyframe(6 * s, 0)])),
    ).apply(project);
    p = SetClipSpeed(ids[1], 2).apply(p);
    final b = p.clipById(ids[1])!;
    expect(b.durationUs, 3 * s);
    expect(b.sourceDurationUs, 6 * s);
    expect(b.volume.keyframes.single.timeUs, 3 * s);
    expect(spans(p.mainTrack!), [(0, 4000), (4000, 7000), (7000, 12000)]);
  });

  test('locked tracks reject edits', () {
    final (:project, :ids) = mainTrackProject();
    final locked = UpdateTrack(
      project.mainTrack!.id,
      (t) => t.copyWith(locked: true),
    ).apply(project);
    expect(DeleteClips({ids[0]}).apply(locked).mainTrack!.clips.length, 3);
    expect(SplitClip(ids[0], 2 * s).apply(locked), same(locked));
  });
}
