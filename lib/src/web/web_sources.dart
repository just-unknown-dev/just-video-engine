import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:ui_web' as ui_web;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:just_video_core/just_video_core.dart';
import 'package:web/web.dart' as web;

import '../compositor/compositor.dart';
import '../compositor/flutter_preview.dart';
import '../video_engine.dart';
import 'web_files.dart';
import 'web_video.dart';

/// Loads frames for the Flutter compositor in the browser. Previews use a
/// media element per clip that plays along while playing; exports
/// ([exact]) decode exact frames with WebCodecs where possible.
class WebSourceLoader implements FrameSourceLoader, PlaybackAwareLoader {
  WebSourceLoader(this._probe, {this.exact = false, this.onPlan});

  final Future<MediaProbe> Function(String uri) _probe;
  final bool exact;

  /// Told about each new plan (previews start decoding its sound early).
  final void Function(RenderPlan plan)? onPlan;

  final Map<String, Future<_Clip?>> _clips = {};
  final Map<String, String> _clipUris = {};
  final Map<String, ui.Image> _stills = {};
  final Map<String, Future<ui.Image?>> _stillLoads = {};
  final Map<String, LutTexture?> _luts = {};
  final Map<String, Future<void>> _lutLoads = {};
  List<ui.Image> _current = [];
  bool _playing = false;
  bool _disposed = false;

  /// Clips kept open besides the visible ones.
  static const _spare = 4;

  @override
  void setPlaying(bool playing) {
    _playing = playing;
    if (!playing) {
      for (final c in _clips.values) {
        unawaited(c.then((clip) => clip?.pause()));
      }
    }
  }

  @override
  Future<CompositorSources> prepare(RenderPlan plan, int timeUs, int width, int height) async {
    final sources = _FrameSources(this);
    final waits = <Future<void>>[];
    final visible = <String>{};
    final box = math.max(width, height);

    for (final layer in plan.videoLayers) {
      RenderSegment? s;
      for (final x in layer.segments) {
        if (timeUs >= x.startUs && timeUs < x.endUs) s = x;
      }
      if (s == null) continue;
      for (final e in s.effects) {
        final r = e.resource;
        if (r != null && e.type == 'color.lut' && !_luts.containsKey(r)) waits.add(_lutLoads[r] ??= _loadLut(r));
      }
      final uri = s.uri;
      if (uri == null) continue;
      final segment = s;
      switch (s.kind) {
        case SegmentKind.video:
          visible.add(s.clipId);
          final local = timeUs - s.startUs;
          final sourceUs = sourceTimeOf(s, local);
          final rate = (sourceTimeOf(s, local + 40000) - sourceUs) / 40000;
          waits.add(
            _clip(s.clipId, uri).then((clip) async {
              final image = await clip?.frame(
                sourceUs,
                playing: _playing && !exact,
                rate: rate,
                maxSide: exact ? null : box,
              );
              if (image == null) return;
              if (_disposed) {
                image.image.dispose();
                return;
              }
              sources.images[segment.clipId] = image;
              sources.owned.add(image.image);
            }),
          );
        case SegmentKind.image:
          waits.add(
            _still(uri, box * 2).then((image) {
              if (image != null) sources.images[segment.clipId] = SourceImage(image);
            }),
          );
        default:
          break;
      }
    }
    await Future.wait(waits);
    _release(visible);
    final old = _current;
    _current = sources.owned;
    scheduleMicrotask(() {
      for (final i in old) {
        i.dispose();
      }
    });
    return sources;
  }

  Future<_Clip?> _clip(String clipId, String uri) {
    if (_clipUris[clipId] != uri) {
      _clips.remove(clipId)?.then((c) => c?.close());
      _clipUris[clipId] = uri;
    }
    return _clips[clipId] ??= () async {
      try {
        final probe = await _probe(uri);
        if (exact) {
          final reader = await WebFrameReader.open(
            uri,
            rotation: probe.rotation,
            codedWidth: probe.width,
            codedHeight: probe.height,
          );
          return _ReaderClip(reader);
        }
        final video = await openVideoElement(uri);
        return _ElementClip(video, elementRotation(video, probe.rotation, probe.width, probe.height));
      } on Object catch (e) {
        debugPrint('Cannot open $uri: $e');
        _clips.remove(clipId);
        _clipUris.remove(clipId);
        return null;
      }
    }();
  }

  /// Pauses clips out of view and closes the least recently shown beyond
  /// a few spares (browsers limit media players).
  void _release(Set<String> visible) {
    for (final id in visible) {
      final c = _clips.remove(id);
      if (c != null) _clips[id] = c;
    }
    final hidden = _clips.keys.where((id) => !visible.contains(id)).toList();
    for (final id in hidden) {
      unawaited(_clips[id]!.then((c) => c?.pause()));
    }
    for (final id in hidden.take(math.max(0, hidden.length - _spare))) {
      unawaited(_clips.remove(id)!.then((c) => c?.close()));
      _clipUris.remove(id);
    }
  }

  Future<ui.Image?> _still(String uri, int maxSide) {
    final cached = _stills[uri];
    if (cached != null) return Future.value(cached);
    return _stillLoads[uri] ??= () async {
      try {
        final blob = await WebFiles.blob(uri);
        var bitmap = await web.window.createImageBitmap(blob).toDart;
        final k = math.min(1.0, maxSide / math.max(bitmap.width, bitmap.height));
        if (k < 1) {
          final w = math.max(1, (bitmap.width * k).round());
          final h = math.max(1, (bitmap.height * k).round());
          final small = await web.window
              .createImageBitmap(bitmap, web.ImageBitmapOptions(resizeWidth: w, resizeHeight: h, resizeQuality: 'high'))
              .toDart;
          bitmap.close();
          bitmap = small;
        }
        // Flutter takes a copy it closes with the image.
        final image = await ui_web.createImageFromTextureSource(bitmap, width: bitmap.width, height: bitmap.height);
        bitmap.close();
        if (_stills.length > 48) _stills.remove(_stills.keys.first)?.dispose();
        return _stills[uri] = image;
      } on Object catch (e) {
        debugPrint('Cannot load picture ${uri.length > 64 ? '${uri.substring(0, 64)}…' : uri}: $e');
        return null;
      } finally {
        _stillLoads.remove(uri);
      }
    }();
  }

  Future<void> _loadLut(String resource) async {
    try {
      final text = resource.startsWith('asset:')
          ? await rootBundle.loadString(resource.substring(6))
          : await WebFiles.readText(resource);
      _luts[resource] = await LutTexture.of(CubeLut.parse(text));
    } on Object {
      _luts[resource] = null;
    }
  }

  @override
  void trim(RenderPlan plan) {
    onPlan?.call(plan);
    final used = <String>{};
    for (final layer in plan.videoLayers) {
      for (final s in layer.segments) {
        if (s.uri != null) used.add(s.uri!);
      }
    }
    for (final uri in _stills.keys.where((u) => !used.contains(u)).toList()) {
      _stills.remove(uri)?.dispose();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final c in _clips.values) {
      unawaited(c.then((clip) => clip?.close()));
    }
    _clips.clear();
    for (final i in [..._stills.values, ..._current]) {
      i.dispose();
    }
    _stills.clear();
    _current = [];
  }
}

abstract class _Clip {
  Future<SourceImage?> frame(int us, {required bool playing, required double rate, int? maxSide});

  void pause() {}

  void close();
}

/// A clip shown through a media element.
class _ElementClip extends _Clip {
  _ElementClip(this._video, this._rotation);

  final web.HTMLVideoElement _video;
  final int _rotation;

  /// The last frame, shown again while the element catches up.
  ui.Image? _last;

  @override
  Future<SourceImage?> frame(int us, {required bool playing, required double rate, int? maxSide}) async {
    final v = _video;
    final t = us / 1e6;
    if (playing) {
      final r = rate.clamp(0.0625, 16.0);
      if ((v.playbackRate - r).abs() > 0.01) v.playbackRate = r;
      if ((v.currentTime - t).abs() > 0.25 || v.ended) v.currentTime = t;
      if (v.paused) unawaited(v.play().toDart.then((_) {}, onError: (_) {}));
      if (v.readyState < 2 || v.seeking) return _again();
    } else {
      if (!v.paused) v.pause();
      await seekElement(v, us);
    }
    if (v.videoWidth == 0) return _again();
    try {
      final image = await imageOfFrame((
        source: v,
        width: v.videoWidth,
        height: v.videoHeight,
        rotation: _rotation,
      ), maxSide: maxSide);
      _last?.dispose();
      _last = image.clone();
      return SourceImage(image, rotation: _rotation);
    } on Object catch (e) {
      debugPrint('No frame at $us: $e');
      return _again();
    }
  }

  SourceImage? _again() {
    final last = _last;
    return last == null ? null : SourceImage(last.clone(), rotation: _rotation);
  }

  @override
  void pause() {
    if (!_video.paused) _video.pause();
  }

  @override
  void close() {
    _last?.dispose();
    _last = null;
    releaseVideoElement(_video);
  }
}

/// A clip decoded frame by frame (exports).
class _ReaderClip extends _Clip {
  _ReaderClip(this._reader);

  final WebFrameReader _reader;
  Future<void> _queue = Future.value();

  @override
  Future<SourceImage?> frame(int us, {required bool playing, required double rate, int? maxSide}) {
    // One decode at a time per clip.
    final result = _queue.then((_) async {
      final f = await _reader.frameAt(us);
      if (f == null) return null;
      return SourceImage(await imageOfFrame(f, maxSide: maxSide), rotation: f.rotation);
    });
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  @override
  void close() => _reader.close();
}

class _FrameSources implements CompositorSources {
  _FrameSources(this._loader);

  final WebSourceLoader _loader;
  final Map<String, SourceImage> images = {};
  final List<ui.Image> owned = [];

  @override
  SourceImage? imageOf(RenderSegment segment, int timeUs) => images[segment.clipId];

  @override
  LutTexture? lut(String resource) => _loader._luts[resource];

  @override
  ui.Image? matte(String resource, int sourceUs) => null;
}
