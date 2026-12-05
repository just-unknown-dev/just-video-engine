/// Styled text for a text clip.
///
/// The app draws it into an image (so every engine shows identical text) and
/// engines composite that image like any other still. [fontSize] is relative
/// to the canvas height so text keeps its look at any export resolution.
enum TextAlignment {
  left,
  center,
  right;

  static TextAlignment fromName(Object? name) => TextAlignment.values
      .firstWhere((a) => a.name == name, orElse: () => center);
}

/// Entrance / exit / loop animations for text and stickers.
enum TextAnimation {
  none('None'),
  fade('Fade'),
  slideUp('Slide up'),
  slideDown('Slide down'),
  slideLeft('Slide left'),
  slideRight('Slide right'),
  pop('Pop'),
  zoom('Zoom'),
  spin('Spin'),
  typewriter('Typewriter');

  const TextAnimation(this.label);

  final String label;

  static TextAnimation fromName(Object? name) => TextAnimation.values
      .firstWhere((a) => a.name == name, orElse: () => none);
}

class TextContent {
  const TextContent({
    this.text = 'Text',
    this.fontFamily = 'sans-serif',
    this.fontSize = 0.06,
    this.color = 0xFFFFFFFF,
    this.bold = true,
    this.italic = false,
    this.align = TextAlignment.center,
    this.letterSpacing = 0,
    this.lineHeight = 1.15,
    this.strokeColor = 0xFF000000,
    this.strokeWidth = 0,
    this.shadow = true,
    this.backgroundColor = 0x00000000,
    this.animationIn = TextAnimation.fade,
    this.animationOut = TextAnimation.fade,
    this.animationInUs = 400000,
    this.animationOutUs = 300000,
  });

  final String text;

  /// A family the platform can resolve (Android: sans-serif, serif,
  /// monospace, cursive, casual, sans-serif-condensed, …).
  final String fontFamily;

  /// Line height as a fraction of the canvas height.
  final double fontSize;
  final int color;
  final bool bold;
  final bool italic;
  final TextAlignment align;
  final double letterSpacing;
  final double lineHeight;
  final int strokeColor;

  /// Outline width as a fraction of [fontSize] (0 = none).
  final double strokeWidth;
  final bool shadow;

  /// Box behind the text; fully transparent means none.
  final int backgroundColor;
  final TextAnimation animationIn;
  final TextAnimation animationOut;
  final int animationInUs;
  final int animationOutUs;

  bool get hasBackground => (backgroundColor >> 24) & 0xFF != 0;

  /// Identifies the rendered image (animations don't change it).
  String get renderKey => [
    text,
    fontFamily,
    fontSize,
    color,
    bold,
    italic,
    align.name,
    letterSpacing,
    lineHeight,
    strokeColor,
    strokeWidth,
    shadow,
    backgroundColor,
  ].join('|');

  TextContent copyWith({
    String? text,
    String? fontFamily,
    double? fontSize,
    int? color,
    bool? bold,
    bool? italic,
    TextAlignment? align,
    double? letterSpacing,
    double? lineHeight,
    int? strokeColor,
    double? strokeWidth,
    bool? shadow,
    int? backgroundColor,
    TextAnimation? animationIn,
    TextAnimation? animationOut,
    int? animationInUs,
    int? animationOutUs,
  }) => TextContent(
    text: text ?? this.text,
    fontFamily: fontFamily ?? this.fontFamily,
    fontSize: fontSize ?? this.fontSize,
    color: color ?? this.color,
    bold: bold ?? this.bold,
    italic: italic ?? this.italic,
    align: align ?? this.align,
    letterSpacing: letterSpacing ?? this.letterSpacing,
    lineHeight: lineHeight ?? this.lineHeight,
    strokeColor: strokeColor ?? this.strokeColor,
    strokeWidth: strokeWidth ?? this.strokeWidth,
    shadow: shadow ?? this.shadow,
    backgroundColor: backgroundColor ?? this.backgroundColor,
    animationIn: animationIn ?? this.animationIn,
    animationOut: animationOut ?? this.animationOut,
    animationInUs: animationInUs ?? this.animationInUs,
    animationOutUs: animationOutUs ?? this.animationOutUs,
  );

  Map<String, Object?> toJson() => {
    'text': text,
    'fontFamily': fontFamily,
    'fontSize': fontSize,
    'color': color,
    'bold': bold,
    'italic': italic,
    'align': align.name,
    'letterSpacing': letterSpacing,
    'lineHeight': lineHeight,
    'strokeColor': strokeColor,
    'strokeWidth': strokeWidth,
    'shadow': shadow,
    'backgroundColor': backgroundColor,
    'animationIn': animationIn.name,
    'animationOut': animationOut.name,
    'animationInUs': animationInUs,
    'animationOutUs': animationOutUs,
  };

  static TextContent? fromJson(Object? json) {
    if (json is! Map) return null;
    const d = TextContent();
    double dbl(String k, double v) => (json[k] as num?)?.toDouble() ?? v;
    int integer(String k, int v) => (json[k] as num?)?.toInt() ?? v;
    return TextContent(
      text: json['text'] as String? ?? d.text,
      fontFamily: json['fontFamily'] as String? ?? d.fontFamily,
      fontSize: dbl('fontSize', d.fontSize),
      color: integer('color', d.color),
      bold: json['bold'] as bool? ?? d.bold,
      italic: json['italic'] as bool? ?? d.italic,
      align: TextAlignment.fromName(json['align']),
      letterSpacing: dbl('letterSpacing', d.letterSpacing),
      lineHeight: dbl('lineHeight', d.lineHeight),
      strokeColor: integer('strokeColor', d.strokeColor),
      strokeWidth: dbl('strokeWidth', d.strokeWidth),
      shadow: json['shadow'] as bool? ?? d.shadow,
      backgroundColor: integer('backgroundColor', d.backgroundColor),
      animationIn: TextAnimation.fromName(json['animationIn']),
      animationOut: TextAnimation.fromName(json['animationOut']),
      animationInUs: integer('animationInUs', d.animationInUs),
      animationOutUs: integer('animationOutUs', d.animationOutUs),
    );
  }

  /// Ready-made looks offered in the text panel.
  static const presets = <String, TextContent>{
    'Classic': TextContent(),
    'Outline': TextContent(strokeWidth: 0.12, shadow: false),
    'Label': TextContent(
      color: 0xFF111111,
      backgroundColor: 0xFFFFFFFF,
      shadow: false,
    ),
    'Neon': TextContent(
      color: 0xFF39FF14,
      fontFamily: 'sans-serif-condensed',
      shadow: true,
    ),
    'Serif': TextContent(fontFamily: 'serif', bold: false, italic: true),
    'Mono': TextContent(
      fontFamily: 'monospace',
      color: 0xFFFFD54F,
      bold: false,
    ),
    'Script': TextContent(fontFamily: 'cursive', bold: false, fontSize: 0.075),
    'Caption': TextContent(
      fontSize: 0.04,
      backgroundColor: 0x99000000,
      shadow: false,
      bold: false,
    ),
  };
}

/// Kinds of non-text graphic overlays drawn by the app.
enum StickerKind { emoji, shape }

enum StickerShape {
  circle,
  square,
  roundedSquare,
  heart,
  star,
  arrow;

  static StickerShape fromName(Object? name) => StickerShape.values.firstWhere(
    (s) => s.name == name,
    orElse: () => circle,
  );
}

class StickerContent {
  const StickerContent.emoji(this.value)
    : kind = StickerKind.emoji,
      shape = StickerShape.circle,
      color = 0xFFFFFFFF;

  const StickerContent.shape(this.shape, {this.color = 0xFFFFFFFF})
    : kind = StickerKind.shape,
      value = '';

  final StickerKind kind;

  /// The emoji for [StickerKind.emoji].
  final String value;
  final StickerShape shape;
  final int color;

  String get renderKey => '${kind.name}|$value|${shape.name}|$color';

  Map<String, Object?> toJson() => {
    'kind': kind.name,
    if (kind == StickerKind.emoji) 'value': value,
    if (kind == StickerKind.shape) 'shape': shape.name,
    if (kind == StickerKind.shape) 'color': color,
  };

  static StickerContent? fromJson(Object? json) {
    if (json is! Map) return null;
    if (json['kind'] == 'shape') {
      return StickerContent.shape(
        StickerShape.fromName(json['shape']),
        color: (json['color'] as num?)?.toInt() ?? 0xFFFFFFFF,
      );
    }
    return StickerContent.emoji(json['value'] as String? ?? '⭐');
  }

  static const emojis = [
    '😀',
    '😂',
    '🥰',
    '😎',
    '🤩',
    '😭',
    '😱',
    '🤯',
    '🥳',
    '😴',
    '🤔',
    '🙌',
    '👍',
    '👏',
    '🙏',
    '💪',
    '👀',
    '🔥',
    '✨',
    '⭐',
    '💯',
    '❤️',
    '💔',
    '💥',
    '🎉',
    '🎵',
    '📍',
    '🚀',
    '🌈',
    '☀️',
    '🌙',
    '⚡',
    '🍕',
    '☕',
    '🎬',
    '📸',
  ];
}
