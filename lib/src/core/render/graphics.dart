import 'dart:math' as math;

import '../model/text_content.dart';

/// An app-drawn image (text, sticker) ready for engines to load.
class RenderedGraphic {
  const RenderedGraphic({
    required this.uri,
    required this.width,
    required this.height,
  });

  final String uri;
  final int width;
  final int height;
}

/// Looks up a drawn graphic by [GraphicKeys] key; null if not drawn yet.
typedef GraphicResolver = RenderedGraphic? Function(String key);

/// Cache keys shared by the app's rasterizer and the plan compiler, so both
/// agree on which image belongs to which content.
abstract final class GraphicKeys {
  static String text(TextContent text, int canvasHeight, {int? characters}) =>
      'text|$canvasHeight|${characters ?? -1}|${text.renderKey}';

  static String sticker(StickerContent sticker, int canvasHeight) =>
      'sticker|$canvasHeight|${sticker.renderKey}';

  /// Character counts shown by successive typewriter steps (the full text
  /// follows the last step).
  static List<int> typewriterSteps(int length) {
    if (length <= 1) return const [];
    final steps = math.min(length - 1, 24);
    return [
      for (var i = 1; i <= steps; i++)
        (length * i / (steps + 1)).round().clamp(1, length - 1),
    ];
  }
}
