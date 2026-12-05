import 'animated.dart';
import 'clip_parts.dart';
import 'compositing.dart';
import 'effect.dart';
import 'speed_ramp.dart';
import 'text_content.dart';
import 'transition.dart';

export 'clip_parts.dart';
export 'compositing.dart';
export 'speed_ramp.dart';
export 'text_content.dart';
export 'transition.dart';

/// How a visual clip is sized onto the canvas before its own scale applies.
enum FitMode {
  /// Whole frame visible, letter/pillar-boxed.
  fit,

  /// Canvas fully covered, frame cropped.
  fill,

  /// Frame stretched to the canvas, aspect ratio ignored.
  stretch,

  /// Natural size: one image pixel per canvas pixel (text and stickers).
  none;

  static FitMode fromName(Object? name) =>
      FitMode.values.firstWhere((m) => m.name == name, orElse: () => fit);
}

/// Placement of a visual clip on the canvas.
///
/// [x]/[y] offset the clip centre from the canvas centre in half-canvas units
/// (`x = 1` puts the centre on the right edge, `y = 1` on the bottom edge).
/// [rotation] is clockwise degrees. [scale] multiplies the [fit] size.
class ClipTransform {
  const ClipTransform({
    this.x = const AnimatedValue(0),
    this.y = const AnimatedValue(0),
    this.scale = const AnimatedValue(1),
    this.rotation = const AnimatedValue(0),
    this.opacity = const AnimatedValue(1),
    this.flipX = false,
    this.flipY = false,
    this.fit = FitMode.fit,
  });

  final AnimatedValue x;
  final AnimatedValue y;
  final AnimatedValue scale;
  final AnimatedValue rotation;
  final AnimatedValue opacity;
  final bool flipX;
  final bool flipY;
  final FitMode fit;

  static const identity = ClipTransform();

  bool get isIdentity =>
      x == const AnimatedValue(0) &&
      y == const AnimatedValue(0) &&
      scale == const AnimatedValue(1) &&
      rotation == const AnimatedValue(0) &&
      opacity == const AnimatedValue(1) &&
      !flipX &&
      !flipY &&
      fit == FitMode.fit;

  bool get isAnimated =>
      x.isAnimated ||
      y.isAnimated ||
      scale.isAnimated ||
      rotation.isAnimated ||
      opacity.isAnimated;

  ClipTransform copyWith({
    AnimatedValue? x,
    AnimatedValue? y,
    AnimatedValue? scale,
    AnimatedValue? rotation,
    AnimatedValue? opacity,
    bool? flipX,
    bool? flipY,
    FitMode? fit,
  }) => ClipTransform(
    x: x ?? this.x,
    y: y ?? this.y,
    scale: scale ?? this.scale,
    rotation: rotation ?? this.rotation,
    opacity: opacity ?? this.opacity,
    flipX: flipX ?? this.flipX,
    flipY: flipY ?? this.flipY,
    fit: fit ?? this.fit,
  );

  ClipTransform mapValues(AnimatedValue Function(AnimatedValue) f) => copyWith(
    x: f(x),
    y: f(y),
    scale: f(scale),
    rotation: f(rotation),
    opacity: f(opacity),
  );

  Map<String, Object?> toJson() => {
    'x': x.toJson(),
    'y': y.toJson(),
    'scale': scale.toJson(),
    'rotation': rotation.toJson(),
    'opacity': opacity.toJson(),
    if (flipX) 'flipX': true,
    if (flipY) 'flipY': true,
    if (fit != FitMode.fit) 'fit': fit.name,
  };

  static ClipTransform fromJson(Map<String, dynamic>? json) {
    if (json == null) return identity;
    return ClipTransform(
      x: AnimatedValue.fromJson(json['x'], 0),
      y: AnimatedValue.fromJson(json['y'], 0),
      scale: AnimatedValue.fromJson(json['scale'], 1),
      rotation: AnimatedValue.fromJson(json['rotation'], 0),
      opacity: AnimatedValue.fromJson(json['opacity'], 1),
      flipX: json['flipX'] as bool? ?? false,
      flipY: json['flipY'] as bool? ?? false,
      fit: FitMode.fromName(json['fit']),
    );
  }
}

enum ClipKind {
  /// Plays (part of) a [MediaAsset].
  media,

  /// A solid colour card.
  solid,

  /// Styled text, drawn by the app into an image.
  text,

  /// An emoji or shape, drawn by the app into an image.
  sticker,

  /// Applies its effects (and mask) to every layer beneath it.
  adjustment;

  bool get isGraphic => this == text || this == sticker;

  /// Clips that only live on overlay tracks and have no source media.
  bool get isOverlayOnly => isGraphic || this == adjustment;

  static ClipKind fromName(Object? name) =>
      ClipKind.values.firstWhere((k) => k.name == name, orElse: () => media);
}

const Object _keep = Object();

/// A piece of the timeline.
///
/// The clip occupies `[startUs, startUs + durationUs)` on its track and plays
/// source media from [sourceStartUs] at [speed] (shaped by an optional
/// [speedRamp]), consuming [sourceDurationUs] of source.
class Clip {
  const Clip({
    required this.id,
    required this.startUs,
    required this.durationUs,
    this.kind = ClipKind.media,
    this.assetId,
    this.name = '',
    this.sourceStartUs = 0,
    this.speed = 1,
    this.speedRamp,
    this.volume = const AnimatedValue(1),
    this.muted = false,
    this.fadeInUs = 0,
    this.fadeOutUs = 0,
    this.transform = ClipTransform.identity,
    this.crop = CropRect.none,
    this.effects = const [],
    this.color = 0xFF000000,
    this.transitionIn,
    this.reversedFrom,
    this.text,
    this.sticker,
    this.mask,
    this.blend = LayerBlend.normal,
  });

  final String id;
  final ClipKind kind;
  final String? assetId;
  final String name;
  final int startUs;
  final int durationUs;
  final int sourceStartUs;
  final double speed;

  /// Optional variable speed on top of [speed].
  final SpeedRamp? speedRamp;
  final AnimatedValue volume;
  final bool muted;
  final int fadeInUs;
  final int fadeOutUs;
  final ClipTransform transform;
  final CropRect crop;
  final List<Effect> effects;

  /// ARGB colour for [ClipKind.solid].
  final int color;

  /// Transition from the previous clip on a magnetic track; this clip then
  /// overlaps the previous one by the transition's duration.
  final Transition? transitionIn;
  final ReversedFrom? reversedFrom;

  /// Content of a [ClipKind.text] clip.
  final TextContent? text;

  /// Content of a [ClipKind.sticker] clip.
  final StickerContent? sticker;

  /// Limits where the clip is visible (or, for adjustment clips, where its
  /// effects apply).
  final ClipMask? mask;

  /// How the clip combines with the layers beneath it.
  final LayerBlend blend;

  int get endUs => startUs + durationUs;

  /// Timeline time per unit of source time at base speed 1 (1 without ramp).
  double get rampFactor => speedRamp?.timeFactor ?? 1;

  int get sourceDurationUs => (durationUs * speed / rampFactor).round();
  int get sourceEndUs => sourceStartUs + sourceDurationUs;

  /// Timeline duration needed to play [sourceUs] of source at this speed.
  int timelineDurationFor(int sourceUs) =>
      (sourceUs * rampFactor / speed).round();

  bool containsTime(int timeUs) => timeUs >= startUs && timeUs < endUs;

  /// Source position played at timeline position [timelineUs].
  int sourceTimeAt(int timelineUs) {
    final ramp = speedRamp;
    if (ramp == null) {
      return sourceStartUs + ((timelineUs - startUs) * speed).round();
    }
    if (durationUs <= 0) return sourceStartUs;
    final f = ramp.sourceFractionAt((timelineUs - startUs) / durationUs);
    return sourceStartUs + (f * sourceDurationUs).round();
  }

  /// Timeline time relative to the clip start (what keyframes use).
  int localTime(int timelineUs) => timelineUs - startUs;

  Clip copyWith({
    String? id,
    String? name,
    String? assetId,
    int? startUs,
    int? durationUs,
    int? sourceStartUs,
    double? speed,
    Object? speedRamp = _keep,
    AnimatedValue? volume,
    bool? muted,
    int? fadeInUs,
    int? fadeOutUs,
    ClipTransform? transform,
    CropRect? crop,
    List<Effect>? effects,
    int? color,
    Object? transitionIn = _keep,
    Object? reversedFrom = _keep,
    TextContent? text,
    StickerContent? sticker,
    Object? mask = _keep,
    LayerBlend? blend,
  }) => Clip(
    id: id ?? this.id,
    kind: kind,
    assetId: assetId ?? this.assetId,
    name: name ?? this.name,
    startUs: startUs ?? this.startUs,
    durationUs: durationUs ?? this.durationUs,
    sourceStartUs: sourceStartUs ?? this.sourceStartUs,
    speed: speed ?? this.speed,
    speedRamp: identical(speedRamp, _keep)
        ? this.speedRamp
        : speedRamp as SpeedRamp?,
    volume: volume ?? this.volume,
    muted: muted ?? this.muted,
    fadeInUs: fadeInUs ?? this.fadeInUs,
    fadeOutUs: fadeOutUs ?? this.fadeOutUs,
    transform: transform ?? this.transform,
    crop: crop ?? this.crop,
    effects: effects ?? this.effects,
    color: color ?? this.color,
    transitionIn: identical(transitionIn, _keep)
        ? this.transitionIn
        : transitionIn as Transition?,
    reversedFrom: identical(reversedFrom, _keep)
        ? this.reversedFrom
        : reversedFrom as ReversedFrom?,
    text: text ?? this.text,
    sticker: sticker ?? this.sticker,
    mask: identical(mask, _keep) ? this.mask : mask as ClipMask?,
    blend: blend ?? this.blend,
  );

  /// Applies [f] to every keyframed value the clip owns.
  Clip mapAnimated(AnimatedValue Function(AnimatedValue) f) => copyWith(
    volume: f(volume),
    transform: transform.mapValues(f),
    effects: [for (final e in effects) e.mapParams(f)],
    mask: mask?.mapValues(f),
  );

  Map<String, Object?> toJson() => {
    'id': id,
    if (kind != ClipKind.media) 'kind': kind.name,
    if (assetId != null) 'assetId': assetId,
    if (name.isNotEmpty) 'name': name,
    'startUs': startUs,
    'durationUs': durationUs,
    if (sourceStartUs != 0) 'sourceStartUs': sourceStartUs,
    if (speed != 1) 'speed': speed,
    if (speedRamp != null) 'speedRamp': speedRamp!.toJsonWithName(),
    if (volume != const AnimatedValue(1)) 'volume': volume.toJson(),
    if (muted) 'muted': true,
    if (fadeInUs != 0) 'fadeInUs': fadeInUs,
    if (fadeOutUs != 0) 'fadeOutUs': fadeOutUs,
    if (!transform.isIdentity) 'transform': transform.toJson(),
    if (!crop.isNone) 'crop': crop.toJson(),
    if (effects.isNotEmpty) 'effects': [for (final e in effects) e.toJson()],
    if (kind == ClipKind.solid) 'color': color,
    if (transitionIn != null) 'transitionIn': transitionIn!.toJson(),
    if (reversedFrom != null) 'reversedFrom': reversedFrom!.toJson(),
    if (text != null) 'text': text!.toJson(),
    if (sticker != null) 'sticker': sticker!.toJson(),
    if (mask != null) 'mask': mask!.toJson(),
    if (blend != LayerBlend.normal) 'blend': blend.name,
  };

  static Clip fromJson(Map<String, dynamic> json) => Clip(
    id: json['id'] as String,
    kind: ClipKind.fromName(json['kind']),
    assetId: json['assetId'] as String?,
    name: json['name'] as String? ?? '',
    startUs: (json['startUs'] as num).toInt(),
    durationUs: (json['durationUs'] as num).toInt(),
    sourceStartUs: (json['sourceStartUs'] as num?)?.toInt() ?? 0,
    speed: (json['speed'] as num?)?.toDouble() ?? 1,
    speedRamp: SpeedRamp.fromJson(json['speedRamp']),
    volume: AnimatedValue.fromJson(json['volume'], 1),
    muted: json['muted'] as bool? ?? false,
    fadeInUs: (json['fadeInUs'] as num?)?.toInt() ?? 0,
    fadeOutUs: (json['fadeOutUs'] as num?)?.toInt() ?? 0,
    transform: ClipTransform.fromJson(
      (json['transform'] as Map?)?.cast<String, dynamic>(),
    ),
    crop: CropRect.fromJson(json['crop']),
    effects: [
      for (final e in (json['effects'] as List? ?? const []))
        Effect.fromJson((e as Map).cast<String, dynamic>()),
    ],
    color: (json['color'] as num?)?.toInt() ?? 0xFF000000,
    transitionIn: Transition.fromJson(json['transitionIn']),
    reversedFrom: ReversedFrom.fromJson(json['reversedFrom']),
    text: TextContent.fromJson(json['text']),
    sticker: StickerContent.fromJson(json['sticker']),
    mask: ClipMask.fromJson(json['mask']),
    blend: LayerBlend.fromName(json['blend']),
  );

  @override
  String toString() => 'Clip($id, $startUs..$endUs)';
}
