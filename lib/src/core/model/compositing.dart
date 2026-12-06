import 'animated.dart';

/// How a layer combines with what is beneath it. Formulas follow the W3C
/// Compositing and Blending spec (separable modes per channel, the last four
/// on hue / saturation / luminosity).
enum LayerBlend {
  normal('Normal'),
  multiply('Multiply'),
  screen('Screen'),
  overlay('Overlay'),
  softLight('Soft light'),
  hardLight('Hard light'),
  darken('Darken'),
  lighten('Lighten'),
  colorDodge('Colour dodge'),
  colorBurn('Colour burn'),
  linearBurn('Linear burn'),
  add('Add'),
  subtract('Subtract'),
  difference('Difference'),
  exclusion('Exclusion'),
  divide('Divide'),
  hue('Hue'),
  saturation('Saturation'),
  color('Colour'),
  luminosity('Luminosity');

  const LayerBlend(this.label);

  final String label;

  static LayerBlend fromName(Object? name) =>
      LayerBlend.values.firstWhere((b) => b.name == name, orElse: () => normal);
}

enum MaskShape {
  /// Everything on one side of a line through the centre.
  linear('Linear'),

  /// A band of [ClipMask.height] around a line through the centre.
  mirror('Mirror'),
  circle('Circle'),
  rectangle('Rectangle'),
  heart('Heart'),
  star('Star');

  const MaskShape(this.label);

  final String label;

  /// Whether the shape has a separate width and height.
  bool get hasSize => this != linear;

  static MaskShape fromName(Object? name) =>
      MaskShape.values.firstWhere((s) => s.name == name, orElse: () => circle);
}

/// A shape that limits where a clip is visible, in the clip's own frame (it
/// moves, scales and rotates with the clip).
///
/// [x]/[y] offset the shape centre from the clip centre in half-clip units
/// (like [ClipTransform] on the canvas); [width]/[height] are fractions of the
/// clip size; [rotation] is clockwise degrees; [feather] softens the edge
/// (fraction of the shape's smaller side); [roundness] rounds rectangle
/// corners.
class ClipMask {
  const ClipMask({
    this.shape = MaskShape.circle,
    this.x = const AnimatedValue(0),
    this.y = const AnimatedValue(0),
    this.width = const AnimatedValue(0.6),
    this.height = const AnimatedValue(0.6),
    this.rotation = const AnimatedValue(0),
    this.feather = const AnimatedValue(0.1),
    this.roundness = const AnimatedValue(0),
    this.invert = false,
  });

  final MaskShape shape;
  final AnimatedValue x;
  final AnimatedValue y;
  final AnimatedValue width;
  final AnimatedValue height;
  final AnimatedValue rotation;
  final AnimatedValue feather;
  final AnimatedValue roundness;
  final bool invert;

  /// A sensible starting mask of [shape].
  factory ClipMask.preset(MaskShape shape) => switch (shape) {
    MaskShape.linear => const ClipMask(
      shape: MaskShape.linear,
      feather: AnimatedValue(0.05),
    ),
    MaskShape.mirror => const ClipMask(
      shape: MaskShape.mirror,
      height: AnimatedValue(0.4),
      feather: AnimatedValue(0.05),
    ),
    MaskShape.rectangle => const ClipMask(
      shape: MaskShape.rectangle,
      width: AnimatedValue(0.7),
      height: AnimatedValue(0.5),
    ),
    _ => ClipMask(shape: shape),
  };

  ClipMask copyWith({
    MaskShape? shape,
    AnimatedValue? x,
    AnimatedValue? y,
    AnimatedValue? width,
    AnimatedValue? height,
    AnimatedValue? rotation,
    AnimatedValue? feather,
    AnimatedValue? roundness,
    bool? invert,
  }) => ClipMask(
    shape: shape ?? this.shape,
    x: x ?? this.x,
    y: y ?? this.y,
    width: width ?? this.width,
    height: height ?? this.height,
    rotation: rotation ?? this.rotation,
    feather: feather ?? this.feather,
    roundness: roundness ?? this.roundness,
    invert: invert ?? this.invert,
  );

  ClipMask mapValues(AnimatedValue Function(AnimatedValue) f) => copyWith(
    x: f(x),
    y: f(y),
    width: f(width),
    height: f(height),
    rotation: f(rotation),
    feather: f(feather),
    roundness: f(roundness),
  );

  /// Keyed access for generic UI (sliders, keyframe toggles).
  static const keys = [
    'x',
    'y',
    'width',
    'height',
    'rotation',
    'feather',
    'roundness',
  ];

  AnimatedValue value(String key) => switch (key) {
    'x' => x,
    'y' => y,
    'width' => width,
    'height' => height,
    'rotation' => rotation,
    'feather' => feather,
    'roundness' => roundness,
    _ => throw ArgumentError.value(key, 'key'),
  };

  ClipMask withValue(String key, AnimatedValue v) => switch (key) {
    'x' => copyWith(x: v),
    'y' => copyWith(y: v),
    'width' => copyWith(width: v),
    'height' => copyWith(height: v),
    'rotation' => copyWith(rotation: v),
    'feather' => copyWith(feather: v),
    'roundness' => copyWith(roundness: v),
    _ => throw ArgumentError.value(key, 'key'),
  };

  Map<String, Object?> toJson() => {
    'shape': shape.name,
    'x': x.toJson(),
    'y': y.toJson(),
    'width': width.toJson(),
    'height': height.toJson(),
    'rotation': rotation.toJson(),
    'feather': feather.toJson(),
    'roundness': roundness.toJson(),
    if (invert) 'invert': true,
  };

  static ClipMask? fromJson(Object? json) {
    if (json is! Map) return null;
    final m = json.cast<String, dynamic>();
    return ClipMask(
      shape: MaskShape.fromName(m['shape']),
      x: AnimatedValue.fromJson(m['x'], 0),
      y: AnimatedValue.fromJson(m['y'], 0),
      width: AnimatedValue.fromJson(m['width'], 0.6),
      height: AnimatedValue.fromJson(m['height'], 0.6),
      rotation: AnimatedValue.fromJson(m['rotation'], 0),
      feather: AnimatedValue.fromJson(m['feather'], 0.1),
      roundness: AnimatedValue.fromJson(m['roundness'], 0),
      invert: m['invert'] as bool? ?? false,
    );
  }
}
