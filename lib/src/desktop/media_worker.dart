import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:just_video_core/just_video_core.dart';

import '../compositor/audio_mix.dart';
import '../compositor/gif_encoder.dart';
import '../compositor/png.dart';
import 'ffmpeg.dart';
import 'matte_file.dart';
import 'media_reader.dart';
import 'media_writer.dart';

/// A frame wanted for a segment: decoder [key] (one per clip, so two clips of
/// one file decode independently), the file, the source time and the box the
/// picture should fit. While [playing], a decoder that fell behind may catch
/// up to a slightly later frame (see [MediaReader.frameAt]). While
/// [scrubbing], a jump shows the keyframe before the time at once (a few
/// frames on stays exact); the exact frame comes when the drag ends.
typedef FrameRequest = ({
  String key,
  String path,
  int sourceUs,
  int maxWidth,
  int maxHeight,
  bool playing,
  bool scrubbing,
});

/// A decoded frame handed across isolates without copying.
typedef WorkerFrame = ({TransferableTypedData pixels, int width, int height, int ptsUs});

/// FFmpeg work on a background isolate: decoding for previews and exports,
/// probing, thumbnails, waveforms, audio mixing and encoding. Requests run
/// one at a time, so previews get a worker of their own.
class MediaWorker {
  MediaWorker._(this._isolate, this._send, this._receive);

  static Future<MediaWorker> spawn() async {
    final receive = ReceivePort();
    final isolate = await Isolate.spawn(_main, receive.sendPort, debugName: 'jve-media');
    final ready = Completer<SendPort>();
    late final MediaWorker worker;
    receive.listen((message) {
      if (message is SendPort) {
        ready.complete(message);
        return;
      }
      worker._onMessage(message);
    });
    worker = MediaWorker._(isolate, await ready.future, receive);
    return worker;
  }

  final Isolate _isolate;
  final SendPort _send;
  final ReceivePort _receive;
  int _nextId = 0;
  final Map<int, Completer<Object?>> _pending = {};
  final Map<int, void Function(double)> _progress = {};

  void _onMessage(Object? message) {
    switch (message) {
      case ('progress', final int id, final double value):
        _progress[id]?.call(value);
      case (final int id, final Object? result, final String? error):
        final c = _pending.remove(id);
        _progress.remove(id);
        if (c == null) return;
        if (error != null) {
          c.completeError(FFmpegException(error));
        } else {
          c.complete(result);
        }
    }
  }

  Future<T> _call<T>(String op, Object? args, {void Function(double)? onProgress}) {
    final id = _nextId++;
    final c = Completer<Object?>();
    _pending[id] = c;
    if (onProgress != null) _progress[id] = onProgress;
    _send.send((id, op, args));
    return c.future.then((v) => v as T);
  }

  Future<MediaInfo> probe(String path) => _call('probe', path);

  Future<List<WorkerFrame?>> frames(List<FrameRequest> requests) => _call('frames', requests);

  /// PNG of the keyframe at or before [timeUs], longest side ≤ [maxSize].
  Future<Uint8List?> thumbnail(String path, int timeUs, int maxSize) => _call('thumbnail', (path, timeUs, maxSize));

  /// Peak levels (0..255), [perSecond] per second; null without audio.
  Future<Uint8List?> waveform(String path, int perSecond) => _call('waveform', (path, perSecond));

  /// Writes the frame at [timeUs] as a PNG at [outPath]; returns its size.
  Future<(int, int)> extractFrame(String path, int timeUs, int maxSide, String outPath) =>
      _call('extractFrame', (path, timeUs, maxSide, outPath));

  /// The mix of [plan] from [startUs] to its end as a 16-bit WAV at [outPath].
  Future<void> renderWav(RenderPlan plan, int startUs, String outPath, {int? endUs}) =>
      _call('renderWav', (plan, startUs, endUs ?? plan.durationUs, outPath));

  Future<(int, int, TransferableTypedData)?> matte(String path, int sourceUs) => _call('matte', (path, sourceUs));

  /// `[startUs, endUs)` of [path]'s sound as a 16 kHz mono WAV (for
  /// dictation); returns its duration.
  Future<int> speechWav(String path, int startUs, int endUs, String outPath) =>
      _call('speechWav', (path, startUs, endUs, outPath));

  /// Starts an export file; returns the video encoder used.
  Future<String> writerOpen(String path, int width, int height, double fps, int bitrate, VideoCodecChoice codec) =>
      _call('writerOpen', (path, width, height, fps, bitrate, codec));

  Future<void> writerFrame(TransferableTypedData rgba, int index) => _call('writerFrame', (rgba, index));

  /// Mixes and encodes the sound of `[startSample, startSample + count)`.
  Future<void> writerAudio(RenderPlan plan, int startSample, int count) =>
      _call('writerAudio', (plan, startSample, count));

  /// Starts a GIF at [path] with a fixed [palette] (0xRRGGBB colours).
  Future<void> gifOpen(String path, int width, int height, List<int> palette, int delayMs) =>
      _call('gifOpen', (path, width, height, palette, delayMs));

  Future<void> gifFrame(TransferableTypedData rgba) => _call('gifFrame', rgba);

  Future<void> gifClose() => _call('gifClose', null);

  Future<void> writerFinish() => _call('writerFinish', null);
  Future<void> writerAbort() => _call('writerAbort', null);

  /// Transcodes [path] to a small H.264 proxy at [outPath].
  Future<void> transcode(String path, String outPath, int shortSide, {void Function(double)? onProgress}) =>
      _call('transcode', (path, outPath, shortSide), onProgress: onProgress);

  /// Renders `[startUs, endUs)` of [path] backwards into [outPath].
  Future<void> reverse(
    String path,
    int startUs,
    int endUs,
    int fps,
    int maxShortSide,
    String outPath, {
    void Function(double)? onProgress,
  }) => _call('reverse', (path, startUs, endUs, fps, maxShortSide, outPath), onProgress: onProgress);

  /// Closes decoders whose key starts with [prefix].
  Future<void> release(String prefix) => _call('release', prefix);

  void dispose() {
    _isolate.kill(priority: Isolate.immediate);
    _receive.close();
    for (final c in _pending.values) {
      c.completeError(const FFmpegException('Media worker stopped'));
    }
    _pending.clear();
  }
}

// -----------------------------------------------------------------------------
// The isolate
// -----------------------------------------------------------------------------

void _main(SendPort reply) {
  final port = ReceivePort();
  reply.send(port.sendPort);
  final state = _WorkerState(reply);
  port.listen((message) {
    final (int id, String op, Object? args) = message as (int, String, Object?);
    try {
      reply.send((id, state.handle(id, op, args), null));
    } on Object catch (e) {
      reply.send((id, null, e.toString()));
    }
  });
}

class _WorkerState {
  _WorkerState(this._reply);

  final SendPort _reply;
  final Map<String, MediaReader> _readers = {};
  final Map<String, DateTime> _lastUse = {};
  final Map<String, MatteFile> _mattes = {};
  MediaWriter? _writer;
  AudioMixer _exportMixer = AudioMixer();
  GifEncoder? _gif;
  RandomAccessFile? _gifFile;

  Object? handle(int id, String op, Object? args) {
    _closeIdle();
    return switch (op) {
      'probe' => _probe(args! as String),
      'frames' => _frames(args! as List<FrameRequest>),
      'thumbnail' => _thumbnail(args! as (String, int, int)),
      'waveform' => _waveform(args! as (String, int)),
      'extractFrame' => _extractFrame(args! as (String, int, int, String)),
      'renderWav' => _renderWav(args! as (RenderPlan, int, int, String)),
      'matte' => _matte(args! as (String, int)),
      'speechWav' => _speechWav(args! as (String, int, int, String)),
      'writerOpen' => _writerOpen(args! as (String, int, int, double, int, VideoCodecChoice)),
      'writerFrame' => _writerFrame(args! as (TransferableTypedData, int)),
      'writerAudio' => _writerAudio(args! as (RenderPlan, int, int)),
      'writerFinish' => _writerFinish(),
      'gifOpen' => _gifOpen(args! as (String, int, int, List<int>, int)),
      'gifFrame' => _gifFrame(args! as TransferableTypedData),
      'gifClose' => _gifClose(),
      'writerAbort' => _writerAbort(),
      'transcode' => _transcode(id, args! as (String, String, int)),
      'reverse' => _reverse(id, args! as (String, int, int, int, int, String)),
      'release' => _release(args! as String),
      _ => throw ArgumentError('Unknown op $op'),
    };
  }

  /// Readers used by the latest frame request: what is on screen, kept open
  /// however long it stays there (reopening a large file and seeking back
  /// would stall the next play).
  Set<String> _inUse = const {};

  static String _keyOf(String key, String path, {required bool audio}) => '${audio ? 'a' : 'v'}|$key|$path';

  /// A kept reader. Its [MediaInfo.rotation] is only found when
  /// [probeRotation] (callers that turn pictures upright).
  MediaReader _reader(
    String key,
    String path, {
    required bool audio,
    int threads = 0,
    bool keyframesOnly = false,
    bool probeRotation = false,
  }) {
    final k = _keyOf(key, path, audio: audio);
    _lastUse[k] = DateTime.now();
    return _readers[k] ??= MediaReader.open(
      path,
      video: !audio,
      audio: audio,
      threads: threads,
      keyframesOnly: keyframesOnly,
      probeRotation: probeRotation,
    );
  }

  void _closeIdle() {
    final now = DateTime.now();
    final stale = [
      for (final e in _lastUse.entries)
        if (now.difference(e.value).inSeconds > 15 && !_inUse.contains(e.key)) e.key,
    ];
    for (final k in stale) {
      _readers.remove(k)?.close();
      _lastUse.remove(k);
    }
  }

  Object? _release(String prefix) {
    final keys = _readers.keys.where((k) => k.split('|')[1].startsWith(prefix)).toList();
    for (final k in keys) {
      _readers.remove(k)?.close();
      _lastUse.remove(k);
    }
    return null;
  }

  MediaInfo _probe(String path) {
    // One thread: the probe decodes a single frame (for its rotation).
    final r = MediaReader.open(path, threads: 1);
    try {
      return r.info;
    } finally {
      r.close();
    }
  }

  List<WorkerFrame?> _frames(List<FrameRequest> requests) {
    _inUse = {
      for (final q in requests) ...[
        _keyOf(q.key, q.path, audio: false),
        if (q.scrubbing) _keyOf('scrub', q.path, audio: false),
      ],
    };
    return [for (final q in requests) _frame(q)];
  }

  WorkerFrame? _frame(FrameRequest q) {
    try {
      final exact = _reader(q.key, q.path, audio: false);
      final RgbaFrame? f;
      if (q.scrubbing && !exact.isNear(q.sourceUs)) {
        // A jump along a drag: the keyframe before it, decoded alone.
        f = _reader(
          'scrub',
          q.path,
          audio: false,
          threads: 1,
          keyframesOnly: true,
        ).keyframeAt(q.sourceUs, maxWidth: q.maxWidth, maxHeight: q.maxHeight);
      } else {
        f = exact.frameAt(q.sourceUs, maxWidth: q.maxWidth, maxHeight: q.maxHeight, playing: q.playing);
      }
      if (f == null) return null;
      return (pixels: TransferableTypedData.fromList([f.pixels]), width: f.width, height: f.height, ptsUs: f.ptsUs);
    } on Object {
      return null;
    }
  }

  /// Thumbnails come from one kept reader per file that decodes keyframes
  /// alone, on one thread: a seek and a single picture each, rather than
  /// opening the file and decoding up to an exact frame.
  Uint8List? _thumbnail((String, int, int) a) {
    final (path, timeUs, maxSize) = a;
    final r = _reader('thumbnails', path, audio: false, threads: 1, keyframesOnly: true, probeRotation: true);
    final f = r.keyframeAt(timeUs, maxWidth: maxSize, maxHeight: maxSize);
    if (f == null) return null;
    final (pixels, w, h) = _rotate(f.pixels, f.width, f.height, r.info.rotation);
    return encodePng(pixels, w, h, level: 1);
  }

  (int, int) _extractFrame((String, int, int, String) a) {
    final (path, timeUs, maxSide, outPath) = a;
    final r = MediaReader.open(path);
    try {
      final f =
          r.frameAt(timeUs, maxWidth: maxSide, maxHeight: maxSide) ?? (throw FFmpegException('No frame at $timeUs'));
      final (pixels, w, h) = _rotate(f.pixels, f.width, f.height, r.info.rotation);
      File(outPath)
        ..createSync(recursive: true)
        ..writeAsBytesSync(encodePng(pixels, w, h));
      return (w, h);
    } finally {
      r.close();
    }
  }

  /// RGBA turned upright by a clockwise [rotation].
  static (Uint8List, int, int) _rotate(Uint8List src, int w, int h, int rotation) {
    final r = ((rotation % 360) + 360) % 360;
    if (r == 0) return (src, w, h);
    final ow = r == 180 ? w : h;
    final oh = r == 180 ? h : w;
    final out = Uint8List(src.length);
    final s32 = src.buffer.asUint32List(src.offsetInBytes, w * h);
    final o32 = out.buffer.asUint32List(0, w * h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final (nx, ny) = switch (r) {
          90 => (h - 1 - y, x),
          180 => (w - 1 - x, h - 1 - y),
          _ => (y, w - 1 - x),
        };
        o32[ny * ow + nx] = s32[y * w + x];
      }
    }
    return (out, ow, oh);
  }

  Uint8List? _waveform((String, int) a) {
    final (path, perSecond) = a;
    final r = MediaReader.open(path, video: false, audio: true);
    try {
      if (!r.info.hasAudio) return null;
      final total = (r.info.durationUs * perSecond / 1000000).ceil();
      final per = MediaReader.sampleRate ~/ perSecond;
      final peaks = Uint8List(total);
      // A second per read: many small reads cost more than the decoding.
      for (var first = 0; first < total; first += perSecond) {
        final n = math.min(perSecond, total - first);
        final s = r.readSamples(first * per, n * per);
        for (var i = 0; i < n; i++) {
          var peak = 0.0;
          for (var j = i * per * 2; j < (i + 1) * per * 2; j++) {
            final v = s[j].abs();
            if (v > peak) peak = v;
          }
          peaks[first + i] = (math.min(1.0, peak) * 255).round();
        }
      }
      return peaks;
    } finally {
      r.close();
    }
  }

  Float32List _segmentSamples(RenderSegment s, int start, int count) {
    final uri = s.uri;
    if (uri == null) return Float32List(count * 2);
    try {
      return _reader(s.clipId, _pathOf(uri), audio: true).readSamples(start, count);
    } on Object {
      return Float32List(count * 2);
    }
  }

  Object? _renderWav((RenderPlan, int, int, String) a) {
    final (plan, startUs, endUs, outPath) = a;
    final start = (startUs * AudioMixer.sampleRate / 1000000).round();
    final end = (endUs * AudioMixer.sampleRate / 1000000).round();
    final count = math.max(0, end - start);
    final file = File(outPath)..createSync(recursive: true);
    final sink = file.openSync(mode: FileMode.write);
    try {
      sink.writeFromSync(_wavHeader(count));
      final segments = AudioMixer.audibleSegments(plan);
      final mixer = AudioMixer();
      const chunk = 48000;
      for (var s = start; s < end; s += chunk) {
        final n = math.min(chunk, end - s);
        final mix = mixer.mix(plan, s, n, _segmentSamples, segments: segments);
        final pcm = Int16List(mix.length);
        for (var i = 0; i < mix.length; i++) {
          pcm[i] = (mix[i] * 32767).round().clamp(-32768, 32767);
        }
        sink.writeFromSync(pcm.buffer.asUint8List());
      }
    } finally {
      sink.closeSync();
    }
    return null;
  }

  static Uint8List _wavHeader(int frames, {int rate = AudioMixer.sampleRate, int channels = 2}) {
    final data = frames * 2 * channels;
    final b = ByteData(44);
    void str(int at, String s) {
      for (var i = 0; i < 4; i++) {
        b.setUint8(at + i, s.codeUnitAt(i));
      }
    }

    str(0, 'RIFF');
    b.setUint32(4, 36 + data, Endian.little);
    str(8, 'WAVE');
    str(12, 'fmt ');
    b
      ..setUint32(16, 16, Endian.little)
      ..setUint16(20, 1, Endian.little)
      ..setUint16(22, channels, Endian.little)
      ..setUint32(24, rate, Endian.little)
      ..setUint32(28, rate * 2 * channels, Endian.little)
      ..setUint16(32, 2 * channels, Endian.little)
      ..setUint16(34, 16, Endian.little);
    str(36, 'data');
    b.setUint32(40, data, Endian.little);
    return b.buffer.asUint8List();
  }

  int _speechWav((String, int, int, String) a) {
    final (path, startUs, endUs, outPath) = a;
    final r = MediaReader.open(path, video: false, audio: true);
    try {
      if (!r.info.hasAudio) throw const FFmpegException('No sound to transcribe');
      final start = (startUs * MediaReader.sampleRate / 1000000).round();
      final count = ((endUs - startUs) * MediaReader.sampleRate / 1000000).round();
      final out = BytesBuilder(copy: false);
      var frames = 0;
      const chunk = 48000;
      for (var s = 0; s < count; s += chunk) {
        final n = math.min(chunk, count - s);
        final stereo = r.readSamples(start + s, n);
        // Mono, then 48 kHz to 16 kHz by averaging each three samples.
        final mono = Int16List(n ~/ 3);
        for (var i = 0; i < mono.length; i++) {
          var sum = 0.0;
          for (var k = 0; k < 3; k++) {
            final j = (i * 3 + k) * 2;
            sum += stereo[j] + stereo[j + 1];
          }
          mono[i] = (sum / 6 * 32767).round().clamp(-32768, 32767);
        }
        out.add(mono.buffer.asUint8List());
        frames += mono.length;
      }
      final file = File(outPath)..createSync(recursive: true);
      file.writeAsBytesSync([..._wavHeader(frames, rate: 16000, channels: 1), ...out.takeBytes()]);
      return frames * 1000000 ~/ 16000;
    } finally {
      r.close();
    }
  }

  (int, int, TransferableTypedData)? _matte((String, int) a) {
    final (uri, us) = a;
    final path = _pathOf(uri);
    final file = _mattes[path] ??= MatteFile.open(path);
    final m = file.maskAt(us);
    if (m == null) return null;
    final (w, h, mask) = m;
    final rgba = Uint8List(w * h * 4);
    for (var i = 0; i < w * h; i++) {
      rgba[i * 4] = mask[i];
      rgba[i * 4 + 1] = mask[i];
      rgba[i * 4 + 2] = mask[i];
      rgba[i * 4 + 3] = 255;
    }
    return (w, h, TransferableTypedData.fromList([rgba]));
  }

  String _writerOpen((String, int, int, double, int, VideoCodecChoice) a) {
    final (path, w, h, fps, bitrate, codec) = a;
    _writer?.abort();
    _exportMixer = AudioMixer();
    final writer = _writer = MediaWriter.create(
      path,
      width: w,
      height: h,
      frameRate: fps,
      videoBitrate: bitrate,
      codec: codec,
    );
    return writer.videoEncoder;
  }

  Object? _writerFrame((TransferableTypedData, int) a) {
    final (rgba, index) = a;
    _writer!.addVideo(rgba.materialize().asUint8List(), index);
    return null;
  }

  Object? _writerAudio((RenderPlan, int, int) a) {
    final (plan, start, count) = a;
    final writer = _writer!;
    if (!writer.hasAudio) return null;
    writer.addAudio(_exportMixer.mix(plan, start, count, _segmentSamples));
    return null;
  }

  Object? _writerFinish() {
    _writer?.finish();
    _writer = null;
    return null;
  }

  Object? _gifOpen((String, int, int, List<int>, int) a) {
    final (path, w, h, palette, delayMs) = a;
    _gifClose();
    final file = _gifFile = (File(path)..createSync(recursive: true)).openSync(mode: FileMode.write);
    _gif = GifEncoder(file.writeFromSync, w, h, palette, delayMs);
    return null;
  }

  Object? _gifFrame(TransferableTypedData rgba) {
    _gif!.addFrame(rgba.materialize().asUint8List());
    return null;
  }

  Object? _gifClose() {
    _gif?.close();
    _gif = null;
    _gifFile?.closeSync();
    _gifFile = null;
    return null;
  }

  Object? _writerAbort() {
    _writer?.abort();
    _writer = null;
    return null;
  }

  Object? _transcode(int id, (String, String, int) a) {
    final (path, outPath, shortSide) = a;
    final r = MediaReader.open(path, audio: true);
    MediaWriter? w;
    try {
      final info = r.info;
      final turned = info.rotation % 180 != 0;
      final dw = turned ? info.height : info.width;
      final dh = turned ? info.width : info.height;
      final k = math.min(1.0, shortSide / math.max(1, math.min(dw, dh)));
      final ow = math.max(2, (dw * k / 2).round() * 2);
      final oh = math.max(2, (dh * k / 2).round() * 2);
      final fps = info.frameRate > 0 ? info.frameRate : 30.0;
      final writer = w = MediaWriter.create(
        '$outPath.part',
        width: ow,
        height: oh,
        frameRate: fps,
        videoBitrate: 2500000,
      );
      final frames = math.max(1, (info.durationUs * fps / 1000000).round());
      final perFrame = (MediaReader.sampleRate / fps).round();
      final boxW = turned ? oh : ow;
      final boxH = turned ? ow : oh;
      for (var i = 0; i < frames; i++) {
        final t = (i * 1000000 / fps).round();
        final f = r.frameAt(t, maxWidth: boxW, maxHeight: boxH);
        if (f != null) {
          final (pixels, fw, fh) = _rotate(f.pixels, f.width, f.height, info.rotation);
          writer.addVideo(fw == ow && fh == oh ? pixels : _fit(pixels, fw, fh, ow, oh), i);
        }
        if (writer.hasAudio && info.hasAudio) writer.addAudio(r.readSamples(i * perFrame, perFrame));
        if (i % 10 == 0) _reply.send(('progress', id, i / frames));
      }
      writer.finish();
      w = null;
      File('$outPath.part').renameSync(outPath);
      return null;
    } finally {
      w?.abort();
      r.close();
    }
  }

  Object? _reverse(int id, (String, int, int, int, int, String) a) {
    final (path, startUs, endUs, fps, maxShortSide, outPath) = a;
    final r = MediaReader.open(path, audio: true);
    MediaWriter? w;
    try {
      final info = r.info;
      final turned = info.rotation % 180 != 0;
      final dw = turned ? info.height : info.width;
      final dh = turned ? info.width : info.height;
      final k = math.min(1.0, maxShortSide / math.max(1, math.min(dw, dh)));
      final ow = math.max(2, (dw * k / 2).round() * 2);
      final oh = math.max(2, (dh * k / 2).round() * 2);
      final writer = w = MediaWriter.create(
        '$outPath.part',
        width: ow,
        height: oh,
        frameRate: fps.toDouble(),
        videoBitrate: 8000000,
      );
      final step = 1000000 ~/ fps;
      final frames = math.max(1, (endUs - startUs) ~/ step);
      // Frames are pulled from the end; decoding backwards seeks per GOP.
      for (var i = 0; i < frames; i++) {
        final t = endUs - step ~/ 2 - i * step;
        final f = r.frameAt(math.max(startUs, t), maxWidth: turned ? oh : ow, maxHeight: turned ? ow : oh);
        if (f != null) {
          final (pixels, fw, fh) = _rotate(f.pixels, f.width, f.height, info.rotation);
          writer.addVideo(fw == ow && fh == oh ? pixels : _fit(pixels, fw, fh, ow, oh), i);
        }
        if (i % 5 == 0) _reply.send(('progress', id, 0.8 * i / frames));
      }
      if (writer.hasAudio && info.hasAudio) {
        final start = (startUs * MediaReader.sampleRate / 1000000).round();
        final count = ((endUs - startUs) * MediaReader.sampleRate / 1000000).round();
        final samples = r.readSamples(start, count);
        final reversed = Float32List(samples.length);
        for (var i = 0; i < count; i++) {
          reversed[i * 2] = samples[(count - 1 - i) * 2];
          reversed[i * 2 + 1] = samples[(count - 1 - i) * 2 + 1];
        }
        writer.addAudio(reversed);
      }
      writer.finish();
      w = null;
      File('$outPath.part').renameSync(outPath);
      return null;
    } finally {
      w?.abort();
      r.close();
    }
  }

  /// Nearest-neighbour resize (only for off-by-a-pixel sizes after scaling).
  static Uint8List _fit(Uint8List src, int w, int h, int ow, int oh) {
    final out = Uint8List(ow * oh * 4);
    final s32 = src.buffer.asUint32List(src.offsetInBytes, w * h);
    final o32 = out.buffer.asUint32List(0, ow * oh);
    for (var y = 0; y < oh; y++) {
      final sy = math.min(h - 1, y * h ~/ oh);
      for (var x = 0; x < ow; x++) {
        o32[y * ow + x] = s32[sy * w + math.min(w - 1, x * w ~/ ow)];
      }
    }
    return out;
  }
}

/// A local path for a `file://` URI (or a path given as is).
String _pathOf(String uri) => uri.startsWith('file:') ? Uri.parse(uri).toFilePath() : uri;

/// Exposed for the engine.
String pathOfUri(String uri) => _pathOf(uri);
