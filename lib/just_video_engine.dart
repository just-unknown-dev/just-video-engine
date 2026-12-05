/// Rendering engine for Just Video Editor.
///
/// [VideoEngine.create] picks the platform backend: Jetpack Media3 on
/// Android, FFmpeg with the Flutter compositor on desktop, WebCodecs with the
/// Flutter compositor in browsers.
library;

export 'src/analysis.dart';
export 'src/method_channel_engine.dart' show MethodChannelVideoEngine;
export 'src/unsupported_engine.dart' show UnsupportedVideoEngine;
export 'src/video_engine.dart';
