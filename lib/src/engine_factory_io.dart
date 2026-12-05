import 'package:flutter/foundation.dart';

import 'desktop/desktop_engine.dart';
import 'method_channel_engine.dart';
import 'unsupported_engine.dart';
import 'video_engine.dart';

/// Android: Media3 over a method channel. Windows, macOS, Linux: FFmpeg over
/// FFI when its libraries can be loaded.
VideoEngine createPlatformEngine() {
  switch (defaultTargetPlatform) {
    case TargetPlatform.android:
      return MethodChannelVideoEngine();
    case TargetPlatform.windows || TargetPlatform.macOS || TargetPlatform.linux:
      return DesktopVideoEngine.create() ?? UnsupportedVideoEngine();
    default:
      return UnsupportedVideoEngine();
  }
}
