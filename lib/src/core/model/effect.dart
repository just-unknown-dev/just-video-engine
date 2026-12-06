import 'animated.dart';

enum EffectCategory {
  /// Tone and colour sliders.
  adjust,

  /// One-tap looks.
  filter,
  blur,

  /// Grading tools: wheels, curves, HSL, LUTs.
  color,

  /// Chroma and luma keys (make parts of the frame transparent).
  key,

  /// Texture and finishing: sharpen, vignette, grain.
  detail,
  audio;

  bool get isAudio => this == audio;
}

/// Describes one parameter of an effect type, for UI and validation.
class EffectParamSpec {
  const EffectParamSpec(
    this.key,
    this.label, {
    required this.min,
    required this.max,
    this.defaultValue = 0,
  });

  final String key;
  final String label;
  final double min;
  final double max;
  final double defaultValue;

  double clamp(double v) => v.clamp(min, max).toDouble();
}

/// Describes an effect type. Engines map [type] to their implementation.
class EffectSpec {
  const EffectSpec(
    this.type,
    this.label,
    this.category, [
    this.params = const [],
  ]);

  final String type;
  final String label;
  final EffectCategory category;
  final List<EffectParamSpec> params;

  Effect create(String id) => Effect(
    id: id,
    type: type,
    params: {for (final p in params) p.key: AnimatedValue(p.defaultValue)},
  );
}

/// Effect types every engine backend must implement.
abstract final class EffectCatalog {
  static const brightness = EffectSpec(
    'adjust.brightness',
    'Brightness',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -1, max: 1)],
  );
  static const contrast = EffectSpec(
    'adjust.contrast',
    'Contrast',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -1, max: 1)],
  );
  static const saturation = EffectSpec(
    'adjust.saturation',
    'Saturation',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -100, max: 100)],
  );
  static const hue = EffectSpec('adjust.hue', 'Hue', EffectCategory.adjust, [
    EffectParamSpec('degrees', 'Degrees', min: -180, max: 180),
  ]);
  static const lightness = EffectSpec(
    'adjust.lightness',
    'Lightness',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -100, max: 100)],
  );
  static const temperature = EffectSpec(
    'adjust.temperature',
    'Temperature',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Warmth', min: -1, max: 1)],
  );
  static const mono = EffectSpec('filter.mono', 'Mono', EffectCategory.filter);
  static const invert = EffectSpec(
    'filter.invert',
    'Invert',
    EffectCategory.filter,
  );
  static const sepia = EffectSpec(
    'filter.sepia',
    'Sepia',
    EffectCategory.filter,
  );
  static const gaussianBlur = EffectSpec(
    'blur.gaussian',
    'Blur',
    EffectCategory.blur,
    [EffectParamSpec('sigma', 'Strength', min: 0, max: 40, defaultValue: 8)],
  );

  // --- Tone (applied after the matrix adjustments above) --------------------

  static const exposure = EffectSpec(
    'adjust.exposure',
    'Exposure',
    EffectCategory.adjust,
    [EffectParamSpec('stops', 'Stops', min: -3, max: 3)],
  );
  static const highlights = EffectSpec(
    'adjust.highlights',
    'Highlights',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -100, max: 100)],
  );
  static const shadows = EffectSpec(
    'adjust.shadows',
    'Shadows',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -100, max: 100)],
  );
  static const whites = EffectSpec(
    'adjust.whites',
    'Whites',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -100, max: 100)],
  );
  static const blacks = EffectSpec(
    'adjust.blacks',
    'Blacks',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -100, max: 100)],
  );
  static const vibrance = EffectSpec(
    'adjust.vibrance',
    'Vibrance',
    EffectCategory.adjust,
    [EffectParamSpec('amount', 'Amount', min: -100, max: 100)],
  );
  static const tint = EffectSpec('adjust.tint', 'Tint', EffectCategory.adjust, [
    EffectParamSpec('amount', 'Green to magenta', min: -1, max: 1),
  ]);
  static const fade = EffectSpec('adjust.fade', 'Fade', EffectCategory.adjust, [
    EffectParamSpec('amount', 'Amount', min: 0, max: 100),
  ]);

  // --- Detail ---------------------------------------------------------------

  static const sharpen = EffectSpec(
    'detail.sharpen',
    'Sharpen',
    EffectCategory.detail,
    [EffectParamSpec('amount', 'Amount', min: 0, max: 100)],
  );
  static const vignette = EffectSpec(
    'detail.vignette',
    'Vignette',
    EffectCategory.detail,
    [
      EffectParamSpec(
        'amount',
        'Amount',
        min: -100,
        max: 100,
        defaultValue: 50,
      ),
      EffectParamSpec('size', 'Size', min: 0, max: 100, defaultValue: 50),
      EffectParamSpec('feather', 'Feather', min: 0, max: 100, defaultValue: 60),
    ],
  );
  static const grain = EffectSpec(
    'detail.grain',
    'Grain',
    EffectCategory.detail,
    [
      EffectParamSpec('amount', 'Amount', min: 0, max: 100, defaultValue: 35),
      EffectParamSpec('size', 'Size', min: 1, max: 4, defaultValue: 1.5),
    ],
  );

  // --- Grading --------------------------------------------------------------

  /// Lift / gamma / gain. Each wheel's tint is a point in the unit disc
  /// (`X`, `Y` on a Cb/Cr-like plane, so keyframes move in a straight line);
  /// `L` shifts that range's brightness.
  static final wheels = EffectSpec(
    'color.wheels',
    'Colour wheels',
    EffectCategory.color,
    [
      for (final wheel in wheelNames) ...[
        EffectParamSpec('${wheel}X', '$wheel x', min: -1, max: 1),
        EffectParamSpec('${wheel}Y', '$wheel y', min: -1, max: 1),
        EffectParamSpec('${wheel}L', wheel, min: -1, max: 1),
      ],
    ],
  );
  static const wheelNames = ['lift', 'gamma', 'gain'];

  /// Hue bands of [hsl], in hue order, with their centre hues in degrees.
  static const hslBands = [
    'red',
    'orange',
    'yellow',
    'green',
    'aqua',
    'blue',
    'purple',
    'magenta',
  ];
  static const hslBandHues = [
    0.0,
    30.0,
    60.0,
    120.0,
    180.0,
    225.0,
    270.0,
    315.0,
  ];

  /// Per-band hue shift, saturation and luminance (`<band>H`, `<band>S`,
  /// `<band>L`, each -100..100; hue +-100 shifts by +-30 degrees).
  static final hsl = EffectSpec('color.hsl', 'HSL', EffectCategory.color, [
    for (final band in hslBands) ...[
      EffectParamSpec('${band}H', '$band hue', min: -100, max: 100),
      EffectParamSpec('${band}S', '$band saturation', min: -100, max: 100),
      EffectParamSpec('${band}L', '$band luminance', min: -100, max: 100),
    ],
  ]);

  /// Curve channels of [curves]. Each channel has [curvePoints] outputs at
  /// evenly spaced inputs 0, 1/4, 1/2, 3/4, 1 (`<channel>0` .. `<channel>4`),
  /// joined by a monotone cubic.
  static const curveChannels = ['master', 'red', 'green', 'blue'];
  static const curvePoints = 5;

  static final curves = EffectSpec(
    'color.curves',
    'Curves',
    EffectCategory.color,
    [
      for (final channel in curveChannels)
        for (var i = 0; i < curvePoints; i++)
          EffectParamSpec(
            '$channel$i',
            '$channel $i',
            min: 0,
            max: 1,
            defaultValue: i / (curvePoints - 1),
          ),
    ],
  );

  /// A 3D LUT (`.cube`) named by [Effect.resource], mixed in by intensity.
  static const lut = EffectSpec('color.lut', 'Look', EffectCategory.color, [
    EffectParamSpec('intensity', 'Intensity', min: 0, max: 1, defaultValue: 1),
  ]);

  // --- Keys -----------------------------------------------------------------

  /// Makes pixels near the key colour (`r`, `g`, `b`, 0..1) transparent.
  static const chromaKey = EffectSpec(
    'key.chroma',
    'Chroma key',
    EffectCategory.key,
    [
      EffectParamSpec('r', 'Red', min: 0, max: 1, defaultValue: 0.0),
      EffectParamSpec('g', 'Green', min: 0, max: 1, defaultValue: 0.85),
      EffectParamSpec('b', 'Blue', min: 0, max: 1, defaultValue: 0.25),
      EffectParamSpec(
        'similarity',
        'Similarity',
        min: 0,
        max: 1,
        defaultValue: 0.3,
      ),
      EffectParamSpec(
        'smoothness',
        'Smoothness',
        min: 0,
        max: 1,
        defaultValue: 0.1,
      ),
      EffectParamSpec(
        'spill',
        'Spill removal',
        min: 0,
        max: 1,
        defaultValue: 0.5,
      ),
    ],
  );

  /// Background removal: keeps the subject using a matte file (from
  /// on-device segmentation) named by [Effect.resource].
  static const matte = EffectSpec(
    'key.matte',
    'Remove background',
    EffectCategory.key,
    [
      EffectParamSpec(
        'threshold',
        'Threshold',
        min: 0,
        max: 1,
        defaultValue: 0.5,
      ),
      EffectParamSpec(
        'softness',
        'Edge softness',
        min: 0.01,
        max: 0.5,
        defaultValue: 0.15,
      ),
      EffectParamSpec('invert', 'Remove subject instead', min: 0, max: 1),
    ],
  );

  /// Makes dark pixels (or bright ones, when `invert` >= 0.5) transparent.
  static const lumaKey = EffectSpec(
    'key.luma',
    'Luma key',
    EffectCategory.key,
    [
      EffectParamSpec(
        'threshold',
        'Threshold',
        min: 0,
        max: 1,
        defaultValue: 0.2,
      ),
      EffectParamSpec(
        'smoothness',
        'Smoothness',
        min: 0,
        max: 1,
        defaultValue: 0.1,
      ),
      EffectParamSpec('invert', 'Invert', min: 0, max: 1),
    ],
  );

  static const pitch = EffectSpec(
    'audio.pitch',
    'Pitch',
    EffectCategory.audio,
    [EffectParamSpec('semitones', 'Semitones', min: -12, max: 12)],
  );
  static const bass = EffectSpec('audio.bass', 'Bass', EffectCategory.audio, [
    EffectParamSpec('gainDb', 'Gain dB', min: -12, max: 12, defaultValue: 4),
  ]);
  static const treble = EffectSpec(
    'audio.treble',
    'Treble',
    EffectCategory.audio,
    [EffectParamSpec('gainDb', 'Gain dB', min: -12, max: 12, defaultValue: 4)],
  );
  static const reverb = EffectSpec(
    'audio.reverb',
    'Reverb',
    EffectCategory.audio,
    [
      EffectParamSpec('mix', 'Mix', min: 0, max: 1, defaultValue: 0.3),
      EffectParamSpec('room', 'Room size', min: 0, max: 1, defaultValue: 0.6),
    ],
  );
  static const echo = EffectSpec('audio.echo', 'Echo', EffectCategory.audio, [
    EffectParamSpec(
      'delayMs',
      'Delay ms',
      min: 50,
      max: 800,
      defaultValue: 250,
    ),
    EffectParamSpec(
      'feedback',
      'Feedback',
      min: 0,
      max: 0.9,
      defaultValue: 0.35,
    ),
    EffectParamSpec('mix', 'Mix', min: 0, max: 1, defaultValue: 0.35),
  ]);
  static const robot = EffectSpec('audio.robot', 'Robot', EffectCategory.audio);

  /// Spectral noise reduction (hiss, hum, room noise).
  static const denoise = EffectSpec(
    'audio.denoise',
    'Noise reduction',
    EffectCategory.audio,
    [EffectParamSpec('amount', 'Amount', min: 0, max: 1, defaultValue: 0.7)],
  );
  static const telephone = EffectSpec(
    'audio.telephone',
    'Telephone',
    EffectCategory.audio,
  );

  static const audio = [
    denoise,
    pitch,
    bass,
    treble,
    reverb,
    echo,
    robot,
    telephone,
  ];

  static final visual = [
    brightness,
    contrast,
    saturation,
    hue,
    lightness,
    temperature,
    mono,
    sepia,
    invert,
    gaussianBlur,
    exposure,
    highlights,
    shadows,
    whites,
    blacks,
    vibrance,
    tint,
    fade,
    sharpen,
    vignette,
    grain,
    wheels,
    hsl,
    curves,
    lut,
    chromaKey,
    lumaKey,
    matte,
  ];

  /// The sliders of the colour tool's Adjust tab, in display order.
  static const adjustSliders = [
    exposure,
    brightness,
    contrast,
    highlights,
    shadows,
    whites,
    blacks,
    saturation,
    vibrance,
    temperature,
    tint,
    hue,
    fade,
    sharpen,
  ];

  /// Effects the generic effects list offers; the rest have their own tools.
  static const quickEffects = [
    mono,
    sepia,
    invert,
    gaussianBlur,
    vignette,
    grain,
    lightness,
  ];

  static final all = [...visual, ...audio];

  static final Map<String, EffectSpec> _byType = {
    for (final spec in all) spec.type: spec,
  };

  static EffectSpec? byType(String type) => _byType[type];
}

/// An effect applied to a clip.
class Effect {
  const Effect({
    required this.id,
    required this.type,
    this.enabled = true,
    this.params = const {},
    this.resource,
  });

  final String id;
  final String type;
  final bool enabled;
  final Map<String, AnimatedValue> params;

  /// External data the effect needs, such as a LUT file URI (or an
  /// `asset:` key for a bundled LUT).
  final String? resource;

  EffectSpec? get spec => EffectCatalog.byType(type);

  double param(String key, int timeUs) =>
      params[key]?.at(timeUs) ??
      spec?.params.where((p) => p.key == key).firstOrNull?.defaultValue ??
      0;

  Effect copyWith({
    bool? enabled,
    Map<String, AnimatedValue>? params,
    String? resource,
  }) => Effect(
    id: id,
    type: type,
    enabled: enabled ?? this.enabled,
    params: params ?? this.params,
    resource: resource ?? this.resource,
  );

  Effect withParam(String key, AnimatedValue value) =>
      copyWith(params: {...params, key: value});

  Effect mapParams(AnimatedValue Function(AnimatedValue) f) =>
      copyWith(params: params.map((k, v) => MapEntry(k, f(v))));

  Map<String, Object?> toJson() => {
    'id': id,
    'type': type,
    if (!enabled) 'enabled': false,
    if (params.isNotEmpty)
      'params': params.map((k, v) => MapEntry(k, v.toJson())),
    if (resource != null) 'resource': resource,
  };

  static Effect fromJson(Map<String, dynamic> json) => Effect(
    id: json['id'] as String,
    type: json['type'] as String,
    enabled: json['enabled'] as bool? ?? true,
    params: {
      for (final e in (json['params'] as Map? ?? const {}).entries)
        e.key as String: AnimatedValue.fromJson(e.value),
    },
    resource: json['resource'] as String?,
  );
}
