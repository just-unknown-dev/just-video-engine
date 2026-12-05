import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui_web' as ui_web;

import 'package:web/web.dart' as web;

import 'js.dart';

/// Files of the browser engine. Imported media, recordings and exports live
/// in the origin private file system as `opfs:<folder>/<name>` URIs, or in
/// memory for the session (`mem:`) where that is unavailable. `data:`,
/// `asset:`, `blob:` and `http(s):` URIs are read where they are.
abstract final class WebFiles {
  static Future<web.FileSystemDirectoryHandle?>? _root;
  static final Map<String, web.Blob> _memory = {};
  static final Map<String, String> _objectUrls = {};

  static Future<web.FileSystemDirectoryHandle?> _opfs() => _root ??= () async {
    try {
      return await web.window.navigator.storage.getDirectory().toDart;
    } on Object {
      return null;
    }
  }();

  static Future<web.FileSystemDirectoryHandle?> _folder(String path, {bool create = false}) async {
    var dir = await _opfs();
    for (final part in path.split('/').where((p) => p.isNotEmpty)) {
      if (dir == null) return null;
      try {
        dir = await dir.getDirectoryHandle(part, web.FileSystemGetDirectoryOptions(create: create)).toDart;
      } on Object {
        return null;
      }
    }
    return dir;
  }

  /// [name] without path separators or characters file systems reject.
  static String safeName(String name) {
    final s = name.replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F]'), '_').trim();
    return s.isEmpty || s.startsWith('.') ? 'file$s' : s;
  }

  /// Folder and name of an `opfs:` or `mem:` URI.
  static (String, String) _split(String uri) {
    final path = Uri.decodeComponent(uri.substring(uri.indexOf(':') + 1));
    final i = path.lastIndexOf('/');
    return i < 0 ? ('', path) : (path.substring(0, i), path.substring(i + 1));
  }

  static String _uri(String scheme, String folder, String name) =>
      '$scheme:${[...folder.split('/').where((p) => p.isNotEmpty), name].map(Uri.encodeComponent).join('/')}';

  /// The file name of [uri].
  static String nameOf(String uri) {
    if (uri.startsWith('opfs:') || uri.startsWith('mem:')) return _split(uri).$2;
    if (uri.startsWith('data:') || uri.startsWith('blob:')) return 'media';
    final path = uri.startsWith('asset:') ? uri.substring(6) : Uri.tryParse(uri)?.path ?? uri;
    return Uri.decodeComponent(path.split('/').last);
  }

  static Future<String> _freeName(web.FileSystemDirectoryHandle dir, String name) async {
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    var candidate = name;
    for (var n = 1; await _has(dir, candidate); n++) {
      candidate = '${base}_$n$ext';
    }
    return candidate;
  }

  static Future<bool> _has(web.FileSystemDirectoryHandle dir, String name) async {
    try {
      await dir.getFileHandle(name).toDart;
      return true;
    } on Object {
      return false;
    }
  }

  /// Saves [data] as [name] in [folder]; a free name is chosen unless
  /// [replace]. Returns its URI.
  static Future<String> save(String folder, String name, web.Blob data, {bool replace = false}) async {
    final writer = await create(folder, name, replace: replace);
    try {
      await writer.addBlob(data);
      return await writer.close();
    } catch (_) {
      await writer.abort();
      rethrow;
    }
  }

  /// A new file written in parts (bundles, exports).
  static Future<WebFileWriter> create(String folder, String name, {bool replace = false}) async {
    name = safeName(name);
    final dir = await _folder(folder, create: true);
    if (dir == null) {
      var uri = _uri('mem', folder, name);
      for (var n = 1; !replace && _memory.containsKey(uri); n++) {
        uri = _uri('mem', folder, '${n}_$name');
      }
      return WebFileWriter._memory(uri);
    }
    if (!replace) name = await _freeName(dir, name);
    final handle = await dir.getFileHandle(name, web.FileSystemGetFileOptions(create: true)).toDart;
    final stream = await handle.createWritable().toDart;
    return WebFileWriter._opfs(_uri('opfs', folder, name), stream, dir, name);
  }

  /// The contents of [uri] as a Blob (a File for stored files).
  static Future<web.Blob> blob(String uri) async {
    if (uri.startsWith('opfs:')) {
      final (folder, name) = _split(uri);
      final dir = await _folder(folder);
      if (dir == null) throw StateError('Missing $uri');
      final handle = await dir.getFileHandle(name).toDart;
      return await handle.getFile().toDart;
    }
    if (uri.startsWith('mem:')) return _memory[uri] ?? (throw StateError('Missing $uri'));
    if (uri.startsWith('data:')) {
      final data = UriData.parse(uri);
      return bytesBlob(data.contentAsBytes(), data.mimeType);
    }
    final response = await web.window.fetch(urlOf(uri).toJS).toDart;
    if (!response.ok) throw StateError('Cannot load $uri (${response.status})');
    return await response.blob().toDart;
  }

  /// A URL the browser can load [uri] from (media elements, images).
  static Future<String> url(String uri) async {
    if (uri.startsWith('opfs:') || uri.startsWith('mem:') || uri.startsWith('data:')) {
      final cached = _objectUrls[uri];
      if (cached != null) return cached;
      return _objectUrls[uri] = web.URL.createObjectURL(await blob(uri));
    }
    return urlOf(uri);
  }

  /// [uri] as a fetchable URL, without reading stored files.
  static String urlOf(String uri) => uri.startsWith('asset:') ? ui_web.assetManager.getAssetUrl(uri.substring(6)) : uri;

  static Future<Uint8List> readBytes(String uri) async =>
      (await (await blob(uri)).arrayBuffer().toDart).toDart.asUint8List();

  static Future<String> readText(String uri) async => utf8.decode(await readBytes(uri), allowMalformed: true);

  static Future<int> length(String uri) async => (await blob(uri)).size;

  /// [length] bytes of [blob] from [offset].
  static Future<Uint8List> readRange(web.Blob blob, int offset, int length) async {
    final end = math.min(blob.size, offset + length);
    if (end <= offset) return Uint8List(0);
    return (await blob.slice(offset, end).arrayBuffer().toDart).toDart.asUint8List();
  }

  /// [blob] in chunks.
  static Stream<List<int>> stream(web.Blob blob, {int chunkSize = 4 << 20}) async* {
    for (var p = 0; p < blob.size; p += chunkSize) {
      yield await readRange(blob, p, chunkSize);
    }
  }

  static Future<bool> exists(String uri) async {
    if (uri.startsWith('mem:')) return _memory.containsKey(uri);
    if (!uri.startsWith('opfs:')) return true;
    final (folder, name) = _split(uri);
    final dir = await _folder(folder);
    return dir != null && await _has(dir, name);
  }

  static Future<void> delete(String uri) async {
    final url = _objectUrls.remove(uri);
    if (url != null) web.URL.revokeObjectURL(url);
    if (uri.startsWith('mem:')) {
      _memory.remove(uri);
      return;
    }
    if (!uri.startsWith('opfs:')) return;
    final (folder, name) = _split(uri);
    try {
      await (await _folder(folder))?.removeEntry(name).toDart;
    } on Object {
      // Already gone.
    }
  }

  /// Removes [folder] and everything in it.
  static Future<void> deleteFolder(String folder) async {
    final parts = folder.split('/').where((p) => p.isNotEmpty).toList();
    if (parts.isEmpty) return;
    final prefixes = ['opfs:', 'mem:'].map((s) => _uri(s.substring(0, s.length - 1), folder, ''));
    for (final uri in _objectUrls.keys.where((u) => prefixes.any(u.startsWith)).toList()) {
      web.URL.revokeObjectURL(_objectUrls.remove(uri)!);
    }
    _memory.removeWhere((u, _) => prefixes.any(u.startsWith));
    final parent = await _folder(parts.sublist(0, parts.length - 1).join('/'));
    try {
      await parent?.removeEntry(parts.last, web.FileSystemRemoveOptions(recursive: true)).toDart;
    } on Object {
      // Already gone.
    }
  }

  /// Names of the entries of [folder] (files and folders).
  static Future<List<String>> list(String folder) async {
    final dir = await _folder(folder);
    if (dir == null) {
      final prefix = _uri('mem', folder, '');
      return {
        for (final u in _memory.keys)
          if (u.startsWith(prefix)) Uri.decodeComponent(u.substring(prefix.length).split('/').first),
      }.toList();
    }
    final names = <String>[];
    final iterator = dir.callMethod<JSObject>('keys'.toJS);
    while (true) {
      final step = await iterator.callMethod<JSPromise<JSObject>>('next'.toJS).toDart;
      if (step.getProperty<JSBoolean?>('done'.toJS)?.toDart ?? true) break;
      names.add(step.getProperty<JSString>('value'.toJS).toDart);
    }
    return names;
  }

  /// Opens the browser's file picker; empty when cancelled.
  static Future<List<web.File>> pick({String accept = '', bool multiple = false}) {
    final input = web.HTMLInputElement()
      ..type = 'file'
      ..accept = accept
      ..multiple = multiple;
    input.style.display = 'none';
    web.document.body?.append(input);
    final done = Completer<List<web.File>>();
    void finish(List<web.File> files) {
      input.remove();
      if (!done.isCompleted) done.complete(files);
    }

    input.addEventListener(
      'change',
      ((web.Event _) {
        final list = input.files;
        finish([for (var i = 0; i < (list?.length ?? 0); i++) list!.item(i)!]);
      }).toJS,
    );
    input.addEventListener('cancel', ((web.Event _) => finish(const [])).toJS);
    input.click();
    return done.future;
  }

  /// Lets the browser download [blob] as [name].
  static void download(web.Blob blob, String name) {
    final url = web.URL.createObjectURL(blob);
    final a = web.HTMLAnchorElement()
      ..href = url
      ..download = name;
    a.style.display = 'none';
    web.document.body?.append(a);
    a.click();
    a.remove();
    Timer(const Duration(minutes: 2), () => web.URL.revokeObjectURL(url));
  }

  /// MIME type for a file [name] by its extension.
  static String? mimeOf(String name) => switch (name.split('.').last.toLowerCase()) {
    'mp4' || 'm4v' => 'video/mp4',
    'mov' => 'video/quicktime',
    'webm' => 'video/webm',
    'mkv' => 'video/x-matroska',
    'ogv' => 'video/ogg',
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'webp' => 'image/webp',
    'gif' => 'image/gif',
    'bmp' => 'image/bmp',
    'avif' => 'image/avif',
    'mp3' => 'audio/mpeg',
    'm4a' || 'aac' => 'audio/mp4',
    'wav' => 'audio/wav',
    'flac' => 'audio/flac',
    'ogg' || 'opus' || 'oga' => 'audio/ogg',
    'weba' => 'audio/webm',
    'zip' || 'jvp' => 'application/zip',
    _ => null,
  };
}

/// A file being written by [WebFiles.create].
class WebFileWriter {
  WebFileWriter._opfs(this.uri, this._stream, this._dir, this._name);
  WebFileWriter._memory(this.uri) : _stream = null, _dir = null, _name = null;

  final String uri;
  final web.FileSystemWritableFileStream? _stream;
  final web.FileSystemDirectoryHandle? _dir;
  final String? _name;
  final List<JSAny> _parts = [];
  int length = 0;

  Future<void> add(List<int> bytes) async {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    length += data.length;
    final stream = _stream;
    if (stream == null) {
      _parts.add(Uint8List.fromList(data).toJS);
    } else {
      await stream.write(data.toJS).toDart;
    }
  }

  Future<void> addBlob(web.Blob blob) async {
    length += blob.size;
    final stream = _stream;
    if (stream == null) {
      _parts.add(blob);
    } else {
      await stream.write(blob).toDart;
    }
  }

  /// Finishes the file; its URI.
  Future<String> close() async {
    final stream = _stream;
    if (stream == null) {
      WebFiles._memory[uri] = web.Blob(_parts.toJS);
    } else {
      await stream.close().toDart;
    }
    return uri;
  }

  Future<void> abort() async {
    try {
      await _stream?.abort().toDart;
      await _dir?.removeEntry(_name!).toDart;
    } on Object {
      // Nothing written.
    }
  }
}

/// Random access to a Blob in cached windows (container parsing reads many
/// small ranges in order).
class BlobReader {
  BlobReader(this.blob, {this.window = 4 << 20});

  final web.Blob blob;
  final int window;
  int _start = 0;
  Uint8List _data = Uint8List(0);

  int get length => blob.size;

  Future<Uint8List> read(int offset, int count) async {
    if (offset >= _start && offset + count <= _start + _data.length) {
      return Uint8List.sublistView(_data, offset - _start, offset - _start + count);
    }
    if (count >= window) return WebFiles.readRange(blob, offset, count);
    _start = offset;
    _data = await WebFiles.readRange(blob, offset, window);
    return Uint8List.sublistView(_data, 0, math.min(count, _data.length));
  }

  /// Whether this looks like an MP4/MOV (an `ftyp`, `moov`, `mdat`, `free` or
  /// `wide` box first).
  Future<bool> isMp4() async {
    final head = await read(4, 4);
    if (head.length < 4) return false;
    return const ['ftyp', 'moov', 'mdat', 'free', 'wide', 'skip'].contains(String.fromCharCodes(head));
  }
}
