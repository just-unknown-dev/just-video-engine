import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'ffmpeg.dart';
import 'media_reader.dart';

enum VideoCodecChoice { h264, hevc }

/// Encodes RGBA frames and stereo float audio into an MP4 with FFmpeg.
///
/// Encoders are tried in order — software x264/x265, then the platform's
/// hardware encoders — falling back to H.264 and finally MPEG-4 Part 2, so
/// every FFmpeg build can export something.
class MediaWriter {
  MediaWriter._(this._ff, this.path, this.width, this.height, this._fpsNum, this._fpsDen);

  static MediaWriter create(
    String path, {
    required int width,
    required int height,
    required double frameRate,
    required int videoBitrate,
    VideoCodecChoice codec = VideoCodecChoice.h264,
    bool audio = true,
    int audioBitrate = 192000,
  }) {
    final ff = FFmpeg.instance;
    // Frame rates as rationals: 29.97 → 30000/1001.
    final (num, den) = _rational(frameRate);
    final w = MediaWriter._(ff, path, width & ~1, height & ~1, num, den);
    try {
      w._open(codec, videoBitrate, audio ? audioBitrate : 0);
    } catch (_) {
      w._release(deleteFile: true);
      rethrow;
    }
    return w;
  }

  static (int, int) _rational(double fps) {
    for (final base in [24, 30, 60, 120]) {
      if ((fps - base * 1000 / 1001).abs() < 0.01) return (base * 1000, 1001);
    }
    if ((fps - fps.round()).abs() < 0.001) return (fps.round(), 1);
    return ((fps * 1000).round(), 1000);
  }

  final FFmpeg _ff;
  final String path;
  final int width;
  final int height;
  final int _fpsNum;
  final int _fpsDen;
  FFLayout get _l => _ff.layout;

  Pointer<Void> _oc = nullptr;
  Pointer<Void> _videoCtx = nullptr;
  Pointer<Void> _audioCtx = nullptr;
  Pointer<Void> _videoStream = nullptr;
  Pointer<Void> _audioStream = nullptr;
  final Pointer<Void> _packet = FFmpeg.instance.avPacketAlloc();
  Pointer<Void> _videoFrame = nullptr;
  Pointer<Void> _audioFrame = nullptr;
  Pointer<Void> _sws = nullptr;
  int _audioFrameSize = 1024;
  final List<double> _audioPending = [];
  int _audioPts = 0;
  bool _headerWritten = false;
  bool _finished = false;

  /// Name of the video encoder in use (for logs and tests).
  String videoEncoder = '';

  void _open(VideoCodecChoice codec, int videoBitrate, int audioBitrate) {
    using((a) {
      final ocOut = a<Pointer<Void>>();
      _ff.check(
        _ff.avformatAllocOutputContext2(
          ocOut,
          nullptr,
          'mp4'.toNativeUtf8(allocator: a),
          path.toNativeUtf8(allocator: a),
        ),
        'Output',
      );
      _oc = ocOut.value;
    });
    final oformat = _oc.ptr(_l.formatOFormat);
    final globalHeader = oformat.i32(FFLayout.outputFormatFlags) & FF.fmtGlobalHeader != 0;

    _openVideo(codec, videoBitrate, globalHeader);
    if (audioBitrate > 0) _openAudio(audioBitrate, globalHeader);

    using((a) {
      _ff.check(
        _ff.avioOpen(_oc.ptrAt(_l.formatPb), path.toNativeUtf8(allocator: a), FF.avioWrite),
        'Cannot write $path',
      );
      final opts = a<Pointer<Void>>();
      _ff.avDictSet(opts, 'movflags'.toNativeUtf8(allocator: a), '+faststart'.toNativeUtf8(allocator: a), 0);
      final r = _ff.avformatWriteHeader(_oc, opts);
      _ff.avDictFree(opts);
      _ff.check(r, 'Header');
      _headerWritten = true;
    });
  }

  static const _h264 = ['libx264', 'h264_mf', 'h264_nvenc', 'h264_qsv', 'h264_amf', 'h264_videotoolbox', 'libopenh264'];
  static const _hevc = ['libx265', 'hevc_mf', 'hevc_nvenc', 'hevc_qsv', 'hevc_amf', 'hevc_videotoolbox'];

  void _openVideo(VideoCodecChoice codec, int bitrate, bool globalHeader) {
    final names = [...?(codec == VideoCodecChoice.hevc ? _hevc : null), ..._h264, 'mpeg4'];
    final errors = <String>[];
    for (final name in names) {
      final enc = using((a) => _ff.avcodecFindEncoderByName(name.toNativeUtf8(allocator: a)));
      if (enc == nullptr) continue;
      for (final pix in [FF.pixYuv420p, 23 /* nv12 */]) {
        final ctx = _ff.avcodecAllocContext3(enc);
        ctx.setI32(_l.ctxWidth, width);
        ctx.setI32(_l.ctxWidth + 4, height);
        ctx.setI32(_l.ctxPixFmt, pix);
        ctx.setRational(_l.ctxTimeBase, _fpsDen, _fpsNum);
        if (_l.ctxFramerate case final f?) ctx.setRational(f, _fpsNum, _fpsDen);
        _ff.setOptInt(ctx, 'b', bitrate);
        _ff.setOptInt(ctx, 'g', math.max(1, (_fpsNum / _fpsDen * 2).round()));
        _ff.setOptInt(ctx, 'threads', 0);
        _ff.setOptInt(ctx, 'color_primaries', 1);
        _ff.setOptInt(ctx, 'color_trc', 1);
        _ff.setOptInt(ctx, 'colorspace', 1);
        _ff.setOptInt(ctx, 'color_range', 1);
        if (globalHeader) _ff.setOpt(ctx, 'flags', '+global_header');
        if (name == 'libx264' || name == 'libx265') _ff.setOpt(ctx, 'preset', 'veryfast', children: true);
        if (name == 'h264_mf' || name == 'hevc_mf') _ff.setOpt(ctx, 'rate_control', 'cbr', children: true);
        final r = _ff.avcodecOpen2(ctx, enc, nullptr);
        if (r < 0) {
          errors.add('$name: ${_ff.errorText(r)}');
          using((a) => _ff.avcodecFreeContext(a<Pointer<Void>>()..value = ctx));
          continue;
        }
        _videoCtx = ctx;
        videoEncoder = name;
        _videoStream = _ff.avformatNewStream(_oc, nullptr);
        _ff.check(_ff.avcodecParametersFromContext(_videoStream.ptr(_l.streamCodecpar), ctx), 'Video stream');
        _videoStream.setRational(_l.streamTimeBase, _fpsDen, _fpsNum);
        _videoFrame = _ff.avFrameAlloc();
        _videoFrame.setI32(FFLayout.frameWidth, width);
        _videoFrame.setI32(FFLayout.frameHeight, height);
        _videoFrame.setI32(FFLayout.frameFormat, pix);
        _ff.check(_ff.avFrameGetBuffer(_videoFrame, 0), 'Frame buffer');
        _sws = _ff.swsGetContext(
          width,
          height,
          FF.pixRgba,
          width,
          height,
          pix,
          FF.swsBicubic | FF.swsAccurateRnd,
          nullptr,
          nullptr,
          nullptr,
        );
        final bt709 = _ff.swsGetCoefficients(FF.csItu709);
        _ff.swsSetColorspaceDetails(_sws, bt709, 1, bt709, 0, 0, 1 << 16, 1 << 16);
        return;
      }
    }
    throw FFmpegException('No usable video encoder (${errors.join('; ')})');
  }

  void _openAudio(int bitrate, bool globalHeader) {
    final enc = _ff.avcodecFindEncoder(FF.codecAac);
    if (enc == nullptr) return; // export without sound rather than not at all
    final ctx = _ff.avcodecAllocContext3(enc);
    ctx.setI32(_l.ctxSampleRate, MediaReader.sampleRate);
    ctx.setI32(_l.ctxSampleFmt, FF.sampleFltp);
    _ff.avChannelLayoutDefault(ctx.at(_l.ctxChLayout), 2);
    ctx.setRational(_l.ctxTimeBase, 1, MediaReader.sampleRate);
    _ff.setOptInt(ctx, 'b', bitrate);
    if (globalHeader) _ff.setOpt(ctx, 'flags', '+global_header');
    final r = _ff.avcodecOpen2(ctx, enc, nullptr);
    if (r < 0) {
      using((a) => _ff.avcodecFreeContext(a<Pointer<Void>>()..value = ctx));
      return;
    }
    _audioCtx = ctx;
    _audioFrameSize = math.max(1, ctx.i32(_l.ctxFrameSize));
    if (_audioFrameSize <= 1) _audioFrameSize = 1024;
    _audioStream = _ff.avformatNewStream(_oc, nullptr);
    _ff.check(_ff.avcodecParametersFromContext(_audioStream.ptr(_l.streamCodecpar), ctx), 'Audio stream');
    _audioStream.setRational(_l.streamTimeBase, 1, MediaReader.sampleRate);
    final layout = AudioFrameLayout.instance;
    _audioFrame = _ff.avFrameAlloc();
    _audioFrame.setI32(FFLayout.frameNbSamples, _audioFrameSize);
    _audioFrame.setI32(FFLayout.frameFormat, FF.sampleFltp);
    _ff.avChannelLayoutDefault(_audioFrame.at(layout.chLayout), 2);
    _audioFrame.setI32(layout.sampleRate, MediaReader.sampleRate);
    _ff.check(_ff.avFrameGetBuffer(_audioFrame, 0), 'Audio buffer');
  }

  bool get hasAudio => _audioCtx != nullptr;

  /// Adds frame number [index] (0-based at the export frame rate).
  void addVideo(Uint8List rgba, int index) {
    _ff.check(_ff.avFrameMakeWritable(_videoFrame), 'Frame');
    using((a) {
      final src = a<Uint8>(rgba.length);
      src.asTypedList(rgba.length).setAll(0, rgba);
      final srcData = a<Pointer<Uint8>>(4)..[0] = src;
      final srcStride = a<Int32>(4)..[0] = width * 4;
      _ff.swsScale(
        _sws,
        srcData,
        srcStride,
        0,
        height,
        _videoFrame.at(FFLayout.frameData).cast(),
        _videoFrame.at(FFLayout.frameLinesize).cast(),
      );
    });
    _videoFrame.setI64(FFLayout.framePts, index);
    _encode(_videoCtx, _videoFrame, _videoStream);
  }

  /// Appends interleaved stereo samples at 48 kHz.
  void addAudio(Float32List samples) {
    if (_audioCtx == nullptr) return;
    _audioPending.addAll(samples);
    while (_audioPending.length >= _audioFrameSize * 2) {
      _sendAudio(_audioFrameSize);
    }
  }

  void _sendAudio(int frames) {
    _ff.check(_ff.avFrameMakeWritable(_audioFrame), 'Audio frame');
    _audioFrame.setI32(FFLayout.frameNbSamples, frames);
    final left = _audioFrame.ptr(FFLayout.frameData).cast<Float>().asTypedList(frames);
    final right = _audioFrame.ptr(FFLayout.frameData + 8).cast<Float>().asTypedList(frames);
    for (var i = 0; i < frames; i++) {
      left[i] = _audioPending[i * 2];
      right[i] = _audioPending[i * 2 + 1];
    }
    _audioPending.removeRange(0, frames * 2);
    _audioFrame.setI64(FFLayout.framePts, _audioPts);
    _audioPts += frames;
    _encode(_audioCtx, _audioFrame, _audioStream);
  }

  void _encode(Pointer<Void> ctx, Pointer<Void> frame, Pointer<Void> stream) {
    _ff.check(_ff.avcodecSendFrame(ctx, frame), 'Encode');
    _drain(ctx, stream);
  }

  void _drain(Pointer<Void> ctx, Pointer<Void> stream) {
    while (true) {
      final r = _ff.avcodecReceivePacket(ctx, _packet);
      if (r == _ff.eagain || r == FF.averrorEof) return;
      _ff.check(r, 'Encode');
      _packet.setI32(FFLayout.packetStreamIndex, stream.i32(_l.streamIndex));
      // Video packets last one frame (one tick of the codec time base), so
      // the last frame counts towards the duration too.
      if (ctx == _videoCtx && _packet.i64(FFLayout.packetDuration) <= 0) _packet.setI64(FFLayout.packetDuration, 1);
      final (cn, cd) = ctx.rational(_l.ctxTimeBase);
      final (sn, sd) = stream.rational(_l.streamTimeBase);
      _ff.avPacketRescaleTs(_packet, AVRational.of(cn, cd), AVRational.of(sn, sd));
      _ff.check(_ff.avInterleavedWriteFrame(_oc, _packet), 'Write');
    }
  }

  /// Flushes the encoders and closes the file.
  void finish() {
    if (_finished) return;
    if (_audioCtx != nullptr) {
      if (_audioPending.isNotEmpty) {
        while (_audioPending.length < _audioFrameSize * 2) {
          _audioPending.add(0);
        }
        _sendAudio(_audioFrameSize);
      }
      _ff.avcodecSendFrame(_audioCtx, nullptr);
      _drain(_audioCtx, _audioStream);
    }
    _ff.avcodecSendFrame(_videoCtx, nullptr);
    _drain(_videoCtx, _videoStream);
    _ff.check(_ff.avWriteTrailer(_oc), 'Trailer');
    _finished = true;
    _release(deleteFile: false);
  }

  /// Stops and deletes the partial file.
  void abort() => _release(deleteFile: true);

  void _release({required bool deleteFile}) {
    using((a) {
      final p = a<Pointer<Void>>();
      for (final ctx in [_videoCtx, _audioCtx]) {
        if (ctx == nullptr) continue;
        p.value = ctx;
        _ff.avcodecFreeContext(p);
      }
      _videoCtx = nullptr;
      _audioCtx = nullptr;
      for (final f in [_videoFrame, _audioFrame]) {
        if (f == nullptr) continue;
        p.value = f;
        _ff.avFrameFree(p);
      }
      _videoFrame = nullptr;
      _audioFrame = nullptr;
      p.value = _packet;
      _ff.avPacketFree(p);
      if (_sws != nullptr) _ff.swsFreeContext(_sws);
      _sws = nullptr;
      if (_oc != nullptr) {
        if (_oc.ptr(_l.formatPb) != nullptr) _ff.avioClosep(_oc.ptrAt(_l.formatPb));
        _ff.avformatFreeContext(_oc);
        _oc = nullptr;
      }
    });
    if (deleteFile || !_headerWritten) {
      try {
        File(path).deleteSync();
      } on FileSystemException {
        // Never created.
      }
    }
  }
}

/// Offsets of `AVFrame.ch_layout` and `AVFrame.sample_rate`, which FFmpeg
/// publishes no option table for: found once by decoding a tiny WAV of known
/// format and locating the fields by value.
final class AudioFrameLayout {
  AudioFrameLayout._(this.chLayout, this.sampleRate);

  final int chLayout;
  final int sampleRate;

  static AudioFrameLayout? _instance;
  static AudioFrameLayout get instance => _instance ??= _probe();

  static AudioFrameLayout _probe() {
    const rate = 22050;
    final dir = Directory.systemTemp.createTempSync('jve_probe');
    final wav = File('${dir.path}${Platform.pathSeparator}probe.wav');
    try {
      wav.writeAsBytesSync(_wav(rate, 3, 2048));
      final ff = FFmpeg.instance;
      return using((a) {
        final ocOut = a<Pointer<Void>>();
        ff.check(ff.avformatOpenInput(ocOut, wav.path.toNativeUtf8(allocator: a), nullptr, nullptr), 'Probe');
        final fmt = ocOut.value;
        final codec = a<Pointer<Void>>();
        ff.avformatFindStreamInfo(fmt, nullptr);
        final index = ff.check(ff.avFindBestStream(fmt, FF.mediaAudio, -1, -1, codec, 0), 'Probe stream');
        final stream = fmt.ptr(ff.layout.formatStreams).cast<Pointer<Void>>()[index];
        final ctx = ff.avcodecAllocContext3(codec.value);
        ff.avcodecParametersToContext(ctx, stream.ptr(ff.layout.streamCodecpar));
        ff.check(ff.avcodecOpen2(ctx, codec.value, nullptr), 'Probe decoder');
        final packet = ff.avPacketAlloc();
        final frame = ff.avFrameAlloc();
        int? chOffset;
        int? rateOffset;
        while (ff.avReadFrame(fmt, packet) >= 0) {
          ff.avcodecSendPacket(ctx, packet);
          ff.avPacketUnref(packet);
          if (ff.avcodecReceiveFrame(ctx, frame) == 0) {
            final bytes = frame.cast<Uint8>();
            // Search past the stable prefix (ends with pts at 136).
            for (var o = 144; o < 1024; o += 4) {
              final v = (bytes + o).cast<Int32>().value;
              if (rateOffset == null && v == rate) rateOffset = o;
              // AVChannelLayout {order = NATIVE (1), nb_channels = 3, mask = 7}
              if (chOffset == null &&
                  o % 8 == 0 &&
                  v == 1 &&
                  (bytes + o + 4).cast<Int32>().value == 3 &&
                  (bytes + o + 8).cast<Int64>().value == 7) {
                chOffset = o;
              }
            }
            break;
          }
        }
        final p = a<Pointer<Void>>();
        p.value = frame;
        ff.avFrameFree(p);
        p.value = packet;
        ff.avPacketFree(p);
        p.value = ctx;
        ff.avcodecFreeContext(p);
        ocOut.value = fmt;
        ff.avformatCloseInput(ocOut);
        if (chOffset == null || rateOffset == null) throw StateError('Cannot locate AVFrame audio fields');
        return AudioFrameLayout._(chOffset, rateOffset);
      });
    } finally {
      dir.deleteSync(recursive: true);
    }
  }

  /// A 16-bit PCM WAV of silence with an explicit channel mask (FL|FR|FC),
  /// so its layout decodes as native order, 3 channels, mask 7.
  static Uint8List _wav(int rate, int channels, int frames) {
    final data = frames * channels * 2;
    final b = ByteData(68 + data);
    void str(int at, String s) {
      for (var i = 0; i < 4; i++) {
        b.setUint8(at + i, s.codeUnitAt(i));
      }
    }

    str(0, 'RIFF');
    b.setUint32(4, 60 + data, Endian.little);
    str(8, 'WAVE');
    str(12, 'fmt ');
    b.setUint32(16, 40, Endian.little);
    b.setUint16(20, 0xFFFE, Endian.little);
    b.setUint16(22, channels, Endian.little);
    b.setUint32(24, rate, Endian.little);
    b.setUint32(28, rate * channels * 2, Endian.little);
    b.setUint16(32, channels * 2, Endian.little);
    b.setUint16(34, 16, Endian.little);
    b.setUint16(36, 22, Endian.little);
    b.setUint16(38, 16, Endian.little);
    b.setUint32(40, 7, Endian.little);
    const pcm = [1, 0, 0, 0, 0, 0, 0x10, 0, 0x80, 0, 0, 0xAA, 0, 0x38, 0x9B, 0x71];
    for (var i = 0; i < 16; i++) {
      b.setUint8(44 + i, pcm[i]);
    }
    str(60, 'data');
    b.setUint32(64, data, Endian.little);
    return b.buffer.asUint8List();
  }
}
