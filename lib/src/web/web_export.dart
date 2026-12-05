import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:just_video_core/just_video_core.dart';

import '../compositor/audio_mix.dart';
import '../compositor/compositor.dart';
import '../compositor/gif_encoder.dart';
import '../media/mp4.dart';
import '../video_engine.dart';
import 'js.dart';
import 'web_audio.dart';
import 'web_files.dart';
import 'web_sources.dart';

/// Encodes H.264 video and AAC (or Opus) sound with WebCodecs into an MP4.
class WebMp4Writer {
  WebMp4Writer._(this.width, this.height, this.frameRate, this._keyEvery);

  final int width;
  final int height;
  final double frameRate;
  final int _keyEvery;

  late final VideoEncoderJs _video;
  AudioEncoderJs? _audio;
  String _audioCodec = '';
  Object? _error;
  Uint8List? _avcC;
  Uint8List? _audioConfig;
  final List<({Uint8List data, int ptsUs, int durationUs, bool isSync})> _videoChunks = [];
  final List<({Uint8List data, int ptsUs, int durationUs})> _audioChunks = [];
  int _audioFrames = 0;

  bool get hasAudio => _audio != null;

  int get _frameUs => (1000000 / frameRate).round();

  /// A writer of [width]×[height] (even) video; sound when [audio] and the
  /// browser can encode it. Key frames every [keyIntervalS] seconds.
  static Future<WebMp4Writer> open({
    required int width,
    required int height,
    required double frameRate,
    required int bitrate,
    bool audio = true,
    double keyIntervalS = 2,
  }) async {
    if (!canEncodeVideo) throw const VideoEngineException('This browser cannot encode video (no WebCodecs)');
    final w = WebMp4Writer._(width, height, frameRate, math.max(1, (frameRate * keyIntervalS).round()));
    JSObject? config;
    for (final codec in _h264Codecs(width, height, frameRate)) {
      final c = jsObject({
        'codec': codec.toJS,
        'width': width.toJS,
        'height': height.toJS,
        'bitrate': bitrate.toJS,
        'framerate': frameRate.toJS,
        'latencyMode': 'quality'.toJS,
        'avc': jsObject({'format': 'avc'.toJS}),
      });
      try {
        if (isSupported(await VideoEncoderJs.isConfigSupported(c).toDart)) {
          config = c;
          break;
        }
      } on Object {
        // Try the next profile.
      }
    }
    if (config == null) throw VideoEngineException('This browser cannot encode ${width}x$height H.264 video');
    w._video = VideoEncoderJs(jsObject({'output': w._onVideo.toJS, 'error': w._onError.toJS}))
      ..addEventListener('dequeue', w._onDequeue.toJS)
      ..configure(config);
    if (audio && hasGlobal('AudioEncoder') && hasGlobal('AudioData')) {
      for (final codec in const ['mp4a.40.2', 'opus']) {
        final c = jsObject({
          'codec': codec.toJS,
          'sampleRate': AudioMixer.sampleRate.toJS,
          'numberOfChannels': 2.toJS,
          'bitrate': 192000.toJS,
        });
        try {
          if (!isSupported(await AudioEncoderJs.isConfigSupported(c).toDart)) continue;
        } on Object {
          continue;
        }
        w._audioCodec = codec;
        w._audio = AudioEncoderJs(jsObject({'output': w._onAudio.toJS, 'error': w._onError.toJS}))
          ..addEventListener('dequeue', w._onDequeue.toJS)
          ..configure(c);
        break;
      }
    }
    return w;
  }

  /// H.264 codec strings to try, best profile first, at the level the size
  /// and rate need.
  static List<String> _h264Codecs(int width, int height, double fps) {
    final frame = ((width + 15) ~/ 16) * ((height + 15) ~/ 16);
    final rate = frame * fps;
    const levels = [
      (0x1E, 1620, 40500),
      (0x1F, 3600, 108000),
      (0x20, 5120, 216000),
      (0x28, 8192, 245760),
      (0x2A, 8704, 522240),
      (0x32, 22080, 589824),
      (0x33, 36864, 983040),
      (0x34, 36864, 2073600),
      (0x3C, 139264, 4177920),
      (0x3E, 139264, 16711680),
    ];
    final level = levels.firstWhere((l) => frame <= l.$2 && rate <= l.$3, orElse: () => levels.last).$1;
    final hex = level.toRadixString(16).padLeft(2, '0').toUpperCase();
    return ['avc1.6400$hex', 'avc1.4D00$hex', 'avc1.42E0$hex', 'avc1.640033', 'avc1.42E01F'];
  }

  void _onVideo(JSObject chunk, JSObject? metadata) {
    final c = chunk as EncodedChunkJs;
    _avcC ??= decoderDescription(metadata);
    _videoChunks.add((
      data: c.bytes(),
      ptsUs: c.timestamp.round(),
      durationUs: c.duration?.round() ?? _frameUs,
      isSync: c.type == 'key',
    ));
  }

  void _onAudio(JSObject chunk, JSObject? metadata) {
    final c = chunk as EncodedChunkJs;
    _audioConfig ??= decoderDescription(metadata);
    _audioChunks.add((data: c.bytes(), ptsUs: c.timestamp.round(), durationUs: c.duration?.round() ?? 0));
  }

  void _onError(JSObject error) => _error = error.getProperty<JSString?>('message'.toJS)?.toDart ?? 'Encoding failed';

  void _check() {
    final e = _error;
    if (e != null) throw VideoEngineException('$e');
  }

  Completer<void>? _dequeued;

  void _onDequeue(JSObject _) {
    final d = _dequeued;
    _dequeued = null;
    if (d != null && !d.isCompleted) d.complete();
  }

  /// Waits while the encoders are busy (woken by their dequeue events; the
  /// timer only covers browsers without them).
  Future<void> _room() async {
    while (_video.encodeQueueSize > 4 || (_audio?.encodeQueueSize ?? 0) > 8) {
      _check();
      final d = _dequeued = Completer<void>();
      await d.future.timeout(const Duration(milliseconds: 20), onTimeout: () {});
    }
    _check();
  }

  JSObject _encodeOptions(int index) => jsObject({'keyFrame': (index % _keyEvery == 0).toJS});

  int _ptsOf(int index) => (index * 1000000 / frameRate).round();

  /// Frame [index] from RGBA pixels (rows top first, [width]×[height]).
  Future<void> addRgba(Uint8List rgba, int index) async {
    await _room();
    final frame = VideoFrameJs(
      rgba.toJS,
      jsObject({
        'format': 'RGBA'.toJS,
        'codedWidth': width.toJS,
        'codedHeight': height.toJS,
        'timestamp': _ptsOf(index).toJS,
        'duration': _frameUs.toJS,
      }),
    );
    _video.encode(frame, _encodeOptions(index));
    frame.close();
  }

  /// Frame [index] from a canvas, bitmap or frame of the output size.
  Future<void> addImage(JSObject source, int index) async {
    await _room();
    final frame = VideoFrameJs(source, jsObject({'timestamp': _ptsOf(index).toJS, 'duration': _frameUs.toJS}));
    _video.encode(frame, _encodeOptions(index));
    frame.close();
  }

  /// The next interleaved stereo frames of sound at [AudioMixer.sampleRate].
  Future<void> addAudio(Float32List interleaved) async {
    final audio = _audio;
    if (audio == null) return;
    await _room();
    final n = interleaved.length ~/ 2;
    if (n == 0) return;
    final planar = Float32List(n * 2);
    for (var i = 0; i < n; i++) {
      planar[i] = interleaved[i * 2];
      planar[n + i] = interleaved[i * 2 + 1];
    }
    final data = AudioDataJs(
      jsObject({
        'format': 'f32-planar'.toJS,
        'sampleRate': AudioMixer.sampleRate.toJS,
        'numberOfFrames': n.toJS,
        'numberOfChannels': 2.toJS,
        'timestamp': (_audioFrames * 1000000 / AudioMixer.sampleRate).round().toJS,
        'data': planar.toJS,
      }),
    );
    audio.encode(data);
    data.close();
    _audioFrames += n;
  }

  /// Flushes the encoders; the finished file.
  Future<Uint8List> finish() async {
    await _video.flush().toDart;
    await _audio?.flush().toDart;
    _check();
    abort();
    final avcC = _avcC;
    if (avcC == null || _videoChunks.isEmpty) throw const VideoEngineException('The encoder produced no video');
    final mux = Mp4Muxer();
    final v = mux.addVideoTrack(width: width, height: height, avcC: avcC);
    for (final c in _videoChunks) {
      mux.addSample(v, c.data, ptsUs: c.ptsUs, durationUs: c.durationUs, isSync: c.isSync);
    }
    if (_audioChunks.isNotEmpty) {
      final aac = _audioCodec.startsWith('mp4a');
      final a = mux.addAudioTrack(
        sampleRate: AudioMixer.sampleRate,
        channels: 2,
        codec: aac ? 'mp4a' : 'Opus',
        // AAC-LC, 48 kHz, stereo when the encoder gave no config.
        config: _audioConfig ?? (aac ? Uint8List.fromList(const [0x11, 0x90]) : null),
      );
      final frameUs = aac ? 1024 * 1000000 ~/ AudioMixer.sampleRate : 20000;
      for (final c in _audioChunks) {
        mux.addSample(a, c.data, ptsUs: c.ptsUs, durationUs: c.durationUs > 0 ? c.durationUs : frameUs, isSync: true);
      }
    }
    final bytes = mux.finish();
    _videoChunks.clear();
    _audioChunks.clear();
    return bytes;
  }

  /// Stops encoding; nothing is written.
  void abort() {
    try {
      if (_video.state != 'closed') _video.close();
      final audio = _audio;
      if (audio != null && audio.state != 'closed') audio.close();
    } on Object {
      // Already closed.
    }
  }
}

/// An export in the browser: frames composited on the GPU, read back and
/// encoded with WebCodecs; the file goes to `opfs:jve_exports/…`.
class WebExportJob implements ExportJob {
  WebExportJob(this._compositor, this._loader, this._audio, this._plan, this._settings);

  final FrameCompositor _compositor;
  final WebSourceLoader _loader;
  final WebAudioStore _audio;
  final RenderPlan _plan;
  final ExportSettings _settings;
  final ValueNotifier<ExportStatus> _status = ValueNotifier(const ExportStatus(state: ExportState.running));
  final Completer<ExportStatus> _done = Completer();
  final Stopwatch _clock = Stopwatch();
  bool _cancelled = false;

  static const folder = 'jve_exports';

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
      // Earlier exports were handed to the browser's downloads already.
      await WebFiles.deleteFolder(folder);
      final result = _settings.format == ExportFormat.gif ? await _gif() : await _mp4();
      if (result == null) {
        _finish(const ExportStatus(state: ExportState.cancelled));
        return;
      }
      _finish(
        ExportStatus(
          state: ExportState.completed,
          progress: 1,
          path: result.$1,
          sizeBytes: result.$2,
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

  String get _baseName {
    final safe = _settings.fileName.replaceAll(RegExp(r'[^A-Za-z0-9 _-]'), '_');
    return safe.isEmpty ? 'export' : safe;
  }

  Future<Uint8List> _frame(int index, double fps, int w, int h) async {
    final t = math.min(_plan.durationUs - 1, (index * 1000000 / fps).round());
    final sources = await _loader.prepare(_plan, t, w, h);
    final image = _compositor.render(_plan, t, w, h, sources, frameIndex: index);
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    return data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
  }

  Future<(String, int)?> _mp4() async {
    final w = _settings.width & ~1;
    final h = _settings.height & ~1;
    final fps = _settings.frameRate.clamp(1.0, 120.0);
    final frames = math.max(1, (_plan.durationUs * fps / 1000000).ceil());
    final writer = await WebMp4Writer.open(
      width: w,
      height: h,
      frameRate: fps,
      bitrate: _settings.videoBitrate,
      audio: AudioMixer.audibleSegments(_plan).isNotEmpty,
    );
    final mixer = AudioMixer();
    var audioDone = 0;
    try {
      if (writer.hasAudio) await _audio.prepare(_plan);
      for (var i = 0; i < frames; i++) {
        if (_cancelled) {
          writer.abort();
          return null;
        }
        await writer.addRgba(await _frame(i, fps, w, h), i);
        final audioTarget = ((i + 1) * AudioMixer.sampleRate / fps).round();
        if (writer.hasAudio && (audioTarget - audioDone >= AudioMixer.sampleRate || i == frames - 1)) {
          await writer.addAudio(mixer.mix(_plan, audioDone, audioTarget - audioDone, _audio.samples));
          audioDone = audioTarget;
        }
        if (i % 3 == 0) _progress(0.97 * i / frames);
      }
      final bytes = await writer.finish();
      final uri = await WebFiles.save(folder, '$_baseName.mp4', bytesBlob(bytes, 'video/mp4'));
      return (uri, bytes.length);
    } catch (_) {
      writer.abort();
      rethrow;
    }
  }

  Future<(String, int)?> _gif() async {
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
    // Pass 2: the frames.
    final out = BytesBuilder(copy: false);
    final gif = GifEncoder(out.add, w, h, GifEncoder.palette(samples), (1000 / fps).round());
    for (var i = 0; i < frames; i++) {
      if (_cancelled) return null;
      gif.addFrame(await _frame(i, fps, w, h));
      if (i % 2 == 0) _progress(0.25 + 0.72 * i / frames);
    }
    gif.close();
    final bytes = out.takeBytes();
    final uri = await WebFiles.save(folder, '$_baseName.gif', bytesBlob(bytes, 'image/gif'));
    return (uri, bytes.length);
  }
}

/// A browser task (reverse, proxy) reported as an [ExportJob]; the task
/// returns the finished file's URI and checks [cancelled].
class WebTaskJob implements ExportJob {
  WebTaskJob(Future<String?> Function(WebTaskJob job) task) {
    _clock.start();
    task(this).then(
      (uri) => _finish(
        uri == null
            ? const ExportStatus(state: ExportState.cancelled)
            : ExportStatus(state: ExportState.completed, progress: 1, path: uri, elapsedMs: _clock.elapsedMilliseconds),
      ),
      onError: (Object e) => _finish(ExportStatus(state: ExportState.failed, error: e.toString())),
    );
  }

  final Stopwatch _clock = Stopwatch();
  final ValueNotifier<ExportStatus> _status = ValueNotifier(const ExportStatus(state: ExportState.running));
  final Completer<ExportStatus> _done = Completer();
  bool cancelled = false;

  void progress(double p) {
    if (!_done.isCompleted) {
      _status.value = ExportStatus(state: ExportState.running, progress: p, elapsedMs: _clock.elapsedMilliseconds);
    }
  }

  void _finish(ExportStatus s) {
    if (_done.isCompleted) return;
    _status.value = s;
    _done.complete(s);
  }

  @override
  ValueListenable<ExportStatus> get status => _status;

  @override
  Future<ExportStatus> get done => _done.future;

  @override
  Future<void> cancel() async => cancelled = true;
}
