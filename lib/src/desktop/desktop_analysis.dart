import 'dart:async';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../analysis.dart';
import '../compositor/vision.dart';
import '../video_engine.dart';
import 'media_reader.dart';

/// An analysis on its own isolate: progress as it goes, cancelled by
/// killing the isolate.
class IsolateAnalysisJob<T> implements AnalysisJob<T> {
  IsolateAnalysisJob._();

  /// Runs [task] (a top-level or static function) with [args] on a new
  /// isolate. [task] reports progress through the given callback.
  static Future<IsolateAnalysisJob<T>> start<T, A>(
    T Function(A args, void Function(double) progress) task,
    A args,
  ) async {
    final job = IsolateAnalysisJob<T>._();
    final port = ReceivePort();
    port.listen((message) {
      switch (message) {
        case ('progress', final double p):
          job._progress.value = p;
        case ('done', final Object? r):
          job._complete(r as T);
          port.close();
        case ('error', final String e):
          job._fail(VideoEngineException(e));
          port.close();
      }
    });
    final reply = port.sendPort;
    job._isolate = await Isolate.spawn(_entry<T, A>, (task, args, reply), debugName: 'jve-analysis');
    return job;
  }

  static void _entry<T, A>((T Function(A, void Function(double)), A, SendPort) message) {
    final (task, args, reply) = message;
    try {
      reply.send(('done', task(args, (p) => reply.send(('progress', p)))));
    } on Object catch (e) {
      reply.send(('error', e.toString()));
    }
  }

  Isolate? _isolate;
  final ValueNotifier<double> _progress = ValueNotifier(0);
  final Completer<T> _result = Completer();

  void _complete(T value) {
    if (!_result.isCompleted) _result.complete(value);
  }

  void _fail(Object error) {
    if (!_result.isCompleted) _result.completeError(error);
  }

  @override
  ValueListenable<double> get progress => _progress;

  @override
  Future<T> get result => _result.future;

  @override
  Future<void> cancel() async {
    _isolate?.kill(priority: Isolate.immediate);
    _fail(const AnalysisCancelled());
  }
}

/// Frames of `[startUs, endUs)` of [path] at [fps], upright, longest side
/// ≤ [maxSide], as luma.
Iterable<LumaFrame> _frames(String path, int startUs, int endUs, double fps, int maxSide) sync* {
  final r = MediaReader.open(path);
  try {
    final rotation = r.info.rotation;
    final step = (1000000 / fps).round();
    for (var t = startUs; t < endUs; t += step) {
      final f = r.frameAt(t, maxWidth: maxSide, maxHeight: maxSide);
      if (f == null) continue;
      final luma = LumaFrame.fromRgba(f.pixels, f.width, f.height, t);
      yield _upright(luma, rotation);
    }
  } finally {
    r.close();
  }
}

LumaFrame _upright(LumaFrame f, int rotation) {
  final r = ((rotation % 360) + 360) % 360;
  if (r == 0) return f;
  final w = f.width;
  final h = f.height;
  final ow = r == 180 ? w : h;
  final oh = r == 180 ? h : w;
  final out = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final (nx, ny) = switch (r) {
        90 => (h - 1 - y, x),
        180 => (w - 1 - x, h - 1 - y),
        _ => (y, w - 1 - x),
      };
      out[ny * ow + nx] = f.luma[y * w + x];
    }
  }
  return LumaFrame(out, ow, oh, f.timeUs);
}

/// Hard cuts of [path] (source times).
List<int> detectScenesTask((String, int, int, double) a, void Function(double) progress) {
  final (path, startUs, endUs, sensitivity) = a;
  final detector = SceneDetector(sensitivity);
  const fps = 10.0;
  final total = math.max(1, ((endUs - startUs) * fps / 1000000).ceil());
  var i = 0;
  for (final f in _frames(path, startUs, endUs, fps, 160)) {
    detector.add(f);
    if (++i % 10 == 0) progress(i / total);
  }
  return detector.cuts;
}

/// Positions of a rectangle (x, y, w, h normalised, display orientation)
/// followed through `[startUs, endUs)` of [path].
List<FramePoint> trackRegionTask(
  (String, int, int, double, double, double, double, double) a,
  void Function(double) progress,
) {
  final (path, startUs, endUs, x, y, w, h, fps) = a;
  RegionTracker? tracker;
  final out = <FramePoint>[];
  final total = math.max(1, ((endUs - startUs) * fps / 1000000).ceil());
  var i = 0;
  for (final f in _frames(path, startUs, endUs, fps, 320)) {
    if (tracker == null) {
      tracker = RegionTracker(f, x, y, w, h);
      out.add(FramePoint(timeUs: f.timeUs, x: x, y: y, w: w, h: h));
    } else {
      final (cx, cy, confidence) = tracker.track(f);
      out.add(FramePoint(timeUs: f.timeUs, x: cx, y: cy, w: w, h: h, confidence: confidence));
    }
    if (++i % 5 == 0) progress(i / total);
  }
  return out;
}
