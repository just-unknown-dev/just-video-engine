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

  /// Opens [path]; [video] / [audio] choose the decoders to set up, and the
  /// demuxer skips the other streams (an audio reader does not read video
  /// data). [threads] limits video decoding threads (0: automatic);
  /// [keyframesOnly] decodes keyframes alone, for [keyframeAt].
  /// [probeRotation] decodes the first frame to find the display rotation
  /// for [info]; without it (rotation 0) opening is much quicker.
  static MediaReader open(
    String path, {
    bool video = true,
    bool audio = false,
    int threads = 0,
    bool keyframesOnly = false,
    bool probeRotation = true,
  }) {
    final ff = FFmpeg.instance;
    final ctxOut = calloc<Pointer<Void>>();
    final url = path.toNativeUtf8();
    try {
      ff.check(ff.avformatOpenInput(ctxOut, url, nullptr, nullptr), 'Cannot open $path');
      final reader = MediaReader._(ff, path, ctxOut.value);
      try {
        ff.check(ff.avformatFindStreamInfo(reader._fmt, nullptr), 'Cannot read $path');
        reader._setUp(
          video: video,
          audio: audio,
          threads: threads,
          keyframesOnly: keyframesOnly,
          probeRotation: probeRotation,
        );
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

  void _setUp({
    required bool video,
    required bool audio,
    required int threads,
    required bool keyframesOnly,
    required bool probeRotation,
  }) {
    final decoder = calloc<Pointer<Void>>();
    try {
      _videoIndex = _ff.avFindBestStream(_fmt, FF.mediaVideo, -1, -1, decoder, 0);
      // Cover art (an MP3's album picture) is a one-picture "video" stream:
      // use another video stream if there is one, else the file is sound.
      if (_videoIndex >= 0 && _isCoverArt(_videoIndex)) {
        final cover = _videoIndex;
        _videoIndex = -1;
        for (var i = 0; i < _fmt.i32(_l.formatNbStreams); i++) {
          if (i == cover || _isCoverArt(i)) continue;
          if (_ff.avFindBestStream(_fmt, FF.mediaVideo, i, -1, decoder, 0) == i) {
            _videoIndex = i;
            break;
          }
        }
      }
      if (_videoIndex >= 0) {
        _videoStream = _stream(_videoIndex);
        final (num, den) = _videoStream.rational(_l.streamTimeBase);
        _videoTbNum = num;
        _videoTbDen = den;
        if (video) {
          _videoCtx = _openDecoder(decoder.value, _videoStream, threads: threads, keyframesOnly: keyframesOnly);
        }
      }
      _audioIndex = _ff.avFindBestStream(_fmt, FF.mediaAudio, -1, _videoIndex, decoder, 0);
      if (_audioIndex >= 0) {
        final stream = _stream(_audioIndex);
        final (num, den) = stream.rational(_l.streamTimeBase);
        _audioTbNum = num;
        _audioTbDen = den;
        if (audio) _audioCtx = _openDecoder(decoder.value, stream);
      }
      for (var i = 0; i < _fmt.i32(_l.formatNbStreams); i++) {
        final used = (i == _videoIndex && _videoCtx != nullptr) || (i == _audioIndex && _audioCtx != nullptr);
        if (!used) _stream(i).setI32(_l.streamDiscard, FF.discardAll);
      }
    } finally {
      calloc.free(decoder);
    }
    info = _readInfo(probeRotation: probeRotation);
    if (_videoCtx != nullptr) {
      _frameUs = (1000000 / (info.frameRate > 0 ? info.frameRate : 30)).round();
      // Frame threads hold about one frame each before the first comes out.
      _pipelineFrames = math.max(1, _ff.optInt(_videoCtx, 'threads'));
    }
  }

  bool _isCoverArt(int index) => _stream(index).i32(_l.streamDisposition) & FF.dispositionAttachedPic != 0;

  Pointer<Void> _stream(int index) => _fmt.ptr(_l.formatStreams).cast<Pointer<Void>>()[index];

  Pointer<Void> _openDecoder(Pointer<Void> codec, Pointer<Void> stream, {int threads = 0, bool keyframesOnly = false}) {
    if (codec == nullptr) throw FFmpegException('No decoder for a stream of $path');
    final ctx = _ff.avcodecAllocContext3(codec);
    final p = calloc<Pointer<Void>>()..value = ctx;
    try {
      _ff.check(_ff.avcodecParametersToContext(ctx, stream.ptr(_l.streamCodecpar)), 'Decoder parameters');
      final (num, den) = stream.rational(_l.streamTimeBase);
      ctx.setRational(_l.ctxTimeBase, num, den);
      _ff.setOptInt(ctx, 'threads', threads);
      if (keyframesOnly) _ff.setOptInt(ctx, 'skip_frame', FF.discardNonKey);
      _ff.check(_ff.avcodecOpen2(ctx, codec, nullptr), 'Cannot open decoder');
      return ctx;
    } catch (_) {
      _ff.avcodecFreeContext(p);
      rethrow;
    } finally {
      calloc.free(p);
    }
  }

  MediaInfo _readInfo({required bool probeRotation}) {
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
      if (_videoCtx != nullptr && !still && probeRotation) rotation = _probeRotation();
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

  /// One frame's duration, and how many frames the decoder takes in before
  /// the first comes out after a seek (its frame threads).
  int _frameUs = 33333;
  int _pipelineFrames = 1;

  /// Average decoding time per frame (µs) in steady decoding, and frames
  /// decoded since the last seek.
  double _decodeUs = 20000;
  int _sinceSeek = 0;

  /// While playing: how far ahead of the clock the shown frame may be after
  /// a catch-up aimed ahead (it is held until the clock reaches it).
  int _leadUs = 0;

  void _seekVideo(int timeUs) {
    _ff.avSeekFrame(_fmt, _videoIndex, _fromUs(math.max(0, timeUs), _videoTbNum, _videoTbDen), FF.seekBackward);
    _ff.avcodecFlushBuffers(_videoCtx);
    _shownPtsUs = -1;
    _nextPtsUs = -1;
    _holdingNext = false;
    _videoEnded = false;
    _sinceSeek = 0;
  }

  /// Decodes the next video frame into [_decoded]; its pts in µs, or null at
  /// the end.
  int? _decodeVideoFrame() {
    final clock = Stopwatch()..start();
    while (true) {
      final r = _ff.avcodecReceiveFrame(_videoCtx, _decoded);
      if (r == 0) {
        // Steady decoding only: right after a seek the decoder refills.
        if (++_sinceSeek > _pipelineFrames) _decodeUs += (clock.elapsedMicroseconds - _decodeUs) * 0.1;
        var pts = _decoded.i64(FFLayout.framePts);
        if (pts == FF.noPts) pts = _decoded.i64(FFLayout.framePts + 8); // pkt_dts
        return pts == FF.noPts ? 0 : _toUs(pts, _videoTbNum, _videoTbDen);
      }
      if (r == FF.averrorEof) return null;
      if (r != _ff.eagain) _ff.check(r, 'Video decode');
      _feed(_videoCtx, _videoIndex);
    }
  }

  /// Time of the keyframe at or before [timeUs] from the demuxer's index
  /// (decode time; close enough to decide on seeking). Null if unknown.
  int? _keyframeBefore(int timeUs) {
    final lookup = _ff.avformatIndexEntryAt;
    if (lookup == null) return null;
    final entry = lookup(_videoStream, _fromUs(math.max(0, timeUs), _videoTbNum, _videoTbDen), FF.seekBackward);
    if (entry == nullptr) return null;
    return _toUs(entry.i64(FFLayout.indexEntryTimestamp), _videoTbNum, _videoTbDen);
  }

  /// Whether [timeUs] is reached sooner by seeking than by decoding on from
  /// the frame shown. A seek restarts at the keyframe before [timeUs] and
  /// refills the decoder, so it pays only when that keyframe is further
  /// ahead than the decoder's pipeline.
  bool _seekPays(int timeUs) {
    if (_shownPtsUs < 0 || timeUs < _shownPtsUs) return true;
    final key = _keyframeBefore(timeUs);
    if (key == null) return timeUs > _shownPtsUs + 2000000;
    return key - _shownPtsUs > _pipelineFrames * _frameUs;
  }

  /// Whether the frame at [timeUs] is a few frames on from the one shown,
  /// so [frameAt] reaches it exactly without seeking.
  bool isNear(int timeUs) =>
      _shownPtsUs >= 0 && timeUs >= _shownPtsUs && timeUs - _shownPtsUs <= 12 * _frameUs && !_seekPays(timeUs);

  /// While playing, how far past [timeUs] to aim so that a slow catch-up
  /// (a seek, or many frames to decode) ends on the frame that is due when
  /// it is shown. Zero for ordinary frame-by-frame playback.
  int _catchUpLead(int timeUs) {
    final int frames;
    if (_seekPays(timeUs)) {
      final key = _keyframeBefore(timeUs) ?? timeUs - 500000;
      frames = (timeUs - key) ~/ _frameUs + _pipelineFrames;
    } else {
      frames = (timeUs - _shownPtsUs) ~/ _frameUs;
    }
    final work = (frames * _decodeUs).round();
    return work <= 2 * _frameUs ? 0 : math.min(work, 1000000);
  }

  /// The frame shown at [timeUs] (the last one starting at or before it),
  /// scaled to fit [maxWidth]×[maxHeight] in coded orientation. Null if the
  /// file has no video or nothing could be decoded.
  ///
  /// While [playing], a reader that fell behind catches up to where the
  /// clock will be once it is done, and holds that frame until then;
  /// otherwise the frame is exact.
  RgbaFrame? frameAt(int timeUs, {int maxWidth = 1 << 20, int maxHeight = 1 << 20, bool playing = false}) {
    if (_videoCtx == nullptr) return null;
    var target = timeUs;
    final ahead = _shownPtsUs - timeUs;
    if (playing && _shownPtsUs >= 0 && ahead > 0 && ahead <= _leadUs) {
      target = _shownPtsUs; // ahead after a catch-up: hold this frame
    } else {
      _leadUs = playing ? _catchUpLead(timeUs) : 0;
      target += _leadUs;
    }
    if (_seekPays(target)) _seekVideo(target);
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
      if (_nextPtsUs > target && _shownPtsUs >= 0) break;
      // The decoded frame is due (or is the first after a seek): show it.
      _show();
    }
    if (_shownPtsUs < 0) return null;
    return _picture(maxWidth, maxHeight);
  }

  /// The keyframe at or before [timeUs]: one seek and one decoded picture,
  /// for thumbnails (open the reader with `keyframesOnly`).
  RgbaFrame? keyframeAt(int timeUs, {int maxWidth = 1 << 20, int maxHeight = 1 << 20}) {
    if (_videoCtx == nullptr) return null;
    // A picture file has one frame and may not seek: keep the one decoded.
    if (info.isStill && _shownPtsUs >= 0) return _picture(maxWidth, maxHeight);
    _seekVideo(timeUs);
    final pts = _decodeVideoFrame();
    if (pts == null) return null;
    _nextPtsUs = pts;
    _show();
    return _picture(maxWidth, maxHeight);
  }

  /// Makes the frame just decoded the shown one.
  void _show() {
    final old = _held;
    _held = _decoded;
    _decoded = old;
    _shownPtsUs = _nextPtsUs;
    _holdingNext = false;
  }

  RgbaFrame _picture(int maxWidth, int maxHeight) {
    final key = (_shownPtsUs, maxWidth, maxHeight);
    if (_lastKey == key && _lastFrame != null) return _lastFrame!;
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
