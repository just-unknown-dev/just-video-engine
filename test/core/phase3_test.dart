import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';

import 'fixtures.dart';

void main() {
  group('Compositing model', () {
    test('mask, blend and effect resources survive the project codec', () {
      final (:project, :ids) = mainTrackProject();
      final p = UpdateClip(
        ids[1],
        (c) => c.copyWith(
          mask: ClipMask.preset(MaskShape.heart)
              .copyWith(invert: true, feather: const AnimatedValue(0.3)),
          blend: LayerBlend.screen,
          effects: [
            EffectCatalog.lut
                .create('e1')
                .copyWith(resource: 'asset:assets/luts/film.cube'),
            EffectCatalog.chromaKey.create('e2'),
          ],
        ),
      ).apply(project);
      final decoded = ProjectCodec.decodeString(ProjectCodec.encodeString(p))
          .clipById(ids[1])!;
      expect(decoded.mask!.shape, MaskShape.heart);
      expect(decoded.mask!.invert, isTrue);
      expect(decoded.mask!.feather.value, 0.3);
      expect(decoded.blend, LayerBlend.screen);
      expect(decoded.effects.first.resource, 'asset:assets/luts/film.cube');
      expect(decoded.effects.last.param('g', 0), 0.85);
    });

    test('clearing a mask with copyWith(mask: null)', () {
      const clip = Clip(id: 'c', startUs: 0, durationUs: s, mask: ClipMask());
      expect(clip.copyWith(mask: null).mask, isNull);
      expect(clip.copyWith(name: 'x').mask, isNotNull);
    });

    test('mapAnimated shifts mask keyframes with the clip', () {
      final clip = Clip(
        id: 'c',
        startUs: 0,
        durationUs: 4 * s,
        mask: const ClipMask().copyWith(
          x: const AnimatedValue(0).setKeyframe(2 * s, 0.5),
        ),
      );
      final shifted = clip.mapAnimated((v) => v.shifted(-s));
      expect(shifted.mask!.x.keyframes.single.timeUs, s);
    });

    test('generated specs: curves default to identity, HSL has 24 params', () {
      expect(EffectCatalog.curves.params.length, 20);
      final identity = EffectCatalog.curves.create('c');
      expect(identity.param('master2', 0), 0.5);
      expect(EffectCatalog.hsl.params.length, 24);
      expect(EffectCatalog.byType('color.wheels'), same(EffectCatalog.wheels));
      expect(EffectCatalog.byType('nope'), isNull);
    });
  });

  group('Render plan', () {
    test('adjustment layers compile only when they have effects', () {
      final (:project, ids: _) = mainTrackProject();
      final add = AddGraphic.adjustment(atUs: s);
      var p = add.apply(project);
      final clip = p.clipById(add.clipId)!;
      expect(clip.kind, ClipKind.adjustment);
      expect(p.findClip(add.clipId)!.track.magnetic, isFalse);
      expect(RenderPlan.compile(p).videoLayers.length, 1);

      p = UpdateClip(
        add.clipId,
        (c) => c.copyWith(effects: [EffectCatalog.vibrance.create('v')]),
      ).apply(p);
      final plan = RenderPlan.compile(p);
      final adj = plan.videoLayers.last.segments.single;
      expect(adj.kind, SegmentKind.adjustment);
      expect(adj.effects.single.type, 'adjust.vibrance');
      expect(adj.toJson()['kind'], 'adjustment');
    });

    test(
      'segments carry mask, blend and HDR transfer; LUTs need a resource',
      () {
        const hdr = MediaAsset(
          id: 'h',
          uri: 'content://media/h',
          name: 'h.mp4',
          kind: MediaKind.video,
          durationUs: 5 * s,
          width: 3840,
          height: 2160,
          hasVideo: true,
          colorTransfer: 'hlg',
        );
        final add = AddMedia([hdr], atUs: 0);
        var p = add.apply(emptyProject());
        final id = add.clipIds.single;
        p = UpdateClip(
          id,
          (c) => c.copyWith(
            mask: const ClipMask(),
            blend: LayerBlend.multiply,
            effects: [EffectCatalog.lut.create('no-resource')],
          ),
        ).apply(p);
        final plan = RenderPlan.compile(p);
        final seg = plan.videoLayers.single.segments.single;
        expect(seg.mask, isNotNull);
        expect(seg.blend, LayerBlend.multiply);
        expect(seg.effects, isEmpty, reason: 'a LUT without a file is skipped');
        expect(seg.colorTransfer, 'hlg');
        expect(plan.hdrTransfer, 'hlg');
        final json = seg.toJson();
        expect(json['blend'], 'multiply');
        expect((json['mask'] as Map)['shape'], 'circle');
        expect(json['colorTransfer'], 'hlg');
      },
    );
  });

  group('Colour tables', () {
    test('an identity cube maps colours to themselves', () {
      final lines = ['LUT_3D_SIZE 2'];
      for (var b = 0; b < 2; b++) {
        for (var g = 0; g < 2; g++) {
          for (var r = 0; r < 2; r++) {
            lines.add('$r $g $b');
          }
        }
      }
      final lut = CubeLut.parse(lines.join('\n'));
      final out = [0.0, 0.0, 0.0];
      lut.apply(0.25, 0.5, 0.75, out);
      expect(out[0], closeTo(0.25, 1e-6));
      expect(out[1], closeTo(0.5, 1e-6));
      expect(out[2], closeTo(0.75, 1e-6));
    });

    test('malformed cubes are rejected', () {
      expect(() => CubeLut.parse('0 0 0'), throwsFormatException);
      expect(
        () => CubeLut.parse('LUT_3D_SIZE 2\n0 0 0'),
        throwsFormatException,
      );
      expect(() => CubeLut.parse('LUT_1D_SIZE 4'), throwsFormatException);
    });

    test('monotone curve: identity, endpoints and no overshoot', () {
      final identity = MonotoneCurve([0, 0.25, 0.5, 0.75, 1]);
      for (final x in [0.0, 0.1, 0.33, 0.5, 0.9, 1.0]) {
        expect(identity.at(x), closeTo(x, 1e-9));
      }
      final s = MonotoneCurve([0, 0.1, 0.5, 0.9, 1]);
      var last = -1.0;
      for (var i = 0; i <= 100; i++) {
        final v = s.at(i / 100);
        expect(v, greaterThanOrEqualTo(last));
        last = v;
      }
      final step = MonotoneCurve([0, 0, 1, 1, 1]);
      for (var i = 0; i <= 20; i++) {
        expect(step.at(i / 20), inInclusiveRange(0.0, 1.0));
      }
    });
  });
}
