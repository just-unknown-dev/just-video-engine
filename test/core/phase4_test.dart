import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';

import 'fixtures.dart';

void main() {
  group('Silence', () {
    test('finds quiet runs, shrunk by the keep margin', () {
      // 50 peaks/s: loud 0-1s, silent 1-3s, loud 3-4s.
      final peaks = [
        for (var i = 0; i < 200; i++) i >= 50 && i < 150 ? 1 : 120,
      ];
      final ranges = SilenceDetector.find(
        peaks,
        50,
        startUs: 0,
        endUs: 4 * s,
        keepUs: 100000,
      );
      expect(ranges, [(1100000, 2900000)]);
    });

    test('ignores pauses shorter than the minimum', () {
      final peaks = [for (var i = 0; i < 100; i++) i >= 40 && i < 50 ? 0 : 200];
      expect(
        SilenceDetector.find(peaks, 50, startUs: 0, endUs: 2 * s),
        isEmpty,
      );
    });

    test('CutRanges removes the inside of a clip and ripples the track', () {
      final (:project, :ids) = mainTrackProject(); // a 0-4, b 4-10, c 10-15
      final p = CutRanges(ids[1], [
        (5 * s, 6 * s),
        (8 * s, 9 * s),
      ]).apply(project);
      final main = p.mainTrack!;
      // b loses 2 s: three pieces of 1 s, 2 s, 1 s, then c moves to 8 s.
      expect(spans(main), [
        (0, 4000),
        (4000, 5000),
        (5000, 7000),
        (7000, 8000),
        (8000, 13000),
      ]);
      expect(main.clips[1].id, ids[1]);
      expect(main.clips[2].sourceStartUs, 2 * s);
    });

    test('a range covering the start of the clip drops that part', () {
      final (:project, :ids) = mainTrackProject();
      final p = CutRanges(ids[1], [(4 * s, 6 * s)]).apply(project);
      expect(spans(p.mainTrack!), [(0, 4000), (4000, 8000), (8000, 13000)]);
      expect(p.mainTrack!.clips[1].sourceStartUs, 2 * s);
    });
  });

  test('SplitAtTimes cuts a clip at every time', () {
    final (:project, :ids) = mainTrackProject();
    final p = SplitAtTimes(ids[1], [8 * s, 5 * s]).apply(project);
    expect(spans(p.mainTrack!), [
      (0, 4000),
      (4000, 5000),
      (5000, 8000),
      (8000, 10000),
      (10000, 15000),
    ]);
  });

  group('Captions', () {
    test('long phrases are split into timed chunks', () {
      final chunks = AddCaptions.chunk((
        startUs: 0,
        endUs: 4 * s,
        text: 'one two three four five six seven eight nine ten',
      ), 4);
      expect(chunks.length, 3);
      expect(chunks.first.startUs, 0);
      expect(chunks.last.endUs, 4 * s);
      expect(
        chunks.map((c) => c.text).join(' '),
        'one two three four five six seven eight nine ten',
      );
    });

    test(
      'AddCaptions puts text clips on a new Captions track without overlaps',
      () {
        final (:project, ids: _) = mainTrackProject();
        final p = AddCaptions([
          (startUs: 0, endUs: 2 * s, text: 'Hello there'),
          (startUs: s + 500000, endUs: 3 * s, text: 'General Kenobi'),
        ]).apply(project);
        final captions = p.tracks.firstWhere((t) => t.name == 'Captions');
        expect(captions.clips.length, 2);
        expect(captions.clips.first.kind, ClipKind.text);
        expect(
          captions.clips[1].startUs,
          2 * s,
          reason: 'starts after the previous caption',
        );
        expect(
          p.tracks.indexOf(captions),
          greaterThan(p.tracks.indexOf(p.mainTrack!)),
        );
      },
    );
  });

  group('Reframe and tracking', () {
    test('ApplyReframe fills the canvas and never uncovers it', () {
      final (:project, :ids) = mainTrackProject(); // 1920x1080 sources
      final portrait = UpdateSettings(
        project.settings.copyWith(width: 1080, height: 1920),
      ).apply(project);
      final p = ApplyReframe(ids[0], [
        (sourceUs: 0, x: 0.1, y: 0.5),
        (sourceUs: 2 * s, x: 0.9, y: 0.5),
        (sourceUs: 4 * s, x: 0.9, y: 0.5),
      ], smoothUs: 0).apply(portrait);
      final t = p.clipById(ids[0])!.transform;
      expect(t.fit, FitMode.fill);
      expect(t.x.isAnimated, isTrue);
      // Fill: 3413 px wide on a 1080 canvas → at most ±2.16 half-canvases.
      final max = (1920 * 1920 / 1080 - 1080) / 1080;
      for (final k in t.x.keyframes) {
        expect(k.value.abs(), lessThanOrEqualTo(max + 1e-9));
      }
      expect(
        t.x.keyframes.first.value,
        greaterThan(0),
        reason: 'subject on the left → frame moves right',
      );
      expect(t.x.keyframes.last.value, lessThan(0));
    });

    test('FollowPath keeps the clip offset from the tracked point', () {
      final (:project, ids: _) = mainTrackProject();
      final add = AddGraphic.sticker(const StickerContent.emoji('⭐'), atUs: 0);
      var p = add.apply(project);
      p = FollowPath(add.clipId, [
        (localUs: 0, x: 0.5, y: 0.5, confidence: 1),
        (localUs: s, x: 0.6, y: 0.4, confidence: 0.9),
        (
          localUs: 2 * s,
          x: 0.7,
          y: 0.3,
          confidence: 0.1,
        ), // too unsure: skipped
      ]).apply(p);
      final t = p.clipById(add.clipId)!.transform;
      expect(t.x.at(0), closeTo(0, 1e-9));
      expect(t.x.at(s), closeTo(0.2, 1e-9));
      expect(
        t.y.at(s),
        closeTo(-0.3 - 0.2, 1e-9),
        reason: 'sticker started at y = -0.3',
      );
      expect(t.x.keyframes.length, 2);
    });
  });

  test('denoise is an audio effect and a matte needs its file', () {
    expect(EffectCatalog.denoise.category.isAudio, isTrue);
    final (:project, :ids) = mainTrackProject();
    final p = UpdateClip(
      ids[0],
      (c) => c.copyWith(effects: [EffectCatalog.matte.create('m')]),
    ).apply(project);
    expect(
      RenderPlan.compile(p).videoLayers.single.segments.first.effects,
      isEmpty,
    );
    final withFile = UpdateClip(
      ids[0],
      (c) => c.copyWith(
        effects: [
          EffectCatalog.matte.create('m').copyWith(resource: 'file:///m.matte'),
        ],
      ),
    ).apply(project);
    expect(
      RenderPlan.compile(withFile)
          .videoLayers
          .single
          .segments
          .first
          .effects
          .single
          .resource,
      'file:///m.matte',
    );
  });
}
