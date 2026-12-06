/// Windows, macOS and Linux entry for Flutter's plugin registrant.
///
/// The desktop engine is pure Dart over FFI, so there is nothing to register:
/// `VideoEngine.create()` loads FFmpeg the first time it is asked for.
final class JustVideoEngineDesktop {
  JustVideoEngineDesktop._();

  static void registerWith() {}
}
