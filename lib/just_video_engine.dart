/// Editing core and rendering engine for Just Video Editor.
///
/// The editing core is the project model, its edit commands, undo/redo, the
/// render plan compiler and the project file codec. [VideoEngine.create] picks
/// the platform backend that renders it: Jetpack Media3 on Android, FFmpeg
/// with the Flutter compositor on desktop, WebCodecs with the Flutter
/// compositor in browsers.
library;

export 'src/analysis.dart';
export 'src/core/core.dart';
export 'src/generation.dart';
export 'src/method_channel_engine.dart' show MethodChannelVideoEngine;
export 'src/unsupported_engine.dart' show UnsupportedVideoEngine;
export 'src/video_engine.dart';
