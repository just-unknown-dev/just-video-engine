import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'dart:ui_web' as ui_web;

import 'package:web/web.dart' as web;

import '../media/mp4.dart';
import 'js.dart';
import 'web_files.dart';

/// A frame to draw: a `VideoFrame`, an `ImageBitmap` or a video element, at
/// [width]×[height] as stored, turned upright by [rotation] (clockwise).
typedef WebFrame = ({JSObject source, int width, int height, int rotation});

/// Frames of a video file by source time.
abstract class WebFrameReader {
  /// MP4/MOV through WebCodecs when the browser decodes its codec (exact
  /// frames, fast in order); otherwise a media element that seeks.
  /// [rotation], [codedWidth] and [codedHeight] come from the probe.
  static Future<WebFrameReader> open(String uri, {int rotation = 0, int codedWidth = 0, int codedHeight = 0}) async {
    try {
      final r = await Mp4FrameReader.open(uri);
      if (r != null) return r;
    } on Object {
      // Not an MP4 the decoder takes: the element plays everything else.
    }
    return ElementFrameReader.open(uri, rotation: rotation, codedWidth: codedWidth, codedHeight: codedHeight);
  }

  /// The frame shown at [us]; valid until the next call or [close].
  Future<WebFrame?> frameAt(int us);

  void close();
}

/// Sequential, frame-exact decoding of an MP4 video track with WebCodecs.
class Mp4FrameReader implements WebFrameReader {
  Mp4FrameReader._(this._file, this._track, this._config)
    : _pts = [for (var i = 0; i < _track.samples.length; i++) _track.ptsUs(i)],
      _syncs = [
        for (var i = 0; i < _track.samples.length; i++)
          if (_track.samples[i].isSync) i,
      ];

  final BlobReader _file;
  final Mp4Track _track;
  final JSObject _config;
  final List<int> _pts;
  final List<int> _syncs;

  VideoDecoderJs? _decoder;
  int _next = 0;
  bool _flushed = false;
  final List<VideoFrameJs> _ready = [];
  VideoFrameJs? _current;
  Object? _error;
  Completer<void>? _signal;
  bool _closed = false;

  int get rotation => _track.rotation;

  static Future<Mp4FrameReader?> open(String uri) async {
    if (!canDecodeVideo) return null;
    final file = BlobReader(await WebFiles.blob(uri));
    if (!await file.isMp4()) return null;
    final tracks = await Mp4Reader.read(file.read, file.length);
    final track = tracks?.where((t) => t.handler == 'vide').firstOrNull;
    if (track == null || track.samples.isEmpty) return null;
    final codec = codecString(track);
    if (codec == null) return null;
    final needsDescription = codec.startsWith('avc') || codec.startsWith('hvc') || codec.startsWith('hev');
    if (needsDescription && track.config == null) return null;
    // Software decoding first: hardware decoders lend out a small pool of
    // frames and stall while an export still holds some.
    for (final acceleration in const ['prefer-software', 'no-preference']) {
      final config = jsObject({
        'codec': codec.toJS,
        'codedWidth': track.width.toJS,
        'codedHeight': track.height.toJS,
        'hardwareAcceleration': acceleration.toJS,
        if (needsDescription || codec.startsWith('av01')) 'description': track.config?.toJS,
      });
      try {
        if (isSupported(await VideoDecoderJs.isConfigSupported(config).toDart)) {
          return Mp4FrameReader._(file, track, config);
        }
      } on Object {
        // Try the next.
      }
    }
    return null;
  }

  /// The WebCodecs codec string of a video track, or null if unknown.
  static String? codecString(Mp4Track t) {
    final c = t.config;
    String hex(int v) => v.toRadixString(16).padLeft(2, '0').toUpperCase();
    String two(int v) => v.toString().padLeft(2, '0');
    switch (t.codec) {
      case 'avc1' || 'avc3':
        if (c == null || c.length < 4) return null;
        return '${t.codec}.${hex(c[1])}${hex(c[2])}${hex(c[3])}';
      case 'hvc1' || 'hev1':
        if (c == null || c.length < 13) return null;
        final space = c[1] >> 6;
        final tier = (c[1] >> 5) & 1;
        final profile = c[1] & 31;
        var flags = c[2] << 24 | c[3] << 16 | c[4] << 8 | c[5];
        var reversed = 0;
        for (var i = 0; i < 32; i++) {
          reversed = reversed << 1 | (flags & 1);
          flags >>= 1;
        }
        final constraints = c.sublist(6, 12).toList();
        while (constraints.isNotEmpty && constraints.last == 0) {
          constraints.removeLast();
        }
        return [
          t.codec,
          '${const ['', 'A', 'B', 'C'][space]}$profile',
          reversed.toRadixString(16).toUpperCase(),
          '${tier == 1 ? 'H' : 'L'}${c[12]}',
          for (final b in constraints) hex(b),
        ].join('.');
      case 'vp09':
        // vpcC (a full box): profile, level, bit depth.
        if (c == null || c.length < 7) return 'vp09.00.10.08';
        return 'vp09.${two(c[4])}.${two(c[5])}.${two(c[6] >> 4)}';
      case 'av01':
        if (c == null || c.length < 3) return null;
        final profile = c[1] >> 5;
        final level = c[1] & 31;
        final tier = c[2] >> 7;
        final high = (c[2] >> 6) & 1;
        final twelve = (c[2] >> 5) & 1;
        final depth = high == 0 ? 8 : (twelve == 1 ? 12 : 10);
        return 'av01.$profile.${two(level)}${tier == 1 ? 'H' : 'M'}.${two(depth)}';
      default:
        return null;
    }
  }

  /// Index of the last key frame shown at or before [us].
  int _keyFor(int us) {
    var key = _syncs.isEmpty ? 0 : _syncs.first;
    for (final i in _syncs) {
      if (_pts[i] > us) break;
      key = i;
    }
    return key;
  }

  void _restart(int key) {
    for (final f in _ready) {
      f.close();
    }
    _ready.clear();
    _current?.close();
    _current = null;
    final decoder = _decoder ??= VideoDecoderJs(jsObject({'output': _onFrame.toJS, 'error': _onError.toJS}))
      ..addEventListener('dequeue', ((JSObject _) => _wake()).toJS);
    if (decoder.state == 'configured') decoder.reset();
    decoder.configure(_config);
    _next = key;
    _flushed = false;
  }

  void _onFrame(JSObject frame) {
    if (_closed) {
      (frame as VideoFrameJs).close();
      return;
    }
    _ready.add(frame as VideoFrameJs);
    _wake();
  }

  void _onError(JSObject error) {
    _error = error.getProperty<JSString?>('message'.toJS)?.toDart ?? 'Decoding failed';
    _wake();
  }

  void _wake() {
    final s = _signal;
    _signal = null;
    if (s != null && !s.isCompleted) s.complete();
  }

  Future<bool> _waitOutput(Duration timeout) async {
    final s = _signal = Completer<void>();
    final timer = Timer(timeout, _wake);
    await s.future;
    timer.cancel();
    return _ready.isNotEmpty;
  }

  /// Moves decoded frames shown by [us] into [_current].
  void _take(int us) {
    while (_ready.isNotEmpty && (_ready.first.timestamp ?? 0) <= us + 500) {
      _current?.close();
      _current = _ready.removeAt(0);
    }
  }

  Future<void> _feed(int i) async {
    final s = _track.samples[i];
    final data = await _file.read(s.offset, s.size);
    _decoder!.decode(
      EncodedVideoChunkJs(
        jsObject({'type': (s.isSync ? 'key' : 'delta').toJS, 'timestamp': _pts[i].toJS, 'data': data.toJS}),
      ),
    );
  }

  @override
  Future<WebFrame?> frameAt(int us) async {
    if (_closed || _pts.isEmpty) return null;
    final key = _keyFor(us);
    final current = _current;
    if (_decoder == null || (current != null && us < (current.timestamp ?? 0) - 500) || key > _next) {
      _restart(key);
    }
    // Chunks go in one at a time, each taken by the decoder before the next
    // (its dequeue and output events wake us), until a frame after [us]
    // comes out: then [_current] is the frame shown at [us].
    while (true) {
      if (_error != null) throw StateError('$_error');
      _take(us);
      if (_ready.isNotEmpty) break;
      if (_next < _pts.length) {
        await _feed(_next++);
        // Let the decoder catch up before feeding more.
        while (_decoder!.decodeQueueSize > 2 && _ready.isEmpty && _error == null) {
          await _waitOutput(const Duration(milliseconds: 50));
        }
        continue;
      }
      if (!_flushed) {
        _flushed = true;
        await _decoder!.flush().toDart;
        continue;
      }
      break;
    }
    final frame = _current ?? _ready.firstOrNull;
    if (frame == null) return null;
    return (source: frame, width: frame.displayWidth, height: frame.displayHeight, rotation: _track.rotation);
  }

  @override
  void close() {
    _closed = true;
    for (final f in _ready) {
      f.close();
    }
    _ready.clear();
    _current?.close();
    _current = null;
    try {
      _decoder?.close();
    } on Object {
      // Already closed after an error.
    }
    _decoder = null;
    _wake();
  }
}

/// A hidden, muted video element for [uri].
Future<web.HTMLVideoElement> openVideoElement(String uri) async {
  final video = web.HTMLVideoElement()
    ..muted = true
    ..playsInline = true
    ..preload = 'auto';
  // In the viewport (browsers pause muted videos scrolled out of view), but
  // too small and faint to see.
  video.style
    ..position = 'fixed'
    ..left = '0'
    ..top = '0'
    ..width = '2px'
    ..height = '2px'
    ..opacity = '0.01'
    ..zIndex = '-1'
    ..pointerEvents = 'none';
  web.document.body?.append(video);
  final loaded = nextEvent(video, 'loadeddata', timeout: const Duration(seconds: 30));
  video.src = await WebFiles.url(uri);
  try {
    await loaded;
  } catch (_) {
    releaseVideoElement(video);
    rethrow;
  }
  return video;
}

void releaseVideoElement(web.HTMLVideoElement video) {
  video.pause();
  video.removeAttribute('src');
  video.load();
  video.remove();
}

/// The clockwise rotation still to apply to frames of [video]: browsers turn
/// rotated MP4s upright themselves, which shows in the frame size.
int elementRotation(web.HTMLVideoElement video, int rotation, int codedWidth, int codedHeight) {
  if (rotation % 180 == 0 || codedWidth == codedHeight) return 0;
  return video.videoWidth == codedWidth && video.videoHeight == codedHeight ? rotation : 0;
}

/// Frames through a media element; seeks for each frame.
class ElementFrameReader implements WebFrameReader {
  ElementFrameReader._(this._video, this._rotation);

  final web.HTMLVideoElement _video;
  final int _rotation;

  static Future<ElementFrameReader> open(
    String uri, {
    int rotation = 0,
    int codedWidth = 0,
    int codedHeight = 0,
  }) async {
    final video = await openVideoElement(uri);
    return ElementFrameReader._(video, elementRotation(video, rotation, codedWidth, codedHeight));
  }

  @override
  Future<WebFrame?> frameAt(int us) async {
    await seekElement(_video, us);
    if (_video.videoWidth == 0) return null;
    return (source: _video, width: _video.videoWidth, height: _video.videoHeight, rotation: _rotation);
  }

  @override
  void close() => releaseVideoElement(_video);
}

/// Seeks [video] to [us] and waits for the frame.
Future<void> seekElement(web.HTMLVideoElement video, int us) async {
  final t = math.max(0.0, us / 1e6);
  final duration = video.duration;
  final target = duration.isFinite && duration > 0 ? math.min(t, math.max(0.0, duration - 0.001)) : t;
  if ((video.currentTime - target).abs() < 0.0005 && !video.seeking) return;
  final seeked = nextEvent(video, 'seeked', timeout: const Duration(seconds: 10));
  video.currentTime = target;
  try {
    await seeked;
  } on TimeoutException {
    // Show whatever frame the element has.
  }
}

/// A snapshot of [frame] as an image (rotation not applied), at most
/// [maxSide] on its longest side.
///
/// Flutter gets its own copy, closed when the image is disposed: images
/// handed over with their source stay referenced by pictures and shaders
/// until garbage collection, which would starve a hardware decoder of frames.
Future<ui.Image> imageOfFrame(WebFrame frame, {int? maxSide}) async {
  final source = frame.source;
  var w = frame.width;
  var h = frame.height;
  if (maxSide != null && math.max(w, h) > maxSide) {
    final k = maxSide / math.max(w, h);
    w = math.max(1, (w * k).round());
    h = math.max(1, (h * k).round());
  }
  if (source.instanceOfString('VideoFrame')) {
    // A copy of our own, so the decoder gets its frame back at once.
    final c = canvas2d(w, h);
    c.context.drawImage(source, 0, 0, w, h);
    final bitmap = c.canvas.transferToImageBitmap();
    try {
      return await ui_web.createImageFromTextureSource(bitmap, width: w, height: h);
    } finally {
      bitmap.close();
    }
  }
  if (w == frame.width && h == frame.height) {
    return ui_web.createImageFromTextureSource(source, width: w, height: h);
  }
  final bitmap = await web.window
      .createImageBitmap(source, web.ImageBitmapOptions(resizeWidth: w, resizeHeight: h, resizeQuality: 'medium'))
      .toDart;
  try {
    return await ui_web.createImageFromTextureSource(bitmap, width: w, height: h);
  } finally {
    bitmap.close();
  }
}

/// A 2D canvas of [width]×[height].
({web.OffscreenCanvas canvas, web.OffscreenCanvasRenderingContext2D context}) canvas2d(int width, int height) {
  final canvas = web.OffscreenCanvas(width, height);
  final context = canvas.getContext('2d') as web.OffscreenCanvasRenderingContext2D;
  return (canvas: canvas, context: context);
}

/// Draws [frame] upright, scaled to fill [width]×[height] of [context].
void drawUpright(web.OffscreenCanvasRenderingContext2D context, WebFrame frame, int width, int height) {
  final r = ((frame.rotation % 360) + 360) % 360;
  context
    ..save()
    ..translate(width / 2, height / 2)
    ..rotate(r * math.pi / 180);
  final turned = r % 180 != 0;
  final w = (turned ? height : width).toDouble();
  final h = (turned ? width : height).toDouble();
  context.drawImage(frame.source, -w / 2, -h / 2, w, h);
  context.restore();
}

/// Upright size of [frame] scaled so its longest side is at most [maxSide].
(int, int) uprightSize(WebFrame frame, int maxSide) {
  final turned = frame.rotation % 180 != 0;
  final w = turned ? frame.height : frame.width;
  final h = turned ? frame.width : frame.height;
  final k = math.min(1.0, maxSide / math.max(1, math.max(w, h)));
  return (math.max(1, (w * k).round()), math.max(1, (h * k).round()));
}

/// RGBA pixels of [frame] upright, longest side at most [maxSide].
({Uint8List pixels, int width, int height}) uprightRgba(WebFrame frame, int maxSide) {
  final (w, h) = uprightSize(frame, maxSide);
  final c = canvas2d(w, h);
  drawUpright(c.context, frame, w, h);
  final data = c.context.getImageData(0, 0, w, h).data.toDart;
  return (pixels: Uint8List.view(data.buffer, data.offsetInBytes, data.lengthInBytes), width: w, height: h);
}

/// Encodes [canvas] as [type] (`image/jpeg`, `image/png`).
Future<web.Blob> encodeCanvas(web.OffscreenCanvas canvas, String type, {double quality = 0.85}) =>
    canvas.convertToBlob(web.ImageEncodeOptions(type: type, quality: quality)).toDart;
