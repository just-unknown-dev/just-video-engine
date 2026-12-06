/// The editing core: the immutable project model, the edit commands that
/// transform it, snapshot undo/redo, the render plan compiler the engines
/// consume, and the versioned project file codec.
///
/// Pure Dart: nothing under `src/core` imports Flutter.
library;

export 'color/color_tables.dart';
export 'edit/advanced_commands.dart';
export 'edit/ai_commands.dart';
export 'edit/audio_text_commands.dart';
export 'edit/commands.dart';
export 'edit/placement.dart';
export 'edit/snapping.dart';
export 'edit/source_commands.dart';
export 'edit/template_commands.dart';
export 'history/edit_history.dart';
export 'ids.dart';
export 'io/project_bundle.dart';
export 'io/project_codec.dart';
export 'io/zip.dart';
export 'model/animated.dart';
export 'model/clip.dart';
export 'model/effect.dart';
export 'model/media_asset.dart';
export 'model/project.dart';
export 'model/track.dart';
export 'render/graphics.dart';
export 'render/render_plan.dart';
export 'time.dart';
