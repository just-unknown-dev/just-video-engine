import '../model/animated.dart';
import '../model/clip.dart';
import '../model/effect.dart';
import '../model/media_asset.dart';
import '../model/project.dart';
import '../model/track.dart';
import '../time.dart';
import 'graphics.dart';

/// What a segment draws. An [adjustment] segment draws nothing itself: it
/// applies its effects (within its mask, at its opacity) to the layers below.
enum SegmentKind { video, image, audio, solid, adjustment }

class RenderEffect {
  const RenderEffect(this.type, this.params, {this.resource});

  final String type;
  final Map<String, AnimatedValue> params;

  /// External data, such as a LUT file URI.
  final String? resource;

  Map<String, Object?> toJson() => {
    'type': type,
    'params': params.map((k, v) => MapEntry(k, v.toJson())),
    if (resource != null) 'resource': resource,
  };
}

/// A transition edge of a segment: a [TransitionType] name between clips, or
/// `text.<TextAnimation>` for text entrances and exits. [onTop] says whether
/// this segment is drawn above the one it overlaps (who fades in a dissolve).
class RenderTransition {
  const RenderTransition(this.type, this.durationUs, {required this.onTop});

  final String type;
  final int durationUs;
  final bool onTop;

  Map<String, Object?> toJson() => {
    'type': type,
    'durationUs': durationUs,
    'onTop': onTop,
  };
}

/// One clip as the engine sees it. Keyframe times are relative to [startUs].
class RenderSegment {
  const RenderSegment({
    required this.clipId,
    required this.kind,
    required this.startUs,
    required this.durationUs,
    this.uri,
    this.sourceStartUs = 0,
    this.sourceDurationUs = 0,
    this.mediaDurationUs = 0,
    this.speed = 1,
    this.speedRamp,
    this.includeAudio = false,
    this.includeVideo = false,
    this.displayWidth = 0,
    this.displayHeight = 0,
    this.volume = const AnimatedValue(1),
    this.fadeInUs = 0,
    this.fadeOutUs = 0,
    this.transform = ClipTransform.identity,
    this.crop = CropRect.none,
    this.effects = const [],
    this.audioEffects = const [],
    this.color = 0xFF000000,
    this.transitionIn,
    this.transitionOut,
    this.mask,
    this.blend = LayerBlend.normal,
    this.colorTransfer,
    this.frameRate = 0,
  });

  final String clipId;
  final SegmentKind kind;
  final String? uri;
  final int startUs;
  final int durationUs;
  final int sourceStartUs;
  final int sourceDurationUs;

  /// Full length of the source media (engines need it to clip correctly).
  final int mediaDurationUs;
  final double speed;
  final SpeedRamp? speedRamp;
  final bool includeAudio;
  final bool includeVideo;

  /// Displayed (rotation-corrected) source size; 0 for solids.
  final int displayWidth;
  final int displayHeight;
  final AnimatedValue volume;
  final int fadeInUs;
  final int fadeOutUs;
  final ClipTransform transform;
  final CropRect crop;
  final List<RenderEffect> effects;
  final List<RenderEffect> audioEffects;
  final int color;
  final RenderTransition? transitionIn;
  final RenderTransition? transitionOut;
  final ClipMask? mask;
  final LayerBlend blend;

  /// `hlg` / `pq` when the source is HDR video.
  final String? colorTransfer;

  /// Source frame rate of video segments (0 if unknown).
  final double frameRate;

  int get endUs => startUs + durationUs;
  int get sourceEndUs => sourceStartUs + sourceDurationUs;

  /// A copy with timing and keyframed values replaced (used to cut segments).
  RenderSegment derive({
    int? startUs,
    int? durationUs,
    int? sourceStartUs,
    int? sourceDurationUs,
    SpeedRamp? speedRamp,
    int? fadeInUs,
    int? fadeOutUs,
    bool clearTransitionIn = false,
    bool clearTransitionOut = false,
    AnimatedValue? volume,
    ClipTransform? transform,
    List<RenderEffect>? effects,
    List<RenderEffect>? audioEffects,
    ClipMask? mask,
  }) => RenderSegment(
    clipId: clipId,
    kind: kind,
    startUs: startUs ?? this.startUs,
    durationUs: durationUs ?? this.durationUs,
    uri: uri,
    sourceStartUs: sourceStartUs ?? this.sourceStartUs,
    sourceDurationUs: sourceDurationUs ?? this.sourceDurationUs,
    mediaDurationUs: mediaDurationUs,
    speed: speed,
    speedRamp: speedRamp ?? this.speedRamp,
    includeAudio: includeAudio,
    includeVideo: includeVideo,
    displayWidth: displayWidth,
    displayHeight: displayHeight,
    volume: volume ?? this.volume,
    fadeInUs: fadeInUs ?? this.fadeInUs,
    fadeOutUs: fadeOutUs ?? this.fadeOutUs,
    transform: transform ?? this.transform,
    crop: crop,
    effects: effects ?? this.effects,
    audioEffects: audioEffects ?? this.audioEffects,
    color: color,
    transitionIn: clearTransitionIn ? null : transitionIn,
    transitionOut: clearTransitionOut ? null : transitionOut,
    mask: mask ?? this.mask,
    blend: blend,
    colorTransfer: colorTransfer,
    frameRate: frameRate,
  );

  RenderSegment copyWith({
    SegmentKind? kind,
    bool? includeVideo,
    bool? includeAudio,
    RenderTransition? transitionIn,
    RenderTransition? transitionOut,
  }) => RenderSegment(
    clipId: clipId,
    kind: kind ?? this.kind,
    startUs: startUs,
    durationUs: durationUs,
    uri: uri,
    sourceStartUs: sourceStartUs,
    sourceDurationUs: sourceDurationUs,
    mediaDurationUs: mediaDurationUs,
    speed: speed,
    speedRamp: speedRamp,
    includeAudio: includeAudio ?? this.includeAudio,
    includeVideo: includeVideo ?? this.includeVideo,
    displayWidth: displayWidth,
    displayHeight: displayHeight,
    volume: volume,
    fadeInUs: fadeInUs,
    fadeOutUs: fadeOutUs,
    transform: transform,
    crop: crop,
    effects: effects,
    audioEffects: audioEffects,
    color: color,
    transitionIn: transitionIn ?? this.transitionIn,
    transitionOut: transitionOut ?? this.transitionOut,
    mask: mask,
    blend: blend,
    colorTransfer: colorTransfer,
    frameRate: frameRate,
  );

  Map<String, Object?> toJson() => {
    'clipId': clipId,
    'kind': kind.name,
    if (uri != null) 'uri': uri,
    'startUs': startUs,
    'durationUs': durationUs,
    'sourceStartUs': sourceStartUs,
    'sourceEndUs': sourceEndUs,
    'mediaDurationUs': mediaDurationUs,
    'speed': speed,
    if (speedRamp != null) 'speedRamp': speedRamp!.toJson(),
    'includeAudio': includeAudio,
    'includeVideo': includeVideo,
    'displayWidth': displayWidth,
    'displayHeight': displayHeight,
    'volume': volume.toJson(),
    'fadeInUs': fadeInUs,
    'fadeOutUs': fadeOutUs,
    'transform': transform.toJson(),
    if (!crop.isNone) 'crop': crop.toJson(),
    'effects': [for (final e in effects) e.toJson()],
    if (audioEffects.isNotEmpty)
      'audioEffects': [for (final e in audioEffects) e.toJson()],
    'color': color,
    if (transitionIn != null) 'transitionIn': transitionIn!.toJson(),
    if (transitionOut != null) 'transitionOut': transitionOut!.toJson(),
    if (mask != null) 'mask': mask!.toJson(),
    if (blend != LayerBlend.normal) 'blend': blend.name,
    if (colorTransfer != null) 'colorTransfer': colorTransfer,
    if (frameRate > 0) 'frameRate': frameRate,
  };
}

class RenderLayer {
  const RenderLayer({required this.trackId, required this.segments});

  final String trackId;

  /// Sorted, non-overlapping. Gaps between segments are empty (transparent
  /// for video layers, silent for audio).
  final List<RenderSegment> segments;

  Map<String, Object?> toJson() => {
    'trackId': trackId,
    'segments': [for (final s in segments) s.toJson()],
  };
}

/// Engine-neutral description of what to render.
///
/// Engines never see the editing model; they only render plans, which keeps
/// the Android, desktop and web backends interchangeable.
class RenderPlan {
  const RenderPlan({
    required this.width,
    required this.height,
    required this.frameRate,
    required this.backgroundColor,
    required this.durationUs,
    required this.videoLayers,
    required this.audioLayers,
  });

  final int width;
  final int height;
  final FrameRate frameRate;
  final int backgroundColor;
  final int durationUs;

  /// Bottom to top.
  final List<RenderLayer> videoLayers;
  final List<RenderLayer> audioLayers;

  bool get isEmpty => durationUs <= 0;

  /// Transfer of the first HDR source (`hlg` / `pq`), or null if all are SDR.
  String? get hdrTransfer {
    for (final layer in videoLayers) {
      for (final s in layer.segments) {
        if (s.colorTransfer != null) return s.colorTransfer;
      }
    }
    return null;
  }

  Map<String, Object?> toJson() => {
    'width': width,
    'height': height,
    'frameRate': frameRate.fps,
    'backgroundColor': backgroundColor,
    'durationUs': durationUs,
    'videoLayers': [for (final l in videoLayers) l.toJson()],
    'audioLayers': [for (final l in audioLayers) l.toJson()],
  };

  /// Compiles [project] into a plan. Text and sticker clips need their drawn
  /// images from [graphics]; clips whose image is not ready yet are skipped.
  ///
  /// [proxies] maps source URIs to proxies to play instead (previews only;
  /// exports always use the originals).
  static RenderPlan compile(
    Project project, {
    GraphicResolver? graphics,
    Map<String, String> proxies = const {},
  }) {
    if (proxies.isNotEmpty) {
      project = project.copyWith(
        assets: {
          for (final MapEntry(key: id, value: a) in project.assets.entries)
            id: a.kind == MediaKind.video && proxies[a.uri] != null
                ? a.withProxy(proxies[a.uri]!)
                : a,
        },
      );
    }
    final videoLayers = <RenderLayer>[];
    final audioLayers = <RenderLayer>[];

    for (final track in project.tracks) {
      final visual = <RenderSegment>[];
      final sound = <RenderSegment>[];
      for (final clip in track.clips) {
        for (final segment in _segments(project, track, clip, graphics)) {
          if (track.kind == TrackKind.audio) {
            sound.add(segment);
          } else if (track.hidden) {
            // A hidden video track still contributes its sound.
            if (segment.includeAudio) sound.add(_asAudio(segment));
          } else {
            visual.add(segment);
          }
        }
      }
      if (track.magnetic) {
        final (base, tails) = _splitTransitions(track, visual);
        if (base.isNotEmpty) {
          videoLayers.add(RenderLayer(trackId: track.id, segments: base));
        }
        if (tails.isNotEmpty) {
          videoLayers.add(RenderLayer(trackId: track.id, segments: tails));
        }
      } else {
        for (final layer in _layersOf(visual)) {
          videoLayers.add(RenderLayer(trackId: track.id, segments: layer));
        }
      }
      for (final layer in _layersOf(sound)) {
        audioLayers.add(RenderLayer(trackId: track.id, segments: layer));
      }
    }

    return RenderPlan(
      width: project.settings.width,
      height: project.settings.height,
      frameRate: project.settings.frameRate,
      backgroundColor: project.settings.backgroundColor,
      durationUs: project.durationUs,
      videoLayers: videoLayers,
      audioLayers: audioLayers,
    );
  }

  /// Greedy interval colouring: overlapping segments (transitions) go to
  /// separate layers, bottom first. Main-track transitions need at most two.
  static List<List<RenderSegment>> _layersOf(List<RenderSegment> segments) {
    final layers = <List<RenderSegment>>[];
    for (final s in segments) {
      final free = layers.where((l) => l.last.endUs <= s.startUs).firstOrNull;
      if (free != null) {
        free.add(s);
      } else {
        layers.add([s]);
      }
    }
    return layers;
  }

  /// Lays out a magnetic track with transitions as two layers: the base layer
  /// plays every clip back to back (each incoming clip from the start of its
  /// transition), and a second layer holds only the outgoing clips' overlap
  /// tails, drawn on top. Engines then decode a second stream only during
  /// transitions.
  static (List<RenderSegment>, List<RenderSegment>) _splitTransitions(
    Track track,
    List<RenderSegment> segments,
  ) {
    if (segments.length < 2) return (segments, const []);
    final transitions = {for (final c in track.clips) c.id: c.transitionIn};
    final base = <RenderSegment>[];
    final tails = <RenderSegment>[];
    var previous = segments.first;
    for (var i = 1; i < segments.length; i++) {
      var next = segments[i];
      final t = transitions[next.clipId];
      final overlap = previous.endUs - next.startUs;
      if (t != null && overlap > 0 && overlap < previous.durationUs) {
        final (head, tail) = _cut(previous, next.startUs);
        base.add(head);
        tails.add(
          tail.copyWith(
            transitionOut: RenderTransition(t.type.name, overlap, onTop: true),
          ),
        );
        next = next.copyWith(
          transitionIn: RenderTransition(t.type.name, overlap, onTop: false),
        );
      } else {
        base.add(previous);
      }
      previous = next;
    }
    base.add(previous);
    return (base, tails);
  }

  /// Splits [s] at timeline time [atUs]; keyframes, fades, transitions and the
  /// source range follow their halves.
  static (RenderSegment, RenderSegment) _cut(RenderSegment s, int atUs) {
    final offset = atUs - s.startUs;
    final still = s.kind == SegmentKind.image || s.kind == SegmentKind.solid;
    final ramp = s.speedRamp;
    final fraction = s.durationUs <= 0
        ? 0.0
        : (ramp?.sourceFractionAt(offset / s.durationUs) ??
              offset / s.durationUs);
    final cutSource = still ? offset : (fraction * s.sourceDurationUs).round();
    AnimatedValue shift(AnimatedValue v) => v.shifted(-offset);
    final head = s.derive(
      durationUs: offset,
      sourceDurationUs: cutSource,
      speedRamp: ramp?.slice(0, fraction),
      fadeOutUs: 0,
      clearTransitionOut: true,
    );
    final tail = s.derive(
      startUs: atUs,
      durationUs: s.durationUs - offset,
      sourceStartUs: still ? s.sourceStartUs : s.sourceStartUs + cutSource,
      sourceDurationUs: s.sourceDurationUs - cutSource,
      speedRamp: ramp?.slice(fraction, 1),
      fadeInUs: 0,
      clearTransitionIn: true,
      volume: shift(s.volume),
      transform: s.transform.mapValues(shift),
      effects: [
        for (final e in s.effects)
          RenderEffect(
            e.type,
            e.params.map((k, v) => MapEntry(k, shift(v))),
            resource: e.resource,
          ),
      ],
      audioEffects: [
        for (final e in s.audioEffects)
          RenderEffect(
            e.type,
            e.params.map((k, v) => MapEntry(k, shift(v))),
            resource: e.resource,
          ),
      ],
      mask: s.mask?.mapValues(shift),
    );
    return (head, tail);
  }

  /// Text and stickers become stills of their drawn image, placed at natural
  /// size; a typewriter entrance becomes a run of partial-text stills.
  static List<RenderSegment> _graphicSegments(
    Project project,
    Clip clip,
    List<RenderEffect> effects,
    GraphicResolver? graphics,
  ) {
    if (graphics == null) return const [];
    final h = project.settings.height;
    final transform = clip.transform.copyWith(fit: FitMode.none);
    RenderSegment still(
      RenderedGraphic g,
      int start,
      int duration, {
      RenderTransition? tin,
      RenderTransition? tout,
    }) => RenderSegment(
      clipId: clip.id,
      kind: SegmentKind.image,
      uri: g.uri,
      startUs: start,
      durationUs: duration,
      sourceDurationUs: duration,
      includeVideo: true,
      displayWidth: g.width,
      displayHeight: g.height,
      transform: start == clip.startUs
          ? transform
          : transform.mapValues((v) => v.shifted(clip.startUs - start)),
      effects: effects,
      transitionIn: tin,
      transitionOut: tout,
      mask: start == clip.startUs
          ? clip.mask
          : clip.mask?.mapValues((v) => v.shifted(clip.startUs - start)),
      blend: clip.blend,
    );

    final sticker = clip.sticker;
    if (sticker != null) {
      final g = graphics(GraphicKeys.sticker(sticker, h));
      return g == null ? const [] : [still(g, clip.startUs, clip.durationUs)];
    }
    final text = clip.text;
    if (text == null) return const [];
    final full = graphics(GraphicKeys.text(text, h));
    if (full == null) return const [];
    final half = clip.durationUs ~/ 2;
    final inUs = text.animationInUs.clamp(0, half);
    final outUs = text.animationOutUs.clamp(0, half);
    final tout = text.animationOut == TextAnimation.none || outUs == 0
        ? null
        : RenderTransition(
            'text.${text.animationOut.name}',
            outUs,
            onTop: true,
          );

    if (text.animationIn == TextAnimation.typewriter && inUs > 0) {
      final steps = GraphicKeys.typewriterSteps(text.text.runes.length);
      final out = <RenderSegment>[];
      final step = steps.isEmpty ? 0 : inUs ~/ steps.length;
      var cursor = clip.startUs;
      for (final n in steps) {
        final g = graphics(GraphicKeys.text(text, h, characters: n));
        if (g == null || step <= 0) break;
        out.add(still(g, cursor, step));
        cursor += step;
      }
      out.add(still(full, cursor, clip.endUs - cursor, tout: tout));
      return out;
    }
    final tin = text.animationIn == TextAnimation.none || inUs == 0
        ? null
        : RenderTransition('text.${text.animationIn.name}', inUs, onTop: true);
    return [still(full, clip.startUs, clip.durationUs, tin: tin, tout: tout)];
  }

  static List<RenderSegment> _segments(
    Project project,
    Track track,
    Clip clip,
    GraphicResolver? graphics,
  ) {
    if (clip.durationUs <= 0) return const [];
    final effects = [
      for (final e in clip.effects)
        if (e.enabled &&
            e.spec != null &&
            !e.spec!.category.isAudio &&
            (!_needsResource(e.type) || e.resource != null))
          RenderEffect(e.type, _params(e), resource: e.resource),
    ];
    final audioEffects = [
      for (final e in clip.effects)
        if (e.enabled && e.spec != null && e.spec!.category.isAudio)
          RenderEffect(e.type, _params(e)),
    ];
    if (clip.kind.isGraphic) {
      return _graphicSegments(project, clip, effects, graphics);
    }
    final segment = _segment(project, track, clip, effects, audioEffects);
    return segment == null ? const [] : [segment];
  }

  static RenderSegment? _segment(
    Project project,
    Track track,
    Clip clip,
    List<RenderEffect> effects,
    List<RenderEffect> audioEffects,
  ) {
    if (clip.kind == ClipKind.solid) {
      return RenderSegment(
        clipId: clip.id,
        kind: SegmentKind.solid,
        startUs: clip.startUs,
        durationUs: clip.durationUs,
        includeVideo: true,
        transform: clip.transform,
        effects: effects,
        color: clip.color,
        mask: clip.mask,
        blend: clip.blend,
      );
    }

    if (clip.kind == ClipKind.adjustment) {
      // Nothing to apply means nothing to draw.
      if (effects.isEmpty) return null;
      return RenderSegment(
        clipId: clip.id,
        kind: SegmentKind.adjustment,
        startUs: clip.startUs,
        durationUs: clip.durationUs,
        includeVideo: true,
        transform: clip.transform,
        effects: effects,
        mask: clip.mask,
      );
    }

    final asset = project.assetOf(clip);
    if (asset == null) return null;
    final volume = _scaled(clip.volume, track.volume);
    final audible =
        asset.hasAudio &&
        !clip.muted &&
        !track.muted &&
        (volume.isAnimated || volume.value > 0);

    final kind = track.kind == TrackKind.audio
        ? SegmentKind.audio
        : switch (asset.kind) {
            MediaKind.image => SegmentKind.image,
            MediaKind.audio => SegmentKind.audio,
            MediaKind.video => SegmentKind.video,
          };
    if (kind == SegmentKind.audio && !audible) return null;
    final still = kind == SegmentKind.image;

    return RenderSegment(
      clipId: clip.id,
      kind: kind,
      uri: asset.uri,
      startUs: clip.startUs,
      durationUs: clip.durationUs,
      sourceStartUs: still ? 0 : clip.sourceStartUs,
      sourceDurationUs: still ? clip.durationUs : clip.sourceDurationUs,
      mediaDurationUs: asset.durationUs,
      speed: still ? 1 : clip.speed,
      speedRamp: still ? null : clip.speedRamp,
      includeAudio: !still && audible,
      includeVideo: kind != SegmentKind.audio,
      displayWidth: asset.displayWidth,
      displayHeight: asset.displayHeight,
      volume: volume,
      fadeInUs: clip.fadeInUs,
      fadeOutUs: clip.fadeOutUs,
      transform: clip.transform,
      crop: clip.crop,
      effects: kind == SegmentKind.audio ? const [] : effects,
      audioEffects: !still && audible ? audioEffects : const [],
      mask: kind == SegmentKind.audio ? null : clip.mask,
      blend: clip.blend,
      colorTransfer: kind == SegmentKind.video ? asset.colorTransfer : null,
      frameRate: kind == SegmentKind.video ? asset.frameRate * clip.speed : 0,
    );
  }

  /// Effects that do nothing without their file.
  static bool _needsResource(String type) =>
      type == 'color.lut' || type == 'key.matte';

  static RenderSegment _asAudio(RenderSegment s) =>
      s.copyWith(kind: SegmentKind.audio, includeVideo: false);

  static Map<String, AnimatedValue> _params(Effect effect) => {
    for (final p in effect.spec!.params)
      p.key: effect.params[p.key] ?? AnimatedValue(p.defaultValue),
  };

  static AnimatedValue _scaled(AnimatedValue v, double factor) {
    if (factor == 1) return v;
    return AnimatedValue(v.value * factor, [
      for (final k in v.keyframes) k.copyWith(value: k.value * factor),
    ]);
  }
}
