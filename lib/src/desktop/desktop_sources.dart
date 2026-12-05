import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart' show rootBundle;
import 'package:just_video_core/just_video_core.dart';

import '../compositor/compositor.dart';
import '../compositor/flutter_preview.dart';
import 'media_reader.dart';
import 'media_worker.dart';

/// Loads frames for the Flutter compositor on desktop: video through the
/// FFmpeg worker, pictures and graphics through Flutter's codecs, LUTs from
/// assets or files, mattes from matte files.
class DesktopSourceLoader implements FrameSourceLoader, PlaybackAwareLoader, ScrubAwareLoader {
  DesktopSourceLoader(this._worker, this._probes, {this.decodeScale = 1});

  final MediaWorker _worker;
  final Future<MediaInfo> Function(String path) _probes;

  /// Decode size relative to the output (exports use 1; never above source).
  final double decodeScale;

  final Map<String, ui.Image> _stills = {};
  final Map<String, Future<ui.Image?>> _stillLoads = {};
  final Map<String, LutTexture?> _luts = {};
  final Map<String, Future<void>> _lutLoads = {};
  final Map<String, MediaInfo> _infos = {};

  /// Images of the frame being shown; released when the next one is ready.
  List<ui.Image> _current = [];

  /// Playing (rather than paused or exporting): decoders that fall behind
  /// may catch up to a slightly later frame instead of the exact one.
  bool _playing = false;

  @override
  void setPlaying(bool playing) => _playing = playing;

  /// The playhead is being dragged: jumps show the keyframe before them.
  bool _scrubbing = false;

  @override
  void setScrubbing(bool scrubbing) => _scrubbing = scrubbing;

  @override
  Future<CompositorSources> prepare(RenderPlan plan, int timeUs, int width, int height) async {
    final sources = _FrameSources(this);
    final requests = <FrameRequest>[];
    final videoSegments = <RenderSegment>[];
    final waits = <Future<void>>[];
    final box = (math.max(width, height) * decodeScale).round();

    for (final layer in plan.videoLayers) {
      RenderSegment? s;
      for (final x in layer.segments) {
        if (timeUs >= x.startUs && timeUs < x.endUs) s = x;
      }
      if (s == null) continue;
      final uri = s.uri;
      for (final e in s.effects) {
        final r = e.resource;
        if (r == null) continue;
        if (e.type == 'color.lut' && !_luts.containsKey(r)) waits.add(_lutLoads[r] ??= _loadLut(r));
        if (e.type == 'key.matte') {
          waits.add(
            _matte(r, sourceTimeOf(s, timeUs - s.startUs)).then((m) {
              if (m != null) sources.mattes[r] = m;
            }),
          );
        }
      }
      if (uri == null) continue;
      switch (s.kind) {
        case SegmentKind.video:
          final path = pathOfUri(uri);
          waits.add(_info(path));
          requests.add((
            key: s.clipId,
            path: path,
            sourceUs: sourceTimeOf(s, timeUs - s.startUs),
            maxWidth: box,
            maxHeight: box,
            playing: _playing,
            scrubbing: _scrubbing,
          ));
          videoSegments.add(s);
        case SegmentKind.image:
          final segment = s;
          waits.add(
            _still(uri, box * 2).then((image) {
              if (image != null) sources.images[segment.clipId] = SourceImage(image);
            }),
          );
        default:
          break;
      }
    }

    if (requests.isNotEmpty) {
      waits.add(
        _worker.frames(requests).then((frames) async {
          for (var i = 0; i < frames.length; i++) {
            final f = frames[i];
            if (f == null) continue;
            final image = await imageFromRgba(f.pixels.materialize().asUint8List(), f.width, f.height);
            final s = videoSegments[i];
            final info = _infos[pathOfUri(s.uri!)];
            sources.images[s.clipId] = SourceImage(
              image,
              rotation: info?.rotation ?? 0,
              sourceSpace: switch (info?.colorTransfer) {
                'hlg' => 2,
                'pq' => 3,
                _ => 0,
              },
            );
            sources.owned.add(image);
          }
        }),
      );
    }
    await Future.wait(waits);
    final old = _current;
    _current = [...sources.owned, ...sources.mattes.values];
    // The previous frame's pictures are released once this one replaces it.
    scheduleMicrotask(() {
      for (final i in old) {
        i.dispose();
      }
    });
    return sources;
  }

  Future<void> _info(String path) async {
    if (_infos.containsKey(path)) return;
    _infos[path] = await _probes(path);
  }

  Future<ui.Image?> _still(String uri, int maxSide) {
    final cached = _stills[uri];
    if (cached != null) return Future.value(cached);
    return _stillLoads[uri] ??= () async {
      try {
        final bytes = await File(pathOfUri(uri)).readAsBytes();
        final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        final descriptor = await ui.ImageDescriptor.encoded(buffer);
        final k = math.min(1.0, maxSide / math.max(descriptor.width, descriptor.height));
        final codec = await descriptor.instantiateCodec(
          targetWidth: (descriptor.width * k).round(),
          targetHeight: (descriptor.height * k).round(),
        );
        final image = (await codec.getNextFrame()).image;
        codec.dispose();
        descriptor.dispose();
        buffer.dispose();
        if (_stills.length > 48) _stills.remove(_stills.keys.first)?.dispose();
        return _stills[uri] = image;
      } on Object {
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
          : await File(pathOfUri(resource)).readAsString();
      _luts[resource] = await LutTexture.of(CubeLut.parse(text));
    } on Object {
      _luts[resource] = null;
    }
  }

  Future<ui.Image?> _matte(String resource, int sourceUs) async {
    try {
      final m = await _worker.matte(resource, sourceUs);
      if (m == null) return null;
      final (w, h, pixels) = m;
      return await imageFromRgba(pixels.materialize().asUint8List(), w, h);
    } on Object {
      return null;
    }
  }

  @override
  void trim(RenderPlan plan) {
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
    for (final i in [..._stills.values, ..._current]) {
      i.dispose();
    }
    _stills.clear();
    _current = [];
  }
}

class _FrameSources implements CompositorSources {
  _FrameSources(this._loader);

  final DesktopSourceLoader _loader;
  final Map<String, SourceImage> images = {};
  final Map<String, ui.Image> mattes = {};
  final List<ui.Image> owned = [];

  @override
  SourceImage? imageOf(RenderSegment segment, int timeUs) => images[segment.clipId];

  @override
  LutTexture? lut(String resource) => _loader._luts[resource];

  @override
  ui.Image? matte(String resource, int sourceUs) => mattes[resource];
}
