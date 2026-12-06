import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';
import 'package:just_video_engine/src/compositor/compositor.dart';

const s = usPerSecond;

class _Sources implements CompositorSources {
  _Sources(this.images);

  final Map<String, SourceImage> images;

  @override
  SourceImage? imageOf(RenderSegment segment, int timeUs) => images[segment.clipId];

  @override
  LutTexture? lut(String resource) => null;

  @override
  ui.Image? matte(String resource, int sourceUs) => null;
}

RenderPlan plan(List<List<RenderSegment>> layers, {int background = 0xFF000000}) => RenderPlan(
  width: 64,
  height: 32,
  frameRate: const FrameRate(30),
  backgroundColor: background,
  durationUs: 4 * s,
  videoLayers: [for (final l in layers) RenderLayer(trackId: 't', segments: l)],
  audioLayers: const [],
);

RenderSegment solid(
  String id,
  int color, {
  List<RenderEffect> effects = const [],
  LayerBlend blend = LayerBlend.normal,
  ClipMask? mask,
  RenderTransition? tin,
}) => RenderSegment(
  clipId: id,
  kind: SegmentKind.solid,
  startUs: 0,
  durationUs: 4 * s,
  includeVideo: true,
  color: color,
  effects: effects,
  blend: blend,
  mask: mask,
  transitionIn: tin,
);

void main() {
  late FrameCompositor compositor;

  Future<Uint8List> render(
    WidgetTester tester,
    RenderPlan p, {
    Map<String, SourceImage> images = const {},
    int t = 1000000,
  }) async {
    final image = compositor.render(p, t, 64, 32, _Sources(images));
    final data = await tester.runAsync(() => image.toByteData(format: ui.ImageByteFormat.rawRgba));
    return data!.buffer.asUint8List();
  }

  List<int> px(Uint8List rgba, int x, int y) => rgba.sublist((y * 64 + x) * 4, (y * 64 + x) * 4 + 4);

  testWidgets('composites solids, effects, masks, blends, transitions and adjustments', (tester) async {
    compositor = (await tester.runAsync(FrameCompositor.load))!;

    // A red solid fills the frame.
    var out = await render(
      tester,
      plan([
        [solid('a', 0xFFFF0000)],
      ]),
    );
    expect(px(out, 10, 10), [255, 0, 0, 255]);

    // Invert turns white black; mono turns pure red grey.
    out = await render(
      tester,
      plan([
        [
          solid('a', 0xFFFFFFFF, effects: [const RenderEffect('filter.invert', {})]),
        ],
      ]),
    );
    expect(px(out, 32, 16).take(3), everyElement(lessThan(4)));
    out = await render(
      tester,
      plan([
        [
          solid('a', 0xFFFF0000, effects: [const RenderEffect('filter.mono', {})]),
        ],
      ]),
    );
    final grey = px(out, 32, 16);
    expect(grey[0], closeTo(grey[1], 2));
    expect(grey[0], closeTo(0.2126 * 255, 3));

    // A circle mask keeps the centre and leaves the corners to the background.
    out = await render(
      tester,
      plan([
        [
          solid(
            'a',
            0xFF00FF00,
            mask: const ClipMask(shape: MaskShape.circle, width: AnimatedValue(0.5), height: AnimatedValue(0.5)),
          ),
        ],
      ], background: 0xFF0000FF),
    );
    expect(px(out, 32, 16), [0, 255, 0, 255]);
    expect(px(out, 1, 1), [0, 0, 255, 255]);

    // Multiply: mid grey under red gives dark red.
    out = await render(
      tester,
      plan([
        [solid('base', 0xFF808080)],
        [solid('top', 0xFFFF0000, blend: LayerBlend.multiply)],
      ]),
    );
    expect(px(out, 32, 16)[0], closeTo(128, 3));
    expect(px(out, 32, 16)[1], lessThan(4));

    // A dissolve half way through mixes the two.
    out = await render(
      tester,
      plan([
        [solid('base', 0xFF000000)],
        [solid('top', 0xFFFFFFFF, tin: const RenderTransition('dissolve', 2000000, onTop: true))],
      ]),
      t: 1000000,
    );
    expect(px(out, 32, 16)[0], closeTo(128, 4));

    // An adjustment layer re-grades what is beneath it.
    out = await render(
      tester,
      plan([
        [solid('base', 0xFF0000FF)],
        [
          RenderSegment(
            clipId: 'adj',
            kind: SegmentKind.adjustment,
            startUs: 0,
            durationUs: 4 * s,
            effects: const [RenderEffect('filter.invert', {})],
          ),
        ],
      ]),
    );
    expect(px(out, 32, 16), [255, 255, 0, 255]);
  });

  testWidgets('places pictures with fit, rotation and crop', (tester) async {
    compositor = (await tester.runAsync(FrameCompositor.load))!;
    // 2×1 picture: left green, right blue.
    final pic = (await tester.runAsync(
      () => imageFromRgba(Uint8List.fromList([0, 255, 0, 255, 0, 0, 255, 255]), 2, 1),
    ))!;
    RenderSegment picture({FitMode fit = FitMode.stretch, CropRect crop = CropRect.none}) => RenderSegment(
      clipId: 'p',
      kind: SegmentKind.image,
      startUs: 0,
      durationUs: 4 * s,
      includeVideo: true,
      transform: ClipTransform(fit: fit),
      crop: crop,
    );

    var out = await render(
      tester,
      plan([
        [picture()],
      ]),
      images: {'p': SourceImage(pic)},
    );
    expect(px(out, 4, 16).take(3), [0, 255, 0]);
    expect(px(out, 60, 16).take(3), [0, 0, 255]);

    // Turned 90° clockwise, the left half (green) is on top.
    out = await render(
      tester,
      plan([
        [picture()],
      ]),
      images: {'p': SourceImage(pic, rotation: 90)},
    );
    expect(px(out, 32, 4).take(3), [0, 255, 0]);
    expect(px(out, 32, 28).take(3), [0, 0, 255]);

    // Cropping away the right half leaves only green.
    out = await render(
      tester,
      plan([
        [picture(crop: const CropRect(right: 0.5))],
      ]),
      images: {'p': SourceImage(pic)},
    );
    expect(px(out, 60, 16).take(3), [0, 255, 0]);

    // Fit: a 2:1 picture in a 2:1 canvas fills it; flipped, blue is left.
    out = await render(
      tester,
      plan([
        [
          RenderSegment(
            clipId: 'p',
            kind: SegmentKind.image,
            startUs: 0,
            durationUs: 4 * s,
            includeVideo: true,
            transform: const ClipTransform(flipX: true),
          ),
        ],
      ]),
      images: {'p': SourceImage(pic)},
    );
    expect(px(out, 4, 16).take(3), [0, 0, 255]);
  });
}
