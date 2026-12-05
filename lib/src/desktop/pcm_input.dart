import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Records the default microphone (16-bit mono, 48 kHz) into a WAV file:
/// waveIn on Windows, ALSA on Linux, an AudioQueue on macOS.
class MicRecorder {
  MicRecorder._(this._device, this._file);

  static const sampleRate = 48000;

  /// Starts recording into [path].
  static MicRecorder start(String path) {
    final device = Platform.isWindows
        ? _WaveIn()
        : Platform.isLinux
        ? _AlsaIn()
        : _QueueIn();
    final file = (File(path)..createSync(recursive: true)).openSync(mode: FileMode.write)..writeFromSync(Uint8List(44));
    final r = MicRecorder._(device, file);
    device.start();
    r._timer = Timer.periodic(const Duration(milliseconds: 20), (_) => r._poll());
    return r;
  }

  final _MicDevice _device;
  final RandomAccessFile _file;
  Timer? _timer;
  int _frames = 0;
  double _level = 0;

  /// Recent peak level, 0..1.
  double get level => _level;

  int get durationUs => _frames * 1000000 ~/ sampleRate;

  void _poll() {
    for (final chunk in _device.read()) {
      _file.writeFromSync(chunk.buffer.asUint8List(chunk.offsetInBytes, chunk.lengthInBytes));
      _frames += chunk.length;
      var peak = 0;
      for (final v in chunk) {
        if (v.abs() > peak) peak = v.abs();
      }
      _level = math.max(_level * 0.8, peak / 32768);
    }
  }

  /// Stops and finishes the WAV; returns its duration.
  int stop() {
    _timer?.cancel();
    _poll();
    _device.stop();
    final data = _frames * 2;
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
      ..setUint16(22, 1, Endian.little)
      ..setUint32(24, sampleRate, Endian.little)
      ..setUint32(28, sampleRate * 2, Endian.little)
      ..setUint16(32, 2, Endian.little)
      ..setUint16(34, 16, Endian.little);
    str(36, 'data');
    b.setUint32(40, data, Endian.little);
    _file
      ..setPositionSync(0)
      ..writeFromSync(b.buffer.asUint8List())
      ..closeSync();
    return durationUs;
  }

  /// Stops without keeping anything.
  void cancel(String path) {
    _timer?.cancel();
    _device.stop();
    _file.closeSync();
    try {
      File(path).deleteSync();
    } on FileSystemException {
      // Already gone.
    }
  }
}

abstract class _MicDevice {
  static const chunk = 2400; // 50 ms
  static const buffers = 8;

  void start();

  /// Chunks captured since the last call.
  List<Int16List> read();
  void stop();
}

/// Windows: winmm waveIn, polled.
class _WaveIn extends _MicDevice {
  _WaveIn() {
    final lib = DynamicLibrary.open('winmm.dll');
    _open = lib
        .lookupFunction<
          Uint32 Function(Pointer<IntPtr>, Uint32, Pointer<Uint8>, IntPtr, IntPtr, Uint32),
          int Function(Pointer<IntPtr>, int, Pointer<Uint8>, int, int, int)
        >('waveInOpen');
    _prepare = lib
        .lookupFunction<Uint32 Function(IntPtr, Pointer<Uint8>, Uint32), int Function(int, Pointer<Uint8>, int)>(
          'waveInPrepareHeader',
        );
    _unprepare = lib
        .lookupFunction<Uint32 Function(IntPtr, Pointer<Uint8>, Uint32), int Function(int, Pointer<Uint8>, int)>(
          'waveInUnprepareHeader',
        );
    _add = lib.lookupFunction<Uint32 Function(IntPtr, Pointer<Uint8>, Uint32), int Function(int, Pointer<Uint8>, int)>(
      'waveInAddBuffer',
    );
    _startFn = lib.lookupFunction<Uint32 Function(IntPtr), int Function(int)>('waveInStart');
    _reset = lib.lookupFunction<Uint32 Function(IntPtr), int Function(int)>('waveInReset');
    _close = lib.lookupFunction<Uint32 Function(IntPtr), int Function(int)>('waveInClose');
  }

  late final int Function(Pointer<IntPtr>, int, Pointer<Uint8>, int, int, int) _open;
  late final int Function(int, Pointer<Uint8>, int) _prepare;
  late final int Function(int, Pointer<Uint8>, int) _unprepare;
  late final int Function(int, Pointer<Uint8>, int) _add;
  late final int Function(int) _startFn;
  late final int Function(int) _reset;
  late final int Function(int) _close;
  int _hwi = 0;
  final List<Pointer<Uint8>> _headers = [];
  final List<Pointer<Int16>> _data = [];
  int _next = 0;

  @override
  void start() {
    final format = calloc<Uint8>(18);
    final b = ByteData(18)
      ..setUint16(0, 1, Endian.little)
      ..setUint16(2, 1, Endian.little)
      ..setUint32(4, MicRecorder.sampleRate, Endian.little)
      ..setUint32(8, MicRecorder.sampleRate * 2, Endian.little)
      ..setUint16(12, 2, Endian.little)
      ..setUint16(14, 16, Endian.little);
    format.asTypedList(18).setAll(0, b.buffer.asUint8List());
    final handle = calloc<IntPtr>();
    final r = _open(handle, 0xFFFFFFFF, format, 0, 0, 0);
    calloc.free(format);
    if (r != 0) {
      calloc.free(handle);
      throw StateError('No microphone (waveInOpen $r)');
    }
    _hwi = handle.value;
    calloc.free(handle);
    for (var i = 0; i < _MicDevice.buffers; i++) {
      final h = calloc<Uint8>(48);
      final d = calloc<Int16>(_MicDevice.chunk);
      h.cast<Pointer<Int16>>().value = d;
      (h + 8).cast<Uint32>().value = _MicDevice.chunk * 2;
      _prepare(_hwi, h, 48);
      _add(_hwi, h, 48);
      _headers.add(h);
      _data.add(d);
    }
    _startFn(_hwi);
  }

  @override
  List<Int16List> read() {
    final out = <Int16List>[];
    // Buffers complete in order; take every finished one.
    for (var n = 0; n < _headers.length; n++) {
      final h = _headers[_next];
      if ((h + 24).cast<Uint32>().value & 1 == 0) break; // WHDR_DONE
      final bytes = (h + 12).cast<Uint32>().value;
      out.add(Int16List.fromList(_data[_next].asTypedList(bytes ~/ 2)));
      _unprepare(_hwi, h, 48);
      (h + 24).cast<Uint32>().value = 0;
      _prepare(_hwi, h, 48);
      _add(_hwi, h, 48);
      _next = (_next + 1) % _headers.length;
    }
    return out;
  }

  @override
  void stop() {
    if (_hwi == 0) return;
    _reset(_hwi);
    for (final h in _headers) {
      _unprepare(_hwi, h, 48);
    }
    _close(_hwi);
    for (final p in [..._headers, ..._data]) {
      calloc.free(p);
    }
    _headers.clear();
    _data.clear();
    _hwi = 0;
  }
}

/// Linux: ALSA capture in non-blocking mode.
class _AlsaIn extends _MicDevice {
  _AlsaIn() {
    final lib = DynamicLibrary.open('libasound.so.2');
    _openFn = lib
        .lookupFunction<
          Int32 Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Int32, Int32),
          int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, int, int)
        >('snd_pcm_open');
    _setParams = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Int32, Int32, Uint32, Uint32, Int32, Uint32),
          int Function(Pointer<Void>, int, int, int, int, int, int)
        >('snd_pcm_set_params');
    _readi = lib
        .lookupFunction<
          IntPtr Function(Pointer<Void>, Pointer<Int16>, UintPtr),
          int Function(Pointer<Void>, Pointer<Int16>, int)
        >('snd_pcm_readi');
    _prepareFn = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('snd_pcm_prepare');
    _startFn = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('snd_pcm_start');
    _closeFn = lib.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('snd_pcm_close');
  }

  late final int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, int, int) _openFn;
  late final int Function(Pointer<Void>, int, int, int, int, int, int) _setParams;
  late final int Function(Pointer<Void>, Pointer<Int16>, int) _readi;
  late final int Function(Pointer<Void>) _prepareFn;
  late final int Function(Pointer<Void>) _startFn;
  late final int Function(Pointer<Void>) _closeFn;
  Pointer<Void> _pcm = nullptr;
  final Pointer<Int16> _buffer = calloc<Int16>(_MicDevice.chunk);

  @override
  void start() {
    final p = calloc<Pointer<Void>>();
    final name = 'default'.toNativeUtf8();
    // SND_PCM_STREAM_CAPTURE, SND_PCM_NONBLOCK.
    final r = _openFn(p, name, 1, 1);
    calloc.free(name);
    if (r < 0) {
      calloc.free(p);
      throw StateError('No microphone (snd_pcm_open $r)');
    }
    _pcm = p.value;
    calloc.free(p);
    if (_setParams(_pcm, 2, 3, 1, MicRecorder.sampleRate, 1, 100000) < 0) throw StateError('Microphone format refused');
    _prepareFn(_pcm);
    _startFn(_pcm);
  }

  @override
  List<Int16List> read() {
    final out = <Int16List>[];
    while (true) {
      final n = _readi(_pcm, _buffer, _MicDevice.chunk);
      if (n <= 0) {
        if (n < 0 && n != -11) _prepareFn(_pcm); // not -EAGAIN: recover
        break;
      }
      out.add(Int16List.fromList(_buffer.asTypedList(n)));
    }
    return out;
  }

  @override
  void stop() {
    if (_pcm != nullptr) _closeFn(_pcm);
    _pcm = nullptr;
    calloc.free(_buffer);
  }
}

/// macOS: an input AudioQueue; filled buffers arrive through a listener.
class _QueueIn extends _MicDevice {
  _QueueIn() {
    final lib = DynamicLibrary.open('/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox');
    _newInput = lib
        .lookupFunction<
          Int32 Function(
            Pointer<Uint8>,
            Pointer<NativeFunction<_InCallback>>,
            Pointer<Void>,
            Pointer<Void>,
            Pointer<Void>,
            Uint32,
            Pointer<Pointer<Void>>,
          ),
          int Function(
            Pointer<Uint8>,
            Pointer<NativeFunction<_InCallback>>,
            Pointer<Void>,
            Pointer<Void>,
            Pointer<Void>,
            int,
            Pointer<Pointer<Void>>,
          )
        >('AudioQueueNewInput');
    _allocate = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Uint32, Pointer<Pointer<Uint8>>),
          int Function(Pointer<Void>, int, Pointer<Pointer<Uint8>>)
        >('AudioQueueAllocateBuffer');
    _enqueue = lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Uint8>, Uint32, Pointer<Void>),
          int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Void>)
        >('AudioQueueEnqueueBuffer');
    _startFn = lib
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'AudioQueueStart',
        );
    _stopFn = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint8), int Function(Pointer<Void>, int)>(
      'AudioQueueStop',
    );
    _disposeFn = lib.lookupFunction<Int32 Function(Pointer<Void>, Uint8), int Function(Pointer<Void>, int)>(
      'AudioQueueDispose',
    );
  }

  late final int Function(
    Pointer<Uint8>,
    Pointer<NativeFunction<_InCallback>>,
    Pointer<Void>,
    Pointer<Void>,
    Pointer<Void>,
    int,
    Pointer<Pointer<Void>>,
  )
  _newInput;
  late final int Function(Pointer<Void>, int, Pointer<Pointer<Uint8>>) _allocate;
  late final int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Void>) _enqueue;
  late final int Function(Pointer<Void>, Pointer<Void>) _startFn;
  late final int Function(Pointer<Void>, int) _stopFn;
  late final int Function(Pointer<Void>, int) _disposeFn;
  NativeCallable<_InCallback>? _callback;
  Pointer<Void> _queue = nullptr;
  final List<Int16List> _captured = [];

  void _onInput(
    Pointer<Void> user,
    Pointer<Void> queue,
    Pointer<Uint8> buffer,
    Pointer<Void> time,
    int packets,
    Pointer<Void> desc,
  ) {
    final bytes = (buffer + 16).cast<Uint32>().value;
    _captured.add(Int16List.fromList((buffer + 8).cast<Pointer<Int16>>().value.asTypedList(bytes ~/ 2)));
    if (_queue != nullptr) _enqueue(_queue, buffer, 0, nullptr);
  }

  @override
  void start() {
    _callback = NativeCallable<_InCallback>.listener(_onInput);
    final format = calloc<Uint8>(40);
    final b = ByteData(40)
      ..setFloat64(0, MicRecorder.sampleRate.toDouble(), Endian.host)
      ..setUint32(8, 0x6C70636D, Endian.host)
      ..setUint32(12, 0xC, Endian.host)
      ..setUint32(16, 2, Endian.host)
      ..setUint32(20, 1, Endian.host)
      ..setUint32(24, 2, Endian.host)
      ..setUint32(28, 1, Endian.host)
      ..setUint32(32, 16, Endian.host);
    format.asTypedList(40).setAll(0, b.buffer.asUint8List());
    final q = calloc<Pointer<Void>>();
    final r = _newInput(format, _callback!.nativeFunction, nullptr, nullptr, nullptr, 0, q);
    calloc.free(format);
    if (r != 0) throw StateError('No microphone (AudioQueueNewInput $r)');
    _queue = q.value;
    calloc.free(q);
    for (var i = 0; i < _MicDevice.buffers; i++) {
      final p = calloc<Pointer<Uint8>>();
      _allocate(_queue, _MicDevice.chunk * 2, p);
      _enqueue(_queue, p.value, 0, nullptr);
      calloc.free(p);
    }
    _startFn(_queue, nullptr);
  }

  @override
  List<Int16List> read() {
    final out = List<Int16List>.of(_captured);
    _captured.clear();
    return out;
  }

  @override
  void stop() {
    final q = _queue;
    _queue = nullptr;
    if (q != nullptr) {
      _stopFn(q, 1);
      _disposeFn(q, 1);
    }
    _callback?.close();
  }
}

typedef _InCallback = Void Function(Pointer<Void>, Pointer<Void>, Pointer<Uint8>, Pointer<Void>, Uint32, Pointer<Void>);
