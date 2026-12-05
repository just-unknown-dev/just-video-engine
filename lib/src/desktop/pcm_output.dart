import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:just_video_core/just_video_core.dart';

import '../compositor/audio_mix.dart';
import '../compositor/flutter_preview.dart';
import 'media_reader.dart';
import 'media_worker.dart' show pathOfUri;

/// Preview sound on desktop: an isolate mixes the plan and streams 16-bit
/// stereo at 48 kHz to the system's audio device (waveOut on Windows, ALSA on
/// Linux, AudioQueue on macOS). Its played-sample count is the preview clock.
class DesktopPreviewAudio implements PreviewAudio {
  DesktopPreviewAudio._();

  /// Null when this platform's audio device cannot be used.
  static DesktopPreviewAudio? create(Object _) {
    if (!(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) return null;
    return DesktopPreviewAudio._();
  }

  Isolate? _isolate;
  SendPort? _send;
  ReceivePort? _receive;
  Completer<void>? _started;

  /// Last position report: (timeline µs, when it was received).
  int? _reportedUs;
  final Stopwatch _sinceReport = Stopwatch();
  bool _playing = false;
  bool _failed = false;

  Future<SendPort> _port() async {
    if (_send != null) return _send!;
    final receive = _receive = ReceivePort();
    final ready = Completer<SendPort>();
    receive.listen((message) {
      switch (message) {
        case final SendPort port:
          ready.complete(port);
        case ('started', final int us):
          _reportedUs = us;
          _sinceReport
            ..reset()
            ..start();
          _started?.complete();
          _started = null;
        case ('pos', final int us):
          if (_playing) {
            _reportedUs = us;
            _sinceReport
              ..reset()
              ..start();
          }
        case ('error', final String e):
          _failed = true;
          _started?.completeError(StateError(e));
          _started = null;
      }
    });
    _isolate = await Isolate.spawn(_audioMain, receive.sendPort, debugName: 'jve-audio');
    return _send = await ready.future;
  }

  @override
  Future<void> start(RenderPlan plan, int positionUs) async {
    if (_failed) throw StateError('No audio device');
    final port = await _port();
    _playing = true;
    _reportedUs = null;
    final started = _started = Completer<void>();
    port.send(('start', plan, positionUs));
    await started.future.timeout(const Duration(seconds: 3), onTimeout: () {});
  }

  @override
  int? get positionUs {
    final r = _reportedUs;
    if (!_playing || r == null) return null;
    // Between reports the device plays in real time.
    return r + math.min(_sinceReport.elapsedMicroseconds, 250000);
  }

  @override
  Future<void> stop() async {
    _playing = false;
    _reportedUs = null;
    _send?.send(('stop',));
  }

  @override
  void dispose() {
    _send?.send(('close',));
    _receive?.close();
    // The isolate ends itself once its port closes; kill it if it does not.
    final isolate = _isolate;
    _isolate = null;
    Future<void>.delayed(const Duration(seconds: 2), () => isolate?.kill());
  }
}

// -----------------------------------------------------------------------------
// The audio isolate
// -----------------------------------------------------------------------------

void _audioMain(SendPort reply) {
  final port = ReceivePort();
  reply.send(port.sendPort);
  _PcmDevice? device;
  try {
    device = Platform.isWindows
        ? _WaveOut()
        : Platform.isLinux
        ? _Alsa()
        : _AudioQueue();
  } on Object catch (e) {
    reply.send(('error', 'Audio device: $e'));
  }
  final readers = <String, MediaReader>{};
  RenderPlan? plan;
  List<RenderSegment> segments = const [];
  var mixer = AudioMixer();
  var nextSample = 0;
  var startSample = 0;
  var playing = false;
  Timer? pump;
  var ticks = 0;

  Float32List read(RenderSegment s, int start, int count) {
    final uri = s.uri;
    if (uri == null) return Float32List(count * 2);
    try {
      final r = readers['${s.clipId}|$uri'] ??= MediaReader.open(pathOfUri(uri), video: false, audio: true);
      return r.readSamples(start, count);
    } on Object {
      return Float32List(count * 2);
    }
  }

  void fill() {
    final d = device;
    final p = plan;
    if (d == null || p == null || !playing) return;
    final end = (p.durationUs * AudioMixer.sampleRate / 1000000).round();
    while (d.canWrite && nextSample < end) {
      final n = math.min(_PcmDevice.chunk, end - nextSample);
      final mix = mixer.mix(p, nextSample, n, read, segments: segments);
      final pcm = Int16List(mix.length);
      for (var i = 0; i < mix.length; i++) {
        pcm[i] = (mix[i] * 32767).round().clamp(-32768, 32767);
      }
      d.write(pcm);
      nextSample += n;
    }
    if (++ticks % 5 == 0) {
      final played = startSample + d.playedFrames;
      reply.send(('pos', (played * 1000000 / AudioMixer.sampleRate).round()));
    }
  }

  port.listen((message) {
    switch (message) {
      case ('start', final RenderPlan p, final int us):
        device?.reset();
        plan = p;
        segments = AudioMixer.audibleSegments(p);
        mixer = AudioMixer();
        startSample = nextSample = (us * AudioMixer.sampleRate / 1000000).round();
        playing = true;
        fill();
        device?.play();
        reply.send(('started', us));
        pump ??= Timer.periodic(const Duration(milliseconds: 10), (_) => fill());
      case ('stop',):
        playing = false;
        device?.reset();
      case ('close',):
        pump?.cancel();
        device?.close();
        for (final r in readers.values) {
          r.close();
        }
        port.close();
    }
  });
}

/// A PCM sink: 16-bit interleaved stereo at 48 kHz, queued in [chunk]s.
abstract class _PcmDevice {
  static const chunk = 2048;
  static const buffers = 6;

  /// Whether another chunk can be queued now.
  bool get canWrite;
  void write(Int16List samples);
  void play();

  /// Frames played since the last [reset].
  int get playedFrames;
  void reset();
  void close();
}

/// Windows: winmm waveOut, polled (no callbacks).
class _WaveOut extends _PcmDevice {
  _WaveOut() {
    final lib = DynamicLibrary.open('winmm.dll');
    _open = lib
        .lookupFunction<
          Uint32 Function(Pointer<IntPtr>, Uint32, Pointer<Uint8>, IntPtr, IntPtr, Uint32),
          int Function(Pointer<IntPtr>, int, Pointer<Uint8>, int, int, int)
        >('waveOutOpen');
    _prepare = lib
        .lookupFunction<Uint32 Function(IntPtr, Pointer<Uint8>, Uint32), int Function(int, Pointer<Uint8>, int)>(
          'waveOutPrepareHeader',
        );
    _unprepare = lib
        .lookupFunction<Uint32 Function(IntPtr, Pointer<Uint8>, Uint32), int Function(int, Pointer<Uint8>, int)>(
          'waveOutUnprepareHeader',
        );
    _writeFn = lib
        .lookupFunction<Uint32 Function(IntPtr, Pointer<Uint8>, Uint32), int Function(int, Pointer<Uint8>, int)>(
          'waveOutWrite',
        );
    _resetFn = lib.lookupFunction<Uint32 Function(IntPtr), int Function(int)>('waveOutReset');
    _closeFn = lib.lookupFunction<Uint32 Function(IntPtr), int Function(int)>('waveOutClose');
    _position = lib
        .lookupFunction<Uint32 Function(IntPtr, Pointer<Uint8>, Uint32), int Function(int, Pointer<Uint8>, int)>(
          'waveOutGetPosition',
        );
    _pauseFn = lib.lookupFunction<Uint32 Function(IntPtr), int Function(int)>('waveOutPause');
    _restartFn = lib.lookupFunction<Uint32 Function(IntPtr), int Function(int)>('waveOutRestart');

    final format = calloc<Uint8>(18);
    // WAVEFORMATEX, packed.
    final bytes = ByteData(18)
      ..setUint16(0, 1, Endian.little)
      ..setUint16(2, 2, Endian.little)
      ..setUint32(4, AudioMixer.sampleRate, Endian.little)
      ..setUint32(8, AudioMixer.sampleRate * 4, Endian.little)
      ..setUint16(12, 4, Endian.little)
      ..setUint16(14, 16, Endian.little)
      ..setUint16(16, 0, Endian.little);
    format.asTypedList(18).setAll(0, bytes.buffer.asUint8List());
    final handle = calloc<IntPtr>();
    final r = _open(handle, 0xFFFFFFFF, format, 0, 0, 0);
    calloc.free(format);
    if (r != 0) {
      calloc.free(handle);
      throw StateError('waveOutOpen failed ($r)');
    }
    _hwo = handle.value;
    calloc.free(handle);
    _pauseFn(_hwo);
    for (var i = 0; i < _PcmDevice.buffers; i++) {
      final header = calloc<Uint8>(48);
      final data = calloc<Int16>(_PcmDevice.chunk * 2);
      (header.cast<Pointer<Int16>>()).value = data;
      _headers.add(header);
      _data.add(data);
    }
  }

  late final int Function(Pointer<IntPtr>, int, Pointer<Uint8>, int, int, int) _open;
  late final int Function(int, Pointer<Uint8>, int) _prepare;
  late final int Function(int, Pointer<Uint8>, int) _unprepare;
  late final int Function(int, Pointer<Uint8>, int) _writeFn;
  late final int Function(int) _resetFn;
  late final int Function(int) _closeFn;
  late final int Function(int, Pointer<Uint8>, int) _position;
  late final int Function(int) _pauseFn;
  late final int Function(int) _restartFn;
  late final int _hwo;
  final List<Pointer<Uint8>> _headers = [];
  final List<Pointer<Int16>> _data = [];
  final List<bool> _queued = List.filled(_PcmDevice.buffers, false);

  static const _done = 1;

  int _flags(Pointer<Uint8> h) => (h + 24).cast<Uint32>().value;

  int? _free() {
    for (var i = 0; i < _headers.length; i++) {
      if (!_queued[i]) return i;
      if (_flags(_headers[i]) & _done != 0) {
        _unprepare(_hwo, _headers[i], 48);
        _queued[i] = false;
        return i;
      }
    }
    return null;
  }

  @override
  bool get canWrite => _free() != null;

  @override
  void write(Int16List samples) {
    final i = _free();
    if (i == null) return;
    _data[i].asTypedList(samples.length).setAll(0, samples);
    final h = _headers[i];
    (h + 8).cast<Uint32>().value = samples.length * 2;
    (h + 24).cast<Uint32>().value = 0;
    _prepare(_hwo, h, 48);
    _writeFn(_hwo, h, 48);
    _queued[i] = true;
  }

  @override
  void play() => _restartFn(_hwo);

  @override
  int get playedFrames {
    final t = calloc<Uint8>(12);
    try {
      t.cast<Uint32>().value = 2; // TIME_SAMPLES
      _position(_hwo, t, 12);
      return (t + 4).cast<Uint32>().value;
    } finally {
      calloc.free(t);
    }
  }

  @override
  void reset() {
    _resetFn(_hwo);
    for (var i = 0; i < _headers.length; i++) {
      if (_queued[i]) _unprepare(_hwo, _headers[i], 48);
      _queued[i] = false;
    }
    _pauseFn(_hwo);
  }

  @override
  void close() {
    reset();
    _closeFn(_hwo);
    for (final p in [..._headers, ..._data]) {
      calloc.free(p);
    }
  }
}

/// Linux: ALSA, written only as far as it has room (never blocks).
class _Alsa extends _PcmDevice {
  _Alsa() {
    final lib = DynamicLibrary.open('libasound.so.2');
    final open = lib
        .lookupFunction<
          Int32 Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Int32, Int32),
          int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, int, int)
        >('snd_pcm_open');
    final setParams = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Int32, Int32, Uint32, Uint32, Int32, Uint32),
          int Function(Pointer<Void>, int, int, int, int, int, int)
        >('snd_pcm_set_params');
    _writei = lib
        .lookupFunction<
          IntPtr Function(Pointer<Void>, Pointer<Int16>, UintPtr),
          int Function(Pointer<Void>, Pointer<Int16>, int)
        >('snd_pcm_writei');
    _avail = lib.lookupFunction<IntPtr Function(Pointer<Void>), int Function(Pointer<Void>)>('snd_pcm_avail');
    _delay = lib
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<IntPtr>), int Function(Pointer<Void>, Pointer<IntPtr>)>(
          'snd_pcm_delay',
        );
    _drop = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('snd_pcm_drop');
    _prepare = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('snd_pcm_prepare');
    _close = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('snd_pcm_close');
    final p = calloc<Pointer<Void>>();
    final name = 'default'.toNativeUtf8();
    final r = open(p, name, 0, 0);
    calloc.free(name);
    if (r < 0) {
      calloc.free(p);
      throw StateError('snd_pcm_open failed ($r)');
    }
    _pcm = p.value;
    calloc.free(p);
    // S16_LE, interleaved read/write, 2 channels, 48 kHz, resample, 100 ms.
    if (setParams(_pcm, 2, 3, 2, AudioMixer.sampleRate, 1, 100000) < 0) throw StateError('snd_pcm_set_params failed');
  }

  late final Pointer<Void> _pcm;
  late final int Function(Pointer<Void>, Pointer<Int16>, int) _writei;
  late final int Function(Pointer<Void>) _avail;
  late final int Function(Pointer<Void>, Pointer<IntPtr>) _delay;
  late final int Function(Pointer<Void>) _drop;
  late final int Function(Pointer<Void>) _prepare;
  late final int Function(Pointer<Void>) _close;
  final Pointer<Int16> _buffer = calloc<Int16>(_PcmDevice.chunk * 2);
  int _written = 0;

  @override
  bool get canWrite {
    final a = _avail(_pcm);
    if (a < 0) _prepare(_pcm);
    return a >= _PcmDevice.chunk;
  }

  @override
  void write(Int16List samples) {
    _buffer.asTypedList(samples.length).setAll(0, samples);
    final n = _writei(_pcm, _buffer, samples.length ~/ 2);
    if (n > 0) _written += n;
    if (n < 0) _prepare(_pcm);
  }

  @override
  void play() {}

  @override
  int get playedFrames {
    final d = calloc<IntPtr>();
    try {
      return _delay(_pcm, d) < 0 ? _written : math.max(0, _written - d.value);
    } finally {
      calloc.free(d);
    }
  }

  @override
  void reset() {
    _drop(_pcm);
    _prepare(_pcm);
    _written = 0;
  }

  @override
  void close() {
    _close(_pcm);
    calloc.free(_buffer);
  }
}

/// macOS: an AudioQueue whose finished buffers come back through a listener
/// callback and are refilled from [_pending].
class _AudioQueue extends _PcmDevice {
  _AudioQueue() {
    final lib = DynamicLibrary.open('/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox');
    final newOutput = lib
        .lookupFunction<
          Int32 Function(
            Pointer<Uint8>,
            Pointer<NativeFunction<_AqCallback>>,
            Pointer<Void>,
            Pointer<Void>,
            Pointer<Void>,
            Uint32,
            Pointer<Pointer<Void>>,
          ),
          int Function(
            Pointer<Uint8>,
            Pointer<NativeFunction<_AqCallback>>,
            Pointer<Void>,
            Pointer<Void>,
            Pointer<Void>,
            int,
            Pointer<Pointer<Void>>,
          )
        >('AudioQueueNewOutput');
    final allocate = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Uint32, Pointer<Pointer<Uint8>>),
          int Function(Pointer<Void>, int, Pointer<Pointer<Uint8>>)
        >('AudioQueueAllocateBuffer');
    _enqueue = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Pointer<Void>),
          int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Void>)
        >('AudioQueueEnqueueBuffer');
    _start = lib
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'AudioQueueStart',
        );
    _stop = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint8), int Function(Pointer<Void>, int)>(
      'AudioQueueStop',
    );
    _dispose = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint8), int Function(Pointer<Void>, int)>(
      'AudioQueueDispose',
    );
    _time = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>),
          int Function(Pointer<Void>, Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>)
        >('AudioQueueGetCurrentTime');

    _callback = NativeCallable<_AqCallback>.listener(_onBufferDone);
    final format = calloc<Uint8>(40);
    final bytes = ByteData(40)
      ..setFloat64(0, AudioMixer.sampleRate.toDouble(), Endian.host)
      ..setUint32(8, 0x6C70636D, Endian.host) // 'lpcm'
      ..setUint32(12, 0xC, Endian.host) // signed integer | packed
      ..setUint32(16, 4, Endian.host)
      ..setUint32(20, 1, Endian.host)
      ..setUint32(24, 4, Endian.host)
      ..setUint32(28, 2, Endian.host)
      ..setUint32(32, 16, Endian.host);
    format.asTypedList(40).setAll(0, bytes.buffer.asUint8List());
    final q = calloc<Pointer<Void>>();
    final r = newOutput(format, _callback.nativeFunction, nullptr, nullptr, nullptr, 0, q);
    calloc.free(format);
    if (r != 0) throw StateError('AudioQueueNewOutput failed ($r)');
    _queue = q.value;
    calloc.free(q);
    for (var i = 0; i < _PcmDevice.buffers; i++) {
      final b = calloc<Pointer<Uint8>>();
      allocate(_queue, _PcmDevice.chunk * 4, b);
      _free.add(b.value);
      calloc.free(b);
    }
  }

  late final Pointer<Void> _queue;
  late final NativeCallable<_AqCallback> _callback;
  late final int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Void>) _enqueue;
  late final int Function(Pointer<Void>, Pointer<Void>) _start;
  late final int Function(Pointer<Void>, int) _stop;
  late final int Function(Pointer<Void>, int) _dispose;
  late final int Function(Pointer<Void>, Pointer<Void>, Pointer<Uint8>, Pointer<Uint8>) _time;
  final List<Pointer<Uint8>> _free = [];
  bool _running = false;
  double _baseSampleTime = 0;

  void _onBufferDone(Pointer<Void> user, Pointer<Void> queue, Pointer<Uint8> buffer) => _free.add(buffer);

  @override
  bool get canWrite => _free.isNotEmpty;

  @override
  void write(Int16List samples) {
    if (_free.isEmpty) return;
    final b = _free.removeAt(0);
    // AudioQueueBuffer: capacity (u32), data (ptr at 8), byte size (u32 at 16).
    (b + 8).cast<Pointer<Int16>>().value.asTypedList(samples.length).setAll(0, samples);
    (b + 16).cast<Uint32>().value = samples.length * 2;
    _enqueue(_queue, b, 0, nullptr);
  }

  @override
  void play() {
    if (_running) return;
    _start(_queue, nullptr);
    _running = true;
  }

  double get _sampleTime {
    final ts = calloc<Uint8>(64);
    try {
      return _time(_queue, nullptr, ts, nullptr) == 0 ? ts.cast<Double>().value : 0;
    } finally {
      calloc.free(ts);
    }
  }

  @override
  int get playedFrames => math.max(0, (_sampleTime - _baseSampleTime).round());

  @override
  void reset() {
    _stop(_queue, 1);
    _running = false;
    _baseSampleTime = 0;
  }

  @override
  void close() {
    _dispose(_queue, 1);
    _callback.close();
  }
}

typedef _AqCallback = Void Function(Pointer<Void>, Pointer<Void>, Pointer<Uint8>);
