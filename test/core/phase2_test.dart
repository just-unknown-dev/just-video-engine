import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';

import 'fixtures.dart';

RenderedGraphic? _fakeGraphics(String key) => RenderedGraphic(
  uri: 'file:///g/${key.hashCode}.png',
  width: 400,
  height: 120,
);

void main() {
  group('Text and stickers', () {
    test('AddGraphic puts text on a free overlay track at natural size', () {
      final (:project, ids: _) = mainTrackProject();
      final add = AddGraphic.text(
        const TextContent(text: 'Hello'),
        atUs: 2 * s,
      );
      final p = add.apply(project);
      final clip = p.clipById(add.clipId)!;
      expect(clip.kind, ClipKind.text);
      expect(clip.transform.fit, FitMode.none);
      expect(p.videoTracks.length, 2);
      final decoded = ProjectCodec.decodeString(ProjectCodec.encodeString(p));
      expect(decoded.clipById(add.clipId)!.text!.text, 'Hello');
    });

    test(
      'compile skips graphics until they are drawn, then adds animations',
      () {
        final (:project, ids: _) = mainTrackProject();
        final add = AddGraphic.text(
          const TextContent(
            text: 'Hi',
            animationIn: TextAnimation.slideUp,
            animationOut: TextAnimation.fade,
          ),
          atUs: 0,
        );
        final p = add.apply(project);
        expect(RenderPlan.compile(p).videoLayers.length, 1);
        final plan = RenderPlan.compile(p, graphics: _fakeGraphics);
        final text = plan.videoLayers.last.segments.single;
        expect(text.kind, SegmentKind.image);
        expect(text.displayWidth, 400);
        expect(text.transitionIn!.type, 'text.slideUp');
        expect(text.transitionOut!.type, 'text.fade');
        expect(text.transitionIn!.onTop, isTrue);
      },
    );

    test(
      'typewriter becomes a run of partial stills ending with the full text',
      () {
        final (:project, ids: _) = mainTrackProject();
        final add = AddGraphic.text(
          const TextContent(
            text: 'Typing',
            animationIn: TextAnimation.typewriter,
            animationInUs: 1000000,
          ),
          atUs: 0,
        );
        final plan = RenderPlan.compile(
          add.apply(project),
          graphics: _fakeGraphics,
        );
        final segments = plan.videoLayers.last.segments;
        expect(segments.length, GraphicKeys.typewriterSteps(6).length + 1);
        expect(segments.last.endUs, 3 * s);
        for (var i = 1; i < segments.length; i++) {
          expect(segments[i].startUs, segments[i - 1].endUs);
        }
      },
    );

    test('stickers render from their key', () {
      final (:project, ids: _) = mainTrackProject();
      final add = AddGraphic.sticker(const StickerContent.emoji('🔥'), atUs: s);
      final plan = RenderPlan.compile(
        add.apply(project),
        graphics: _fakeGraphics,
      );
      expect(plan.videoLayers.last.segments.single.startUs, s);
    });
  });

  group('Audio', () {
    test('audio effects are compiled separately from visual effects', () {
      final (:project, :ids) = mainTrackProject();
      final p = UpdateClip(
        ids[0],
        (c) => c.copyWith(
          effects: [
            EffectCatalog.pitch.create('e1'),
            EffectCatalog.brightness.create('e2'),
          ],
        ),
      ).apply(project);
      final seg = RenderPlan.compile(p).videoLayers.single.segments.first;
      expect(seg.effects.map((e) => e.type), ['adjust.brightness']);
      expect(seg.audioEffects.map((e) => e.type), ['audio.pitch']);
    });

    test('AutoDuck dips music under other sound', () {
      final (:project, ids: _) = mainTrackProject();
      final music = AddMedia([audio('m', seconds: 20)], atUs: 0);
      final p0 = music.apply(project);
      final musicTrack = p0.audioTracks.single;
      final p = AutoDuck(musicTrack.id, duckTo: 0.2, rampUs: 500000).apply(p0);
      final clip = p.clipById(music.clipIds.single)!;
      expect(clip.volume.isAnimated, isTrue);
      expect(
        clip.volume.at(2 * s),
        closeTo(0.2, 1e-9),
        reason: 'video clips with sound play 0..15s',
      );
      expect(clip.volume.at(16 * s), closeTo(1, 1e-9));
    });

    test('AddMarkers skips duplicates', () {
      final (:project, ids: _) = mainTrackProject();
      var p = const AddMarkers([s, 2 * s]).apply(project);
      p = const AddMarkers([2 * s, 3 * s]).apply(p);
      expect(p.markers.map((m) => m.timeUs), [s, 2 * s, 3 * s]);
      expect(const ClearMarkers().apply(p).markers, isEmpty);
    });
  });
}
