import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'ffmpeg.dart';

/// What a media file holds.
class MediaInfo {
  const MediaInfo({
    required this.durationUs,
    required this.hasVideo,
    required this.hasAudio,
    this.width = 0,
    this.height = 0,
    this.rotation = 0,
    this.frameRate = 0,
    this.colorTransfer,
    this.isStill = false,
  });

  final int durationUs;
  final bool hasVideo;
  final bool hasAudio;

  /// Coded size; [rotation] (clockwise degrees) turns it upright.
  final int width;
  final int height;
  final int rotation;
  final double frameRate;

  /// `hlg` or `pq` for HDR video.
  final String? colorTransfer;

  /// A single picture (PNG, JPEG…) rather than a video.
  final bool isStill;
}

/// A decoded picture: RGBA rows, top first, in coded orientation.
class RgbaFrame {
  const RgbaFrame(this.pixels, this.width, this.height, this.ptsUs);

  final Uint8List pixels;
  final int width;
  final int height;
  final int ptsUs;
}

/// Demuxes and decodes one file with FFmpeg. Not thread-safe: one reader per
/// isolate and file.
class MediaReader {
  MediaReader._(this._ff, this.path, this._fmt);

  /// Opens [path]; [video] / [audio] choose the decoders to set up.
  static MediaReader open(String path, {bool video = true, bool audio = false}) {
    final ff = FFmpeg.instance;
    final ctxOut = calloc<Pointer<Void>>();
    final url = path.toNativeUtf8();
    try {
      ff.check(ff.avformatOpenInput(ctxOut, url, nullptr, nullptr), 'Cannot open $path');
      final reader = MediaReader._(ff, path, ctxOut.value);
      try {
        ff.check(ff.avformatFindStreamInfo(reader._fmt, nullptr), 'Cannot read $path');
        reader._setUp(video: video, audio: audio);
      } catch (_) {
        reader.close();
        rethrow;
      }
      return reader;
    } finally {
      calloc
        ..free(ctxOut)
        ..free(url);
    }
  }

  final FFmpeg _ff;
  final String path;
  Pointer<Void> _fmt;
  FFLayout get _l => _ff.layout;

  int _videoIndex = -1;
  int _audioIndex = -1;
  Pointer<Void> _videoCtx = nullptr;
  Pointer<Void> _audioCtx = nullptr;
  Pointer<Void> _videoStream = nullptr;
  final Pointer<Void> _packet = FFmpeg.instance.avPacketAlloc();

  /// Decoder output; swapped with [_held] when a frame becomes the shown one.
  Pointer<Void> _decoded = FFmpeg.instance.avFrameAlloc();
  Pointer<Void> _held = FFmpeg.instance.avFrameAlloc();
  final Pointer<Void> _audioFrame = FFmpeg.instance.avFrameAlloc();
  late MediaInfo info;

  int _videoTbNum = 1;
  int _videoTbDen = 1;
  int _audioTbNum = 1;
  int _audioTbDen = 1;

  void _setUp({required bool video, required bool audio}) {
    final decoder = calloc<Pointer<Void>>();
    try {
      _videoIndex = _ff.avFindBestStream(_fmt, FF.mediaVideo, -1, -1, decoder, 0);
      if (_videoIndex >= 0) {
        _videoStream = _stream(_videoIndex);
        final (num, den) = _videoStream.rational(_l.streamTimeBase);
        _videoTbNum = num;
        _videoTbDen = den;
        if (video) _videoCtx = _openDecoder(decoder.value, _videoStream);
      }
      _audioIndex = _ff.avFindBestStream(_fmt, FF.mediaAudio, -1, _videoIndex, decoder, 0);
      if (_audioIndex >= 0) {
        final stream = _stream(_audioIndex);
        final (num, den) = stream.rational(_l.streamTimeBase);
        _audioTbNum = num;
        _audioTbDen = den;
        if (audio) _audioCtx = _openDecoder(decoder.value, stream);
      }
    } finally {
      calloc.free(decoder);
    }
    info = _readInfo();
  }

  Pointer<Void> _stream(int index) => _fmt.ptr(_l.formatStreams).cast<Pointer<Void>>()[index];

  Pointer<Void> _openDecoder(Pointer<Void> codec, Pointer<Void> stream) {
    if (codec == nullptr) throw FFmpegException('No decoder for a stream of $path');
    final ctx = _ff.avcodecAllocContext3(codec);
    final p = calloc<Pointer<Void>>()..value = ctx;
    try {
      _ff.check(_ff.avcodecParametersToContext(ctx, stream.ptr(_l.streamCodecpar)), 'Decoder parameters');
      final (num, den) = stream.rational(_l.streamTimeBase);
      ctx.setRational(_l.ctxTimeBase, num, den);
      _ff.setOptInt(ctx, 'threads', 0);
      _ff.check(_ff.avcodecOpen2(ctx, codec, nullptr), 'Cannot open decoder');
      return ctx;
    } catch (_) {
      _ff.avcodecFreeContext(p);
      rethrow;
    } finally {
      calloc.free(p);
    }
  }

  MediaInfo _readInfo() {
    var duration = _fmt.i64(_l.formatDuration);
    if (duration == FF.noPts || duration < 0) duration = 0;
    var width = 0;
    var height = 0;
    var rotation = 0;
    var fps = 0.0;
    String? transfer;
    var still = false;
    if (_videoIndex >= 0) {
      if (_videoCtx != nullptr) {
        width = _videoCtx.i32(_l.ctxWidth);
        height = _videoCtx.i32(_l.ctxWidth + 4);
        transfer = switch (_ff.optInt(_videoCtx, 'color_trc')) {
          16 => 'pq',
          18 => 'hlg',
          _ => null,
        };
      }
      final (fn, fd) = _videoStream.rational(_l.streamAvgFrameRate);
      if (fn > 0 && fd > 0) fps = fn / fd;
      final demuxer = _fmt.ptr(8).cast<Pointer<Utf8>>().value.toDartString();
      still = demuxer.startsWith('image2') || demuxer.endsWith('_pipe');
      if (_videoCtx != nullptr && !still) rotation = _probeRotation();
      if (duration == 0 && !still) {
        final d = _videoStream.i64(_l.streamDuration);
        if (d != FF.noPts && d > 0) duration = _toUs(d, _videoTbNum, _videoTbDen);
      }
    }
    return MediaInfo(
      durationUs: still ? 0 : duration,
      hasVideo: _videoIndex >= 0,
      hasAudio: _audioIndex >= 0,
      width: width,
      height: height,
      rotation: rotation,
      frameRate: still ? 0 : fps,
      colorTransfer: transfer,
      isStill: still,
    );
  }

  /// Display rotation from the first frame's display matrix (clockwise).
  int _probeRotation() {
    if (_decodeVideoFrame() == null) return 0;
    final side = _ff.avFrameGetSideData(_decoded, FF.frameDisplayMatrix);
    var rotation = 0;
    if (side != nullptr) {
      final angle = _ff.avDisplayRotationGet(side.ptr(FFLayout.sideDataData).cast<Int32>());
      if (!angle.isNaN) rotation = ((-angle).round() % 360 + 360) % 360;
    }
    _seekVideo(0);
    return rotation;
  }

  int _toUs(int pts, int num, int den) => pts * 1000000 * num ~/ den;
  int _fromUs(int us, int num, int den) => us * den ~/ (1000000 * num);

  /// Sends the next packet of [stream] to [ctx] (or starts draining at the end).
  void _feed(Pointer<Void> ctx, int stream) {
    while (true) {
      if (_ff.avReadFrame(_fmt, _packet) < 0) {
        _ff.avcodecSendPacket(ctx, nullptr);
        return;
      }
      final mine = _packet.i32(FFLayout.packetStreamIndex) == stream;
      if (mine) _ff.avcodecSendPacket(ctx, _packet);
      _ff.avPacketUnref(_packet);
      if (mine) return;
    }
  }

  // ---------------------------------------------------------------------------
  // Video
  // ---------------------------------------------------------------------------

  int _shownPtsUs = -1;
  int _nextPtsUs = -1;
  bool _holdingNext = false;
  bool _videoEnded = false;
  Pointer<Void> _sws = nullptr;
  (int, int, int, int, int)? _swsKey;
  Pointer<Uint8> _rgba = nullptr;
  int _rgbaSize = 0;
  (int, int, int)? _lastKey;
  RgbaFrame? _lastFrame;

  void _seekVideo(int timeUs) {
    _ff.avSeekFrame(_fmt, _videoIndex, _fromUs(math.max(0, timeUs), _videoTbNum, _videoTbDen), FF.seekBackward);
    _ff.avcodecFlushBuffers(_videoCtx);
    _shownPtsUs = -1;
    _nextPtsUs = -1;
    _holdingNext = false;
    _videoEnded = false;
  }

  /// Decodes the next video frame into [_decoded]; its pts in µs, or null at
  /// the end.
  int? _decodeVideoFrame() {
    while (true) {
      final r = _ff.avcodecReceiveFrame(_videoCtx, _decoded);
      if (r == 0) {
        var pts = _decoded.i64(FFLayout.framePts);
        if (pts == FF.noPts) pts = _decoded.i64(FFLayout.framePts + 8); // pkt_dts
        return pts == FF.noPts ? 0 : _toUs(pts, _videoTbNum, _videoTbDen);
      }
      if (r == FF.averrorEof) return null;
      if (r != _ff.eagain) _ff.check(r, 'Video decode');
      _feed(_videoCtx, _videoIndex);
    }
  }

  /// The frame shown at [timeUs] (the last one starting at or before it),
  /// scaled to fit [maxWidth]×[maxHeight] in coded orientation. Null if the
  /// file has no video or nothing could be decoded.
  RgbaFrame? frameAt(int timeUs, {int maxWidth = 1 << 20, int maxHeight = 1 << 20}) {
    if (_videoCtx == nullptr) return null;
    final jumpedBack = _shownPtsUs >= 0 && timeUs < _shownPtsUs;
    final jumpedFar = _shownPtsUs >= 0 && timeUs > _shownPtsUs + 2000000;
    if (_shownPtsUs < 0 || jumpedBack || jumpedFar) _seekVideo(timeUs);
    var guard = 0;
    while (!_videoEnded && guard++ < 5000) {
      if (!_holdingNext) {
        final pts = _decodeVideoFrame();
        if (pts == null) {
          _videoEnded = true;
          break;
        }
        _nextPtsUs = pts;
        _holdingNext = true;
      }
      if (_nextPtsUs > timeUs && _shownPtsUs >= 0) break;
      // The decoded frame is due (or is the first after a seek): show it.
      final old = _held;
      _held = _decoded;
      _decoded = old;
      _shownPtsUs = _nextPtsUs;
      _holdingNext = false;
    }
    if (_shownPtsUs < 0) return null;
    final key = (_shownPtsUs, maxWidth, maxHeight);
    if (_lastKey == key && _lastFrame != null) return _lastFrame;
    _lastKey = key;
    return _lastFrame = _convert(_held, _shownPtsUs, maxWidth, maxHeight);
  }

  RgbaFrame _convert(Pointer<Void> frame, int ptsUs, int maxWidth, int maxHeight) {
    final w = frame.i32(FFLayout.frameWidth);
    final h = frame.i32(FFLayout.frameHeight);
    final fmt = frame.i32(FFLayout.frameFormat);
    final k = math.min(1.0, math.min(maxWidth / w, maxHeight / h));
    final ow = math.max(2, (w * k).round());
    final oh = math.max(2, (h * k).round());
    final key = (w, h, fmt, ow, oh);
    if (_swsKey != key) {
      if (_sws != nullptr) _ff.swsFreeContext(_sws);
      _sws = _ff.swsGetContext(
        w,
        h,
        fmt,
        ow,
        oh,
        FF.pixRgba,
        FF.swsBilinear | FF.swsAccurateRnd | FF.swsFullChrH,
        nullptr,
        nullptr,
        nullptr,
      );
      if (_sws == nullptr) throw FFmpegException('Cannot convert pixel format $fmt');
      final space = switch (_ff.optInt(_videoCtx, 'colorspace')) {
        9 || 10 => FF.csBt2020,
        5 || 6 => FF.csItu601,
        1 => FF.csItu709,
        _ => w >= 1280 || h >= 720 ? FF.csItu709 : FF.csItu601, // unspecified: guess by size
      };
      final fullRange = _ff.optInt(_videoCtx, 'color_range') == 2;
      final coefficients = _ff.swsGetCoefficients(space);
      _ff.swsSetColorspaceDetails(_sws, coefficients, fullRange ? 1 : 0, coefficients, 1, 0, 1 << 16, 1 << 16);
      _swsKey = key;
    }
    final size = ow * oh * 4;
    if (_rgbaSize < size) {
      if (_rgba != nullptr) calloc.free(_rgba);
      _rgba = calloc<Uint8>(size);
      _rgbaSize = size;
    }
    using((a) {
      final dst = a<Pointer<Uint8>>(4);
      final stride = a<Int32>(4);
      dst[0] = _rgba;
      stride[0] = ow * 4;
      _ff.swsScale(
        _sws,
        frame.at(FFLayout.frameData).cast(),
        frame.at(FFLayout.frameLinesize).cast(),
        0,
        h,
        dst,
        stride,
      );
    });
    return RgbaFrame(Uint8List.fromList(_rgba.asTypedList(size)), ow, oh, ptsUs);
  }

  // ---------------------------------------------------------------------------
  // Audio
  // ---------------------------------------------------------------------------

  static const sampleRate = 48000;
  static const _history = 4096;

  Pointer<Void> _swr = nullptr;

  /// Decoded stereo samples starting at sample index [_bufStart] (48 kHz
  /// from the file's time zero); -1 until the first frame after a seek.
  Float32List _buf = Float32List(0);
  int _bufFrames = 0;
  int _bufStart = -1;
  bool _audioEnded = false;

  /// [count] interleaved stereo float frames at 48 kHz from sample [start]
  /// of the file (silence where there is none). Sequential reads continue
  /// without seeking.
  Float32List readSamples(int start, int count) {
    final out = Float32List(math.max(0, count) * 2);
    if (_audioCtx == nullptr || count <= 0) return out;
    if (_bufStart < 0 || start < _bufStart || start > _bufStart + _bufFrames + sampleRate) _seekAudio(start);
    while (!_audioEnded && (_bufStart < 0 || _bufStart + _bufFrames < start + count)) {
      final chunk = _decodeAudioChunk();
      if (chunk == null) {
        _audioEnded = true;
        break;
      }
      if (_bufStart < 0) _bufStart = (chunk.$1 * sampleRate / 1000000).round();
      _append(chunk.$2);
    }
    if (_bufStart < 0) return out;
    final from = math.max(start, _bufStart);
    final to = math.min(start + count, _bufStart + _bufFrames);
    if (to > from) out.setRange((from - start) * 2, (to - start) * 2, _buf, (from - _bufStart) * 2);
    // Keep what follows this read, plus a little history so a reader that
    // overlaps its previous read (resampling) does not cause a seek.
    final drop = (start + count - _history - _bufStart).clamp(0, _bufFrames);
    if (drop > 0) {
      _buf.setRange(0, (_bufFrames - drop) * 2, _buf, drop * 2);
      _bufFrames -= drop;
      _bufStart += drop;
    }
    return out;
  }

  void _append(Float32List samples) {
    final frames = samples.length ~/ 2;
    if ((_bufFrames + frames) * 2 > _buf.length) {
      final grown = Float32List(math.max((_bufFrames + frames) * 2, _buf.length * 2));
      grown.setRange(0, _bufFrames * 2, _buf);
      _buf = grown;
    }
    _buf.setRange(_bufFrames * 2, (_bufFrames + frames) * 2, samples);
    _bufFrames += frames;
  }

  void _seekAudio(int startSample) {
    final us = startSample * 1000000 ~/ sampleRate;
    _ff.avSeekFrame(_fmt, _audioIndex, _fromUs(math.max(0, us - 100000), _audioTbNum, _audioTbDen), FF.seekBackward);
    _ff.avcodecFlushBuffers(_audioCtx);
    _bufFrames = 0;
    _bufStart = -1;
    _audioEnded = false;
  }

  /// Next decoded audio frame as (start µs, interleaved stereo 48 kHz).
  (int, Float32List)? _decodeAudioChunk() {
    while (true) {
      final r = _ff.avcodecReceiveFrame(_audioCtx, _audioFrame);
      if (r == 0) {
        var pts = _audioFrame.i64(FFLayout.framePts);
        if (pts == FF.noPts) pts = 0;
        final startUs = _toUs(pts, _audioTbNum, _audioTbDen);
        final samples = _resample(_audioFrame);
        _ff.avFrameUnref(_audioFrame);
        return (startUs, samples);
      }
      if (r == FF.averrorEof) return null;
      if (r != _ff.eagain) _ff.check(r, 'Audio decode');
      _feed(_audioCtx, _audioIndex);
    }
  }

  Float32List _resample(Pointer<Void> frame) {
    final inRate = _audioCtx.i32(_l.ctxSampleRate);
    final inFmt = frame.i32(FFLayout.frameFormat);
    final inSamples = frame.i32(FFLayout.frameNbSamples);
    if (_swr == nullptr) {
      using((a) {
        final outLayout = a<Uint8>(32).cast<Void>();
        _ff.avChannelLayoutDefault(outLayout, 2);
        final p = a<Pointer<Void>>();
        _ff.check(
          _ff.swrAllocSetOpts2(
            p,
            outLayout,
            FF.sampleFlt,
            sampleRate,
            _audioCtx.at(_l.ctxChLayout),
            inFmt,
            inRate,
            0,
            nullptr,
          ),
          'Resampler',
        );
        _swr = p.value;
        _ff.check(_ff.swrInit(_swr), 'Resampler init');
      });
    }
    final maxOut = (inSamples * sampleRate / math.max(1, inRate)).ceil() + 256;
    return using((a) {
      final buffer = a<Float>(maxOut * 2);
      final outPtr = a<Pointer<Uint8>>()..value = buffer.cast();
      final n = _ff.swrConvert(_swr, outPtr, maxOut, frame.ptr(96).cast(), inSamples);
      if (n <= 0) return Float32List(0);
      return Float32List.fromList(buffer.asTypedList(n * 2));
    });
  }

  void close() {
    final p = calloc<Pointer<Void>>();
    try {
      for (final ctx in [_videoCtx, _audioCtx]) {
        if (ctx == nullptr) continue;
        p.value = ctx;
        _ff.avcodecFreeContext(p);
      }
      _videoCtx = nullptr;
      _audioCtx = nullptr;
      for (final f in [_held, _decoded, _audioFrame]) {
        p.value = f;
        _ff.avFrameFree(p);
      }
      p.value = _packet;
      _ff.avPacketFree(p);
      if (_swr != nullptr) {
        p.value = _swr;
        _ff.swrFree(p);
        _swr = nullptr;
      }
      if (_sws != nullptr) _ff.swsFreeContext(_sws);
      _sws = nullptr;
      if (_rgba != nullptr) calloc.free(_rgba);
      _rgba = nullptr;
      if (_fmt != nullptr) {
        p.value = _fmt;
        _ff.avformatCloseInput(p);
        _fmt = nullptr;
      }
    } finally {
      calloc.free(p);
    }
  }
}
