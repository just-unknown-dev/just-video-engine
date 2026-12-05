import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:just_video_core/just_video_core.dart';

import '../compositor/compositor.dart';
import '../compositor/gif_encoder.dart';
import '../video_engine.dart';
import 'desktop_sources.dart';
import 'media_writer.dart';
import 'media_worker.dart';

/// An export on desktop: each frame composited on the GPU, read back and
/// encoded by FFmpeg on the worker; sound mixed and encoded alongside.
class DesktopExportJob implements ExportJob {
  DesktopExportJob(this._worker, this._compositor, this._loader, this._plan, this._settings, this._outputDir);

  final MediaWorker _worker;
  final FrameCompositor _compositor;
  final DesktopSourceLoader _loader;
  final RenderPlan _plan;
  final ExportSettings _settings;
  final String _outputDir;
  final ValueNotifier<ExportStatus> _status = ValueNotifier(const ExportStatus(state: ExportState.running));
  final Completer<ExportStatus> _done = Completer();
  final Stopwatch _clock = Stopwatch();
  bool _cancelled = false;

  @override
  ValueListenable<ExportStatus> get status => _status;

  @override
  Future<ExportStatus> get done => _done.future;

  @override
  Future<void> cancel() async => _cancelled = true;

  void start() => unawaited(_run());

  Future<void> _run() async {
    _clock.start();
    try {
      final path = _settings.format == ExportFormat.gif ? await _gif() : await _mp4();
      if (path == null) {
        _finish(const ExportStatus(state: ExportState.cancelled));
        return;
      }
      _finish(
        ExportStatus(
          state: ExportState.completed,
          progress: 1,
          path: path,
          sizeBytes: File(path).lengthSync(),
          elapsedMs: _clock.elapsedMilliseconds,
        ),
      );
    } on Object catch (e) {
      _finish(ExportStatus(state: ExportState.failed, error: e.toString(), elapsedMs: _clock.elapsedMilliseconds));
    } finally {
      _loader.dispose();
    }
  }

  void _finish(ExportStatus s) {
    _status.value = s;
    if (!_done.isCompleted) _done.complete(s);
  }

  void _progress(double p) => _status.value = ExportStatus(
    state: ExportState.running,
    progress: p.clamp(0.0, 1.0),
    elapsedMs: _clock.elapsedMilliseconds,
  );

  String _target(String extension) {
    final safe = _settings.fileName.replaceAll(RegExp(r'[^A-Za-z0-9 _-]'), '_');
    return '$_outputDir${Platform.pathSeparator}${safe}_${DateTime.now().millisecondsSinceEpoch}.$extension';
  }

  Future<Uint8List> _frame(int index, double fps, int w, int h) async {
    final t = math.min(_plan.durationUs - 1, (index * 1000000 / fps).round());
    final sources = await _loader.prepare(_plan, t, w, h);
    final image = _compositor.render(_plan, t, w, h, sources, frameIndex: index);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    return data!.buffer.asUint8List();
  }

  Future<String?> _mp4() async {
    final w = _settings.width & ~1;
    final h = _settings.height & ~1;
    final fps = _settings.frameRate.clamp(1.0, 120.0);
    final frames = math.max(1, (_plan.durationUs * fps / 1000000).ceil());
    final path = _target('mp4');
    await _worker.writerOpen(
      path,
      w,
      h,
      fps,
      _settings.videoBitrate,
      _settings.codec == ExportCodec.hevc ? VideoCodecChoice.hevc : VideoCodecChoice.h264,
    );
    var audioDone = 0;
    try {
      for (var i = 0; i < frames; i++) {
        if (_cancelled) {
          await _worker.writerAbort();
          return null;
        }
        final rgba = await _frame(i, fps, w, h);
        await _worker.writerFrame(TransferableTypedData.fromList([rgba]), i);
        final audioTarget = ((i + 1) * AudioMixerRate.rate / fps).round();
        if (audioTarget - audioDone >= AudioMixerRate.rate || i == frames - 1) {
          await _worker.writerAudio(_plan, audioDone, audioTarget - audioDone);
          audioDone = audioTarget;
        }
        if (i % 3 == 0) _progress(i / frames);
      }
      await _worker.writerFinish();
      return path;
    } catch (_) {
      await _worker.writerAbort();
      rethrow;
    }
  }

  Future<String?> _gif() async {
    final w = _settings.width & ~1;
    final h = _settings.height & ~1;
    final fps = _settings.frameRate.clamp(1.0, 30.0);
    final frames = math.max(1, (_plan.durationUs * fps / 1000000).ceil());
    // Pass 1: colours from a sample of frames.
    final samples = <int>[];
    for (var i = 0; i < frames; i += 4) {
      if (_cancelled) return null;
      GifEncoder.sample(await _frame(i, fps, w, h), samples);
      _progress(0.25 * i / frames);
    }
    final palette = GifEncoder.palette(samples);
    // Pass 2: the frames.
    final path = _target('gif');
    await _worker.gifOpen(path, w, h, palette, (1000 / fps).round());
    try {
      for (var i = 0; i < frames; i++) {
        if (_cancelled) {
          await _worker.gifClose();
          File(path).deleteSync();
          return null;
        }
        await _worker.gifFrame(TransferableTypedData.fromList([await _frame(i, fps, w, h)]));
        if (i % 2 == 0) _progress(0.25 + 0.75 * i / frames);
      }
    } finally {
      await _worker.gifClose();
    }
    return path;
  }
}

/// The sample rate the worker mixes and encodes at.
abstract final class AudioMixerRate {
  static const rate = 48000;
}

/// A worker task (reverse, proxy) reported as an [ExportJob].
class WorkerJob implements ExportJob {
  WorkerJob(Future<void> Function(void Function(double) progress) task, this._path) {
    _clock.start();
    task((p) {
      if (!_done.isCompleted) {
        _status.value = ExportStatus(state: ExportState.running, progress: p, elapsedMs: _clock.elapsedMilliseconds);
      }
    }).then(
      (_) => _finish(
        ExportStatus(
          state: ExportState.completed,
          progress: 1,
          path: _path,
          sizeBytes: File(_path).existsSync() ? File(_path).lengthSync() : 0,
          elapsedMs: _clock.elapsedMilliseconds,
        ),
      ),
      onError: (Object e) => _finish(ExportStatus(state: ExportState.failed, error: e.toString())),
    );
  }

  final String _path;
  final Stopwatch _clock = Stopwatch();
  final ValueNotifier<ExportStatus> _status = ValueNotifier(const ExportStatus(state: ExportState.running));
  final Completer<ExportStatus> _done = Completer();

  void _finish(ExportStatus s) {
    if (_done.isCompleted) return;
    _status.value = s;
    _done.complete(s);
  }

  @override
  ValueListenable<ExportStatus> get status => _status;

  @override
  Future<ExportStatus> get done => _done.future;

  /// The worker finishes the current task; its result is then ignored.
  @override
  Future<void> cancel() async => _finish(const ExportStatus(state: ExportState.cancelled));
}
