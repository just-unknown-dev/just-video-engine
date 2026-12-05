import 'video_engine.dart';
import 'web/web_engine.dart';

/// Browsers: WebCodecs, Web Audio and the Flutter compositor.
VideoEngine createPlatformEngine() => WebVideoEngine();
