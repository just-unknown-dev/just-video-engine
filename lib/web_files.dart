/// Browser storage of the web engine (`opfs:` and `mem:` URIs), for an
/// app's web-only code. Import it only where `dart.library.js_interop` is
/// available.
library;

export 'src/web/web_files.dart' show WebFileWriter, WebFiles;
