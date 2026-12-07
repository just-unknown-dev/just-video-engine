import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../analysis.dart';
import '../generation.dart';
import '../video_engine.dart';
import 'media_reader.dart';
import 'media_worker.dart' show pathOfUri;
import 'media_writer.dart';
import 'sd_runtime.dart';

/// A video generation on its own isolate.
///
/// The runtime blocks the isolate for the whole generation and calls back on
/// that isolate's thread, so progress goes out through an isolate-local
/// callback. Cancelling sets a native flag that the callback reads; the
/// callback then asks the runtime to stop, on the thread that owns the
/// context. One generation runs at a time: a new job waits for the last
/// one's isolate to finish (and free the graphics memory).
class DesktopGenerationJob implements VideoGenerationJob {
  DesktopGenerationJob._() {
    // A cancelled or failed job with nobody listening yet is not an
    // uncaught error; later listeners still get it.
    _result.future.ignore();
  }

  static Future<void> _previous = Future.value();

  /// Jobs started and not yet finished (their isolate has not exited).
  static var _unfinished = 0;

  /// Starts generating [request] into the MP4 at [outPath].
  static DesktopGenerationJob start(VideoGenerationRequest request, String outPath) {
    SdRuntime.claim(request.runtimeDirectory);
    final job = DesktopGenerationJob._();
    if (_unfinished > 0) job._stage.value = GenerationStage.waiting;
    _unfinished++;
    final previous = _previous;
    final finished = Completer<void>();
    _previous = finished.future;
    unawaited(
      job._run(previous, request, outPath).whenComplete(() {
        _unfinished--;
        finished.complete();
      }),
    );
    return job;
  }

  final ValueNotifier<double> _progress = ValueNotifier(0);
  final ValueNotifier<GenerationStage> _stage = ValueNotifier(GenerationStage.starting);
  final Completer<GeneratedVideo> _result = Completer();
  final Pointer<Int32> _cancelFlag = malloc<Int32>()..value = 0;

  Future<void> _run(Future<void> previous, VideoGenerationRequest request, String outPath) async {
    try {
      await previous;
      if (_cancelFlag.value != 0) return;
      _stage.value = GenerationStage.starting;
      final port = ReceivePort();
      final exit = ReceivePort();
      final exited = Completer<void>();
      port.listen((message) {
        switch (message) {
          case ('progress', final double p, final int phase, final int completed, final int total, final double step):
            _progress.value = p;
            _stage.value = GenerationStage(
              GenerationPhase.values[phase],
              completed: completed,
              total: total,
              stepSeconds: step,
            );
          case ('done', final GeneratedVideo video):
            _progress.value = 1;
            if (!_result.isCompleted) _result.complete(video);
          case ('cancelled',):
            _fail(const AnalysisCancelled());
          case ('error', final String e):
            _fail(VideoEngineException(e));
        }
      });
      exit.listen((_) => exited.complete());
      await Isolate.spawn(
        _entry,
        (request, outPath, port.sendPort, _cancelFlag.address),
        onExit: exit.sendPort,
        debugName: 'jve-generation',
      );
      await exited.future;
      port.close();
      exit.close();
      _fail(const VideoEngineException('Generation stopped unexpectedly'));
    } on Object catch (e) {
      _fail(e is VideoEngineException ? e : VideoEngineException(e.toString()));
    } finally {
      malloc.free(_cancelFlag);
    }
  }

  void _fail(Object error) {
    if (!_result.isCompleted) _result.completeError(error);
  }

  @override
  ValueListenable<double> get progress => _progress;

  @override
  ValueListenable<GenerationStage> get stage => _stage;

  @override
  Future<GeneratedVideo> get result => _result.future;

  @override
  Future<void> cancel() async {
    if (_result.isCompleted) return;
    _cancelFlag.value = 1;
    _fail(const AnalysisCancelled());
  }

  // ---------------------------------------------------------------------------
  // Generation isolate
  // ---------------------------------------------------------------------------

  static void _entry((VideoGenerationRequest, String, SendPort, int) args) {
    final (request, outPath, reply, flagAddress) = args;
    try {
      reply.send(('done', _generate(request, outPath, reply, Pointer<Int32>.fromAddress(flagAddress))));
    } on _Cancelled {
      reply.send(('cancelled',));
    } on Object catch (e) {
      reply.send(('error', e.toString()));
    }
  }

  static GeneratedVideo _generate(VideoGenerationRequest r, String outPath, SendPort reply, Pointer<Int32> cancelFlag) {
    final clock = Stopwatch()..start();
    final sd = SdRuntime.load(r.runtimeDirectory);
    final tracker = _Tracker(reply);
    tracker.report(GenerationPhase.starting, 0);

    final start = r.startImageUri == null ? null : startImageRgb(pathOfUri(r.startImageUri!), r.width, r.height);
    if (cancelFlag.value != 0) throw const _Cancelled();

    final ctxOpt = sd.ctxOptCreate();
    final ctxOut = calloc<Pointer<Void>>();
    var ctx = nullptr.cast<Void>();
    try {
      void path(String key, String? value) {
        if (value != null) sd.setString(ctxOpt, key, value);
      }

      path('diffusion_model_path', r.diffusionModel);
      path('t5xxl_path', r.textEncoder);
      path('llm_path', r.llm);
      path('embeddings_connectors_path', r.connectors);
      if (r.tinyVae != null) {
        path('taesd_path', r.tinyVae);
      } else {
        path('vae_path', r.vae);
      }
      path('audio_vae_path', r.audioVae);
      if (r.device != null) sd.setString(ctxOpt, 'backend', r.device!);
      if (r.threads != null) sd.setInt(ctxOpt, 'n_threads', r.threads!);
      if (sd.ctxCreate(ctxOpt, ctxOut) != 0) throw VideoEngineException('Cannot set up the model: ${sd.lastError}');
      ctx = ctxOut.value;
    } finally {
      sd.optFree(ctxOpt);
      calloc.free(ctxOut);
    }

    final callback = NativeCallable<SdProgressCallback>.isolateLocal((
      Pointer<SdGenerationProgress> p,
      Pointer<Void> _,
    ) {
      try {
        if (cancelFlag.value != 0) {
          sd.cancel(ctx, SdRuntime.cancelAll);
          return;
        }
        final e = p.ref;
        final name = e.stage == nullptr ? '' : e.stage.toDartString();
        final step = name == 'sampling' && e.stageData != nullptr
            ? e.stageData.cast<SdSamplingProgress>().ref.stepSeconds
            : 0.0;
        tracker.event(name, e.completed, e.total, step);
      } on Object {
        // Callbacks must not throw into the runtime.
      }
    });
    final resultOut = calloc<Pointer<Void>>();
    final opt = sd.vidGenOptCreate();
    var result = nullptr.cast<Void>();
    try {
      if (sd.setProgressCallback(ctx, callback.nativeFunction, nullptr, nullptr) != 0) {
        throw VideoEngineException('Cannot follow progress: ${sd.lastError}');
      }
      final seed = r.seed >= 0 ? r.seed : math.Random().nextInt(0x7fffffff);
      sd
        ..setString(opt, 'prompt', r.prompt)
        ..setInt(opt, 'width', r.width)
        ..setInt(opt, 'height', r.height)
        ..setInt(opt, 'video_frames', r.frames)
        ..setInt(opt, 'fps', r.fps)
        ..setInt(opt, 'seed', seed)
        ..setInt(opt, 'sample.steps', r.steps)
        ..setString(opt, 'sample.method', r.sampler)
        ..setFloat(opt, 'sample.guidance.txt_cfg', r.cfgScale);
      if (r.negativePrompt.isNotEmpty) sd.setString(opt, 'negative_prompt', r.negativePrompt);
      if (r.flowShift != null) sd.setFloat(opt, 'sample.flow_shift', r.flowShift!);
      if (r.tinyVae == null && r.tiledDecode) sd.setBool(opt, 'vae_tiling.enabled', true);
      if (start != null) sd.setImage(opt, 'init_image', start, r.width, r.height);

      if (cancelFlag.value != 0) throw const _Cancelled();
      final status = sd.generateVideo(ctx, opt, resultOut);
      if (cancelFlag.value != 0 || status == SdRuntime.statusCancelled) throw const _Cancelled();
      if (status != 0) throw VideoEngineException(_explain(status, sd.lastError));
      result = resultOut.value;

      return _save(sd, result, r, outPath, seed, tracker, cancelFlag, clock);
    } finally {
      if (result != nullptr) sd.resultFree(result);
      sd.optFree(opt);
      calloc.free(resultOut);
      sd.setProgressCallback(ctx, nullptr, nullptr, nullptr);
      callback.close();
      sd.ctxFree(ctx);
    }
  }

  static String _explain(int status, String error) => switch (status) {
    6 => 'Not enough memory for this video. Try a shorter or smaller video, or a smaller model. ($error)',
    7 => 'Cannot load the model files: $error',
    5 => 'This model cannot do that: $error',
    _ => 'Generation failed: $error',
  };

  /// Writes the result's frames (and sound) to [outPath].
  static GeneratedVideo _save(
    SdRuntime sd,
    Pointer<Void> result,
    VideoGenerationRequest r,
    String outPath,
    int seed,
    _Tracker tracker,
    Pointer<Int32> cancelFlag,
    Stopwatch clock,
  ) {
    final count = sd.resultImageCount(result);
    if (count == 0) throw const VideoEngineException('The model made no frames');
    final first = sd.resultImage(result, 0);
    final width = sd.tensorDim(first, 1);
    final height = sd.tensorDim(first, 2);
    final fps = sd.resultFps(result) > 0 ? sd.resultFps(result) : r.fps;

    Float32List? sound;
    final audio = sd.resultAudio(result);
    if (audio != nullptr && audio.ref.data != nullptr && audio.ref.sampleRate > 0) {
      final t = audio.ref.data;
      final channels = sd.tensorDim(t, 0);
      final samples = sd.tensorDim(t, 1);
      if (channels > 0 && samples > 0) {
        final data = sd.tensorData(t).cast<Float>().asTypedList(channels * samples);
        sound = stereo48k(data, channels, audio.ref.sampleRate);
      }
    }

    final dir = File(outPath).parent;
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final writer = MediaWriter.create(
      outPath,
      width: width,
      height: height,
      frameRate: fps.toDouble(),
      videoBitrate: math.max(4000000, (width * height * fps * 0.3).round()),
      audio: sound != null,
    );
    try {
      for (var i = 0; i < count; i++) {
        if (cancelFlag.value != 0) throw const _Cancelled();
        final t = sd.resultImage(result, i);
        final channels = sd.tensorDim(t, 0);
        final w = sd.tensorDim(t, 1);
        final h = sd.tensorDim(t, 2);
        final pixels = sd.tensorData(t).cast<Uint8>().asTypedList(channels * w * h);
        writer.addVideo(rgbaOf(pixels, channels, w, h, width, height), i);
        tracker.report(GenerationPhase.saving, 0.96 + 0.04 * (i + 1) / count, completed: i + 1, total: count);
      }
      if (sound != null) {
        // Exactly as long as the video.
        final samples = (count * 48000 / fps).round() * 2;
        writer.addAudio(sound.length >= samples ? Float32List.sublistView(sound, 0, samples) : sound);
      }
      writer.finish();
    } catch (_) {
      writer.abort();
      rethrow;
    }
    return GeneratedVideo(
      uri: Uri.file(outPath).toString(),
      width: width & ~1,
      height: height & ~1,
      frames: count,
      fps: fps,
      hasAudio: sound != null,
      seed: seed,
      elapsedMs: clock.elapsedMilliseconds,
    );
  }
}

class _Cancelled implements Exception {
  const _Cancelled();
}

/// Turns the runtime's stage events into one rising progress value.
class _Tracker {
  _Tracker(this._reply);

  final SendPort _reply;
  double _progress = 0;
  bool _sampled = false;
  (int, int, int, int)? _last;

  void event(String name, int completed, int total, double stepSeconds) {
    final f = total > 0 ? (completed / total).clamp(0.0, 1.0) : 0.0;
    if (name == 'sampling') {
      if (total > 0 && completed >= total) _sampled = true;
      report(GenerationPhase.sampling, 0.10 + 0.80 * f, completed: completed, total: total, stepSeconds: stepSeconds);
    } else if (_sampled) {
      final counted = name == 'tiling' || name == 'vae_decode';
      report(GenerationPhase.decoding, 0.90 + 0.06 * (counted ? f : 0), completed: completed, total: total);
    } else if (name == 'loading') {
      report(GenerationPhase.loading, 0.01 + 0.07 * f, completed: completed, total: total);
    } else {
      report(GenerationPhase.preparing, 0.08 + 0.02 * f, completed: completed, total: total);
    }
  }

  void report(GenerationPhase phase, double progress, {int completed = 0, int total = 0, double stepSeconds = 0}) {
    _progress = math.max(_progress, progress);
    // Loading reports every tensor: send only what changes the display.
    final key = (phase.index, (_progress * 1000).round(), completed, total);
    if (key == _last && stepSeconds == 0) return;
    _last = key;
    _reply.send(('progress', _progress, phase.index, completed, total, stepSeconds));
  }
}

/// RGB(A) frame data from the runtime as RGBA of [outWidth]×[outHeight]
/// (the writer's even size).
@visibleForTesting
Uint8List rgbaOf(Uint8List pixels, int channels, int width, int height, int outWidth, int outHeight) {
  final ow = outWidth & ~1;
  final oh = outHeight & ~1;
  final out = Uint8List(ow * oh * 4);
  for (var y = 0; y < oh && y < height; y++) {
    var s = y * width * channels;
    var d = y * ow * 4;
    for (var x = 0; x < ow && x < width; x++) {
      if (channels >= 3) {
        out[d] = pixels[s];
        out[d + 1] = pixels[s + 1];
        out[d + 2] = pixels[s + 2];
      } else {
        out[d] = out[d + 1] = out[d + 2] = pixels[s];
      }
      out[d + 3] = 255;
      s += channels;
      d += 4;
    }
  }
  return out;
}

/// Interleaved samples with [channels] at [rate] as interleaved stereo at
/// 48 kHz (linear interpolation).
@visibleForTesting
Float32List stereo48k(Float32List samples, int channels, int rate) {
  final n = samples.length ~/ channels;
  if (n == 0) return Float32List(0);
  final outN = (n * 48000 / rate).round();
  final out = Float32List(outN * 2);
  for (var i = 0; i < outN; i++) {
    final t = i * rate / 48000;
    final i0 = math.min(t.floor(), n - 1);
    final i1 = math.min(i0 + 1, n - 1);
    final frac = t - i0;
    for (var c = 0; c < 2; c++) {
      final sc = math.min(c, channels - 1);
      final a = samples[i0 * channels + sc];
      final b = samples[i1 * channels + sc];
      out[i * 2 + c] = a + (b - a) * frac;
    }
  }
  return out;
}

/// The picture at [path] upright, scaled to cover [width]×[height] and
/// cropped to its centre, as RGB.
Uint8List startImageRgb(String path, int width, int height) {
  final reader = MediaReader.open(path);
  try {
    final info = reader.info;
    final rotation = ((info.rotation % 360) + 360) % 360;
    final turned = rotation == 90 || rotation == 270;
    final uw = turned ? info.height : info.width;
    final uh = turned ? info.width : info.height;
    if (uw <= 0 || uh <= 0) throw const VideoEngineException('Cannot read the start picture');
    // Decode near the size needed, so the scaler (not us) does the shrinking.
    final scale = math.max(width / uw, height / uh);
    final needW = (info.width * scale).ceil() + 2;
    final needH = (info.height * scale).ceil() + 2;
    final frame = reader.frameAt(0, maxWidth: math.max(needW, 16), maxHeight: math.max(needH, 16));
    if (frame == null) throw const VideoEngineException('Cannot read the start picture');
    return coverRgb(frame.pixels, frame.width, frame.height, rotation, width, height);
  } finally {
    reader.close();
  }
}

/// [rgba] (coded orientation, turned by [rotation] clockwise to be upright)
/// scaled to cover [width]×[height], centre-cropped, bilinear, as RGB.
@visibleForTesting
Uint8List coverRgb(Uint8List rgba, int sw, int sh, int rotation, int width, int height) {
  final turned = rotation == 90 || rotation == 270;
  final uw = turned ? sh : sw;
  final uh = turned ? sw : sh;
  final scale = math.max(width / uw, height / uh);
  final ox = (uw - width / scale) / 2;
  final oy = (uh - height / scale) / 2;
  final out = Uint8List(width * height * 3);
  var d = 0;
  for (var y = 0; y < height; y++) {
    final uy = (y + 0.5) / scale + oy - 0.5;
    for (var x = 0; x < width; x++) {
      final ux = (x + 0.5) / scale + ox - 0.5;
      // Upright (ux, uy) to coded (sx, sy).
      final (sx, sy) = switch (rotation) {
        90 => (uy, sh - 1 - ux),
        180 => (sw - 1 - ux, sh - 1 - uy),
        270 => (sw - 1 - uy, ux),
        _ => (ux, uy),
      };
      final cx = sx.clamp(0.0, sw - 1.0);
      final cy = sy.clamp(0.0, sh - 1.0);
      final x0 = cx.floor();
      final y0 = cy.floor();
      final x1 = math.min(x0 + 1, sw - 1);
      final y1 = math.min(y0 + 1, sh - 1);
      final fx = cx - x0;
      final fy = cy - y0;
      for (var c = 0; c < 3; c++) {
        final a = rgba[(y0 * sw + x0) * 4 + c];
        final b = rgba[(y0 * sw + x1) * 4 + c];
        final cc = rgba[(y1 * sw + x0) * 4 + c];
        final dd = rgba[(y1 * sw + x1) * 4 + c];
        final top = a + (b - a) * fx;
        final bottom = cc + (dd - cc) * fx;
        out[d++] = (top + (bottom - top) * fy).round().clamp(0, 255);
      }
    }
  }
  return out;
}
