import 'package:flutter_web_plugins/flutter_web_plugins.dart';

/// Browser entry for Flutter's plugin registrant.
///
/// The web engine talks to WebCodecs directly, so there is nothing to
/// register: `VideoEngine.create()` returns it on the web.
final class JustVideoEngineWeb {
  JustVideoEngineWeb._();

  static void registerWith(Registrar registrar) {}
}
