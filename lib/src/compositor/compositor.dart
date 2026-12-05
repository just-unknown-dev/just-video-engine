import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:just_video_core/just_video_core.dart';

import 'grade.dart';
import 'pose.dart';

/// A decoded picture of a segment, as the compositor samples it.
class SourceImage {
  const SourceImage(this.image, {this.rotation = 0, this.sourceSpace = 0});

  final ui.Image image;

  /// Clockwise rotation that turns [image] upright (video display rotation).
  final int rotation;

  /// 0 = SDR as-is, 2 = HLG signal, 3 = PQ signal.
  final double sourceSpace;
}

/// A 3D LUT as a 2D atlas of blue slices (see `lutLookup` in the shader).
class LutTexture {
  const LutTexture(this.atlas, this.size, this.tiles);

  final ui.Image atlas;
  final int size;
  final int tiles;

  /// Builds the atlas for [lut].
  static Future<LutTexture> of(CubeLut lut) async {
    final n = lut.size;
    final tiles = math.sqrt(n).ceil();
    final rows = (n / tiles).ceil();
    final w = tiles * n;
    final h = rows * n;
    final pixels = Uint8List(w * h * 4);
    for (var b = 0; b < n; b++) {
      final tx = (b % tiles) * n;
      final ty = (b ~/ tiles) * n;
      for (var g = 0; g < n; g++) {
        for (var r = 0; r < n; r++) {
          final src = ((b * n + g) * n + r) * 3;
          final dst = ((ty + g) * w + tx + r) * 4;
          for (var i = 0; i < 3; i++) {
            pixels[dst + i] = (lut.data[src + i].clamp(0.0, 1.0) * 255).round();
          }
          pixels[dst + 3] = 255;
        }
      }
    }
    return LutTexture(await imageFromRgba(pixels, w, h), n, tiles);
  }
}

/// What the compositor needs for a frame, decoded beforehand by the engine.
abstract interface class CompositorSources {
  /// The picture of [segment] at timeline time [timeUs]; null to skip it.
  SourceImage? imageOf(RenderSegment segment, int timeUs);

  /// The atlas of a `.cube` resource, once loaded.
  LutTexture? lut(String resource);

  /// The subject matte of a `key.matte` resource at a source time (mask in
  /// the red channel), once loaded.
  ui.Image? matte(String resource, int sourceUs);
}

/// RGBA pixels (rows top first) as an image.
Future<ui.Image> imageFromRgba(Uint8List pixels, int width, int height) {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(pixels, width, height, ui.PixelFormat.rgba8888, completer.complete);
  return completer.future;
}

/// Source time played at segment-local time [local], honouring speed ramps.
int sourceTimeOf(RenderSegment s, int local) {
  final ramp = s.speedRamp;
  if (ramp == null || s.durationUs <= 0) return s.sourceStartUs + (local * s.speed).round();
  final f = ramp.sourceFractionAt(local / s.durationUs);
  return s.sourceStartUs + (f * s.sourceDurationUs).round();
}

/// Draws frames of a [RenderPlan] with the layer shader on the GPU: the
/// Flutter-side counterpart of the Android `LayerCompositorProgram`, shared
/// by the desktop and web engines. Preview and export use the same code.
class FrameCompositor {
  FrameCompositor._(this._program, this._blank);

  static Future<FrameCompositor> load() async {
    ui.FragmentProgram program;
    try {
      program = await ui.FragmentProgram.fromAsset('packages/just_video_engine/shaders/layer.frag');
    } on Exception {
      // The package's own tests see its assets without the package prefix.
      program = await ui.FragmentProgram.fromAsset('shaders/layer.frag');
    }
    final blank = await imageFromRgba(Uint8List.fromList([0, 0, 0, 0]), 1, 1);
    return FrameCompositor._(program, blank);
  }

  final ui.FragmentProgram _program;
  final ui.Image _blank;
  final Grade _grade = Grade();
  ui.Image? _curves;
  List<double>? _curvesKey;

  static const _blendModes = [
    'normal', 'multiply', 'screen', 'overlay', 'softLight', 'hardLight', 'darken', 'lighten', //
    'colorDodge', 'colorBurn', 'linearBurn', 'add', 'subtract', 'difference', 'exclusion',
    'divide', 'hue', 'saturation', 'color', 'luminosity',
  ];

  static const _maskShapes = {
    MaskShape.linear: 1.0,
    MaskShape.mirror: 2.0,
    MaskShape.circle: 3.0,
    MaskShape.rectangle: 4.0,
    MaskShape.heart: 5.0,
    MaskShape.star: 6.0,
  };

  /// The frame at [timeUs], [width]×[height] pixels.
  ui.Image render(RenderPlan plan, int timeUs, int width, int height, CompositorSources sources, {int frameIndex = 0}) {
    final target = _Target(width, height);
    target.canvas.drawRect(
      Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      Paint()..color = Color(plan.backgroundColor | 0xFF000000),
    );
    for (final layer in plan.videoLayers) {
      final segment = _segmentAt(layer, timeUs);
      if (segment == null) continue;
      if (segment.kind == SegmentKind.adjustment) {
        _drawAdjustment(target, segment, timeUs, frameIndex);
      } else {
        _drawSegment(target, plan, segment, timeUs, sources, frameIndex);
      }
    }
    return target.finish();
  }

  static RenderSegment? _segmentAt(RenderLayer layer, int t) {
    for (final s in layer.segments) {
      if (t >= s.startUs && t < s.endUs) return s;
    }
    return null;
  }

  void _drawSegment(
    _Target target,
    RenderPlan plan,
    RenderSegment segment,
    int timeUs,
    CompositorSources sources,
    int frameIndex,
  ) {
    final width = target.width;
    final height = target.height;
    final pose = Pose.of(segment, timeUs);
    if (pose.alpha <= 0.001) return;
    final local = timeUs - segment.startUs;
    final grade = _grade.build(segment.effects, local, outputScale: height / 1080);

    ui.Image image;
    var rotation = 0;
    var space = 0.0;
    if (segment.kind == SegmentKind.solid) {
      image = _solid(segment.color);
    } else {
      final source = sources.imageOf(segment, timeUs);
      if (source == null) return;
      image = source.image;
      rotation = source.rotation;
      space = source.sourceSpace;
    }
    final turned = rotation % 180 != 0;
    var srcW = (turned ? image.height : image.width).toDouble();
    var srcH = (turned ? image.width : image.height).toDouble();
    final crop = segment.crop;
    if (!crop.isNone && segment.kind != SegmentKind.solid) {
      srcW = math.max(2, (srcW * crop.widthFactor).roundToDouble());
      srcH = math.max(2, (srcH * crop.heightFactor).roundToDouble());
    }

    if (grade.blurSigma > 0.05 && segment.kind != SegmentKind.solid) {
      image = _blurred(image, grade.blurSigma);
    }

    // Placement on the canvas, as on Android.
    final (fw, fh) = _fittedSize(segment, srcW, srcH, plan, width, height);
    final sw = fw * pose.scale;
    final sh = fh * pose.scale;
    final t = segment.transform;
    final blend = math.max(0, _blendModes.indexOf(segment.blend.name)).toDouble();
    final backdrop = blend > 0 ? target.snapshot() : null;

    final shader = _program.fragmentShader();
    final u = _Uniforms(shader);
    final cx = width / 2 * (1 + pose.x);
    final cy = height / 2 * (1 + pose.y);
    final a = pose.rotation * math.pi / 180;
    u
      ..v2(width.toDouble(), height.toDouble())
      ..v2(cx, cy)
      ..v2(sw.abs() / 2, sh.abs() / 2)
      ..v2(math.cos(a), math.sin(a))
      ..v2(t.flipX ? -1 : 1, t.flipY ? -1 : 1);
    final (texA, texB) = _texTransform(rotation, segment.kind == SegmentKind.solid ? CropRect.none : crop);
    u
      ..list(texA)
      ..list(texB);
    _common(u, grade, pose.alpha, space);
    _mask(u, segment.mask, local, sw.abs(), sh.abs());
    _gradeUniforms(u, grade, texA, srcW, srcH, sources, segment, local, frameIndex);
    u.f(blend);

    shader
      ..setImageSampler(0, image)
      ..setImageSampler(1, _curvesImage(grade))
      ..setImageSampler(2, _lutOf(grade, sources)?.atlas ?? _blank)
      ..setImageSampler(3, _matteOf(grade, sources, segment, local) ?? _blank)
      ..setImageSampler(4, backdrop ?? _blank);

    final bounds = _bounds(
      cx,
      cy,
      sw.abs() / 2,
      sh.abs() / 2,
      a,
    ).intersect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()));
    if (!bounds.isEmpty) target.canvas.drawRect(bounds, Paint()..shader = shader);
    target.retire(shader);
  }

  /// Re-grades everything drawn so far, within the mask, at the layer's opacity.
  void _drawAdjustment(_Target target, RenderSegment segment, int timeUs, int frameIndex) {
    final width = target.width;
    final height = target.height;
    final local = timeUs - segment.startUs;
    final opacity = segment.transform.opacity.at(local).clamp(0.0, 1.0);
    if (opacity <= 0.001) return;
    final grade = _grade.build(segment.effects, local, outputScale: height / 1080);
    var image = target.snapshot();
    if (grade.blurSigma > 0.05) image = _blurred(image, grade.blurSigma);
    final shader = _program.fragmentShader();
    final u = _Uniforms(shader)
      ..v2(width.toDouble(), height.toDouble())
      ..v2(width / 2, height / 2)
      ..v2(width / 2, height / 2)
      ..v2(1, 0)
      ..v2(1, 1)
      ..list(const [1, 0, 0, 1])
      ..list(const [0, 0]);
    _common(u, grade, opacity, 0);
    _mask(u, segment.mask, local, width.toDouble(), height.toDouble());
    _gradeUniforms(u, grade, const [1, 0, 0, 1], width.toDouble(), height.toDouble(), null, segment, local, frameIndex);
    u.f(0);
    shader
      ..setImageSampler(0, image)
      ..setImageSampler(1, _curvesImage(grade))
      ..setImageSampler(2, _blank)
      ..setImageSampler(3, _blank)
      ..setImageSampler(4, _blank);
    target.canvas.drawRect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), Paint()..shader = shader);
    target.retire(shader);
  }

  void _common(_Uniforms u, Grade g, double alpha, double space) {
    u
      ..list(g.matrix.sublist(0, 4))
      ..list(g.matrix.sublist(4, 8))
      ..list(g.matrix.sublist(8, 12))
      ..f(alpha.clamp(0.0, 1.0))
      ..f(space);
  }

  void _mask(_Uniforms u, ClipMask? mask, int local, double quadW, double quadH) {
    if (mask == null) {
      u
        ..list(const [0, 0, 0, 0])
        ..list(const [0, 0, 0, 0])
        ..v2(1, 0);
      return;
    }
    final shape = _maskShapes[mask.shape] ?? 3;
    final hw = mask.width.at(local) * quadW / 2;
    final hh = mask.height.at(local) * quadH / 2;
    final featherBase = shape <= 2 ? math.min(quadW, quadH) : 2 * math.min(hw, hh);
    final angle = mask.rotation.at(local) * math.pi / 180;
    u
      ..list([shape, mask.invert ? 1 : 0, mask.feather.at(local) * featherBase, mask.roundness.at(local)])
      ..list([mask.x.at(local) * quadW / 2, mask.y.at(local) * quadH / 2, hw, hh])
      ..v2(math.cos(angle), math.sin(angle));
  }

  void _gradeUniforms(
    _Uniforms u,
    Grade g,
    List<double> texA,
    double srcW,
    double srcH,
    CompositorSources? sources,
    RenderSegment segment,
    int local,
    int frameIndex,
  ) {
    final lut = sources == null ? null : _lutOf(g, sources);
    final matte = sources == null ? null : _matteOf(g, sources, segment, local);
    u
      ..list(g.key)
      ..list(g.keyParams)
      ..list(g.tone)
      ..v2(g.highlights, g.shadows)
      ..f(g.wheelsOn ? 1 : 0)
      ..list(g.lift)
      ..list(g.gammaInv)
      ..list(g.gain)
      ..f(g.hslOn ? 1 : 0)
      ..list(g.hslH.sublist(0, 4))
      ..list(g.hslH.sublist(4))
      ..list(g.hslS.sublist(0, 4))
      ..list(g.hslS.sublist(4))
      ..list(g.hslL.sublist(0, 4))
      ..list(g.hslL.sublist(4))
      ..f(g.curves != null ? 1 : 0)
      ..f(lut != null ? g.lutMix : 0)
      ..list(
        lut == null
            ? const [2, 1, 2, 2]
            : [lut.size.toDouble(), lut.tiles.toDouble(), lut.atlas.width.toDouble(), lut.atlas.height.toDouble()],
      )
      ..f(g.sharpen)
      // One source pixel along each quad axis, in texture coordinates.
      ..v2(texA[0] / srcW, texA[1] / srcW)
      ..v2(texA[2] / srcH, texA[3] / srcH)
      ..list([...g.vignette, 0])
      ..list([g.grain[0], g.grain[1], (frameIndex % 997) * 7.31, 0])
      ..f(matte != null ? 1 : 0);
    final crop = segment.crop;
    u
      ..list([crop.left, crop.top, crop.widthFactor, crop.heightFactor])
      ..list([...g.matte, 0]);
  }

  LutTexture? _lutOf(Grade g, CompositorSources sources) {
    final r = g.lutResource;
    return r == null || g.lutMix <= 0 ? null : sources.lut(r);
  }

  ui.Image? _matteOf(Grade g, CompositorSources sources, RenderSegment segment, int local) {
    final r = g.matteResource;
    return r == null ? null : sources.matte(r, sourceTimeOf(segment, local));
  }

  final Map<int, ui.Image> _solids = {};

  /// A 1×1 image of [argb], so solids are graded and masked like pictures.
  ui.Image _solid(int argb) => _solids.putIfAbsent(argb, () {
    if (_solids.length > 64) _solids.remove(_solids.keys.first)?.dispose();
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(
      const Rect.fromLTWH(0, 0, 1, 1),
      Paint()
        ..color = Color(argb)
        ..blendMode = BlendMode.src,
    );
    return _rasterize(recorder, 1, 1);
  });

  /// The curves table (256×1, master then each channel), redrawn when the
  /// curve points change.
  ui.Image _curvesImage(Grade g) {
    final values = g.curves;
    if (values == null) return _blank;
    final key = _curvesKey;
    if (_curves != null && key != null && _same(key, values)) return _curves!;
    final master = MonotoneCurve(values.sublist(0, 5));
    final channels = [for (var c = 1; c < 4; c++) MonotoneCurve(values.sublist(c * 5, c * 5 + 5))];
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final paint = Paint()..isAntiAlias = false;
    for (var x = 0; x < 256; x++) {
      final m = master.at(x / 255);
      int v(int c) => (channels[c].at(m) * 255).round().clamp(0, 255);
      paint.color = Color.fromARGB(255, v(0), v(1), v(2));
      canvas.drawRect(Rect.fromLTWH(x.toDouble(), 0, 1, 1), paint);
    }
    _curves?.dispose();
    _curves = _rasterize(recorder, 256, 1);
    _curvesKey = List.of(values);
    return _curves!;
  }

  static bool _same(List<double> a, List<double> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if ((a[i] - b[i]).abs() > 1e-5) return false;
    }
    return true;
  }

  /// [image] blurred like the Android engine: sigma in source pixels at 1080p.
  ui.Image _blurred(ui.Image image, double sigma) {
    final longSide = math.max(image.width, image.height);
    final scale = math.min(1.0, 720 / longSide);
    final bw = image.width * scale;
    final s = (sigma * math.max(0.25, bw / 1080) * 1.5 / scale).clamp(0.5, 400.0);
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawImage(
      image,
      Offset.zero,
      Paint()..imageFilter = ui.ImageFilter.blur(sigmaX: s, sigmaY: s, tileMode: TileMode.clamp),
    );
    return _rasterize(recorder, image.width, image.height);
  }

  static (double, double) _fittedSize(RenderSegment s, double srcW, double srcH, RenderPlan plan, int w, int h) {
    final fit = s.transform.fit;
    if (s.kind == SegmentKind.solid || fit == FitMode.stretch) return (w.toDouble(), h.toDouble());
    if (fit == FitMode.none) {
      final k = w / plan.width;
      return (srcW * k, srcH * k);
    }
    final fx = w / srcW;
    final fy = h / srcH;
    final f = fit == FitMode.fill ? math.max(fx, fy) : math.min(fx, fy);
    return (srcW * f, srcH * f);
  }

  /// Quad uv (y down) → texture uv for a crop (display orientation) and a
  /// clockwise display rotation of the stored image. Columns of the 2×2,
  /// then the offset.
  static (List<double>, List<double>) _texTransform(int rotation, CropRect c) {
    final l = c.left;
    final tp = c.top;
    final wf = c.widthFactor;
    final hf = c.heightFactor;
    // texU = a00·u + a01·v + bU, texV = a10·u + a11·v + bV.
    return switch (((rotation % 360) + 360) % 360) {
      90 => ([0.0, -wf, hf, 0.0], [tp, 1 - l]),
      180 => ([-wf, 0.0, 0.0, -hf], [1 - l, 1 - tp]),
      270 => ([0.0, wf, -hf, 0.0], [1 - tp, l]),
      _ => ([wf, 0.0, 0.0, hf], [l, tp]),
    };
  }

  static Rect _bounds(double cx, double cy, double hw, double hh, double angle) {
    final c = math.cos(angle).abs();
    final s = math.sin(angle).abs();
    final ex = hw * c + hh * s + 1;
    final ey = hw * s + hh * c + 1;
    return Rect.fromLTRB(cx - ex, cy - ey, cx + ex, cy + ey);
  }

  void dispose() {
    _curves?.dispose();
    for (final i in _solids.values) {
      i.dispose();
    }
    _solids.clear();
    _blank.dispose();
  }
}

/// The recording as an image, releasing the picture straight away.
ui.Image _rasterize(ui.PictureRecorder recorder, int width, int height) {
  final picture = recorder.endRecording();
  final image = picture.toImageSync(width, height);
  picture.dispose();
  return image;
}

/// The picture being drawn; [snapshot] turns it into an image (the backdrop
/// for blend modes and adjustment layers) and carries on drawing over it.
class _Target {
  _Target(this.width, this.height);

  final int width;
  final int height;
  ui.PictureRecorder _recorder = ui.PictureRecorder();
  late Canvas canvas = Canvas(_recorder);

  ui.Image snapshot() {
    final picture = _recorder.endRecording();
    final image = picture.toImageSync(width, height);
    picture.dispose();
    _recorder = ui.PictureRecorder();
    canvas = Canvas(_recorder)..drawImage(image, Offset.zero, Paint());
    return image;
  }

  /// Shaders drawn with so far. They are disposed once the picture is
  /// rasterised: on the web the shader's uniform buffer is used in place, so
  /// disposing it right after drawing would leave the picture reading freed
  /// memory.
  final List<ui.FragmentShader> _shaders = [];

  void retire(ui.FragmentShader shader) => _shaders.add(shader);

  ui.Image finish() {
    // Pictures are released now rather than when collected: on the web they
    // keep their images (and the video frames behind them) alive.
    final picture = _recorder.endRecording();
    final image = picture.toImageSync(width, height);
    picture.dispose();
    for (final s in _shaders) {
      s.dispose();
    }
    _shaders.clear();
    return image;
  }
}

/// Writes shader floats in declaration order.
class _Uniforms {
  _Uniforms(this._shader);

  final ui.FragmentShader _shader;
  int _i = 0;

  void f(double v) => _shader.setFloat(_i++, v);

  void v2(double a, double b) {
    f(a);
    f(b);
  }

  void list(List<double> values) {
    for (final v in values) {
      f(v);
    }
  }
}
