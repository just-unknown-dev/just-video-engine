import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// FFmpeg (libavformat, libavcodec, libavutil, libswscale, libswresample)
/// loaded at run time over FFI. Supports FFmpeg 6–8.
///
/// Struct fields are reached by offset. Offsets that FFmpeg publishes in its
/// option tables (most of AVCodecContext) are read from those tables when the
/// libraries load, so they match whatever build is installed; the rest are
/// prefixes that have not moved since FFmpeg 6 and are sanity-checked.
///
/// Where the libraries are looked for, in order: `JVE_FFMPEG_DIR`, next to
/// the app (and its `ffmpeg/` folder), Homebrew / system library folders,
/// a local Blender install (development convenience), then the system path.
final class FFmpeg {
  FFmpeg._(this.directory, this._avutil, this._avcodec, this._avformat, this._swscale, this._swresample) {
    _bind();
    avLogSetLevel(16); // AV_LOG_ERROR
    layout = FFLayout._probe(this);
  }

  static FFmpeg? _instance;
  static Object? _failure;

  /// The shared instance, or null (see [loadError]) when FFmpeg is missing.
  static FFmpeg? get instanceOrNull {
    if (_instance != null || _failure != null) return _instance;
    try {
      _instance = _load();
    } on Object catch (e) {
      _failure = e;
    }
    return _instance;
  }

  static FFmpeg get instance => instanceOrNull ?? (throw StateError('FFmpeg is not available: $_failure'));

  /// Why FFmpeg could not be loaded, if it could not.
  static Object? get loadError {
    instanceOrNull;
    return _failure;
  }

  /// Folder the libraries were loaded from ('' when found on the system path).
  final String directory;
  final DynamicLibrary _avutil;
  final DynamicLibrary _avcodec;
  final DynamicLibrary _avformat;
  final DynamicLibrary _swscale;
  final DynamicLibrary _swresample;
  late final FFLayout layout;

  static const _majors = (
    avutil: [60, 59, 58],
    avcodec: [62, 61, 60],
    avformat: [62, 61, 60],
    swscale: [9, 8, 7],
    swresample: [6, 5, 4],
  );

  static FFmpeg _load() {
    final dirs = <String>[
      if (Platform.environment['JVE_FFMPEG_DIR'] case final d? when d.isNotEmpty) d,
      File(Platform.resolvedExecutable).parent.path,
      '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}ffmpeg',
      if (Platform.isMacOS) ...[
        '${File(Platform.resolvedExecutable).parent.parent.path}/Frameworks',
        '/opt/homebrew/lib',
        '/usr/local/lib',
      ],
      if (Platform.isLinux) ...['/usr/lib/x86_64-linux-gnu', '/usr/lib64', '/usr/lib', '/usr/local/lib'],
      if (Platform.isWindows) ..._blenderDirs(),
      '',
    ];
    final errors = <String>[];
    for (final dir in dirs) {
      if (dir.isNotEmpty && !Directory(dir).existsSync()) continue;
      try {
        if (Platform.isWindows && dir.isNotEmpty) _setDllDirectory(dir);
        final avutil = _open(dir, 'avutil', _majors.avutil);
        final swresample = _open(dir, 'swresample', _majors.swresample);
        final swscale = _open(dir, 'swscale', _majors.swscale);
        final avcodec = _open(dir, 'avcodec', _majors.avcodec);
        final avformat = _open(dir, 'avformat', _majors.avformat);
        return FFmpeg._(dir, avutil, avcodec, avformat, swscale, swresample);
      } on Object catch (e) {
        errors.add(dir.isEmpty ? 'system: $e' : '$dir: $e');
      }
    }
    throw StateError('FFmpeg 6–8 shared libraries not found (${errors.join('; ')})');
  }

  static Iterable<String> _blenderDirs() sync* {
    for (final root in [r'C:\Program Files\Blender Foundation']) {
      final d = Directory(root);
      if (!d.existsSync()) continue;
      final versions = d.listSync().whereType<Directory>().toList()..sort((a, b) => b.path.compareTo(a.path));
      for (final v in versions) {
        yield '${v.path}${Platform.pathSeparator}blender.shared';
      }
    }
  }

  static DynamicLibrary _open(String dir, String name, List<int> majors) {
    final errors = <Object>[];
    for (final major in majors) {
      final file = Platform.isWindows
          ? '$name-$major.dll'
          : Platform.isMacOS
          ? 'lib$name.$major.dylib'
          : 'lib$name.so.$major';
      final path = dir.isEmpty ? file : '$dir${Platform.pathSeparator}$file';
      if (dir.isNotEmpty && !File(path).existsSync()) continue;
      try {
        return DynamicLibrary.open(path);
      } on Object catch (e) {
        errors.add(e);
      }
    }
    throw StateError('lib$name not found${errors.isEmpty ? '' : ': ${errors.first}'}');
  }

  static void _setDllDirectory(String dir) {
    final k32 = DynamicLibrary.open('kernel32.dll');
    final set = k32.lookupFunction<Int32 Function(Pointer<Utf16>), int Function(Pointer<Utf16>)>('SetDllDirectoryW');
    final p = dir.toNativeUtf16();
    set(p);
    calloc.free(p);
  }

  // ---------------------------------------------------------------------------
  // Functions
  // ---------------------------------------------------------------------------

  late final int Function() avutilVersion;
  late final int Function() avcodecVersion;
  late final int Function() avformatVersion;
  late final void Function(int) avLogSetLevel;
  late final int Function(int, Pointer<Utf8>, int) avStrerror;
  late final Pointer<Void> Function() avFrameAlloc;
  late final void Function(Pointer<Pointer<Void>>) avFrameFree;
  late final void Function(Pointer<Void>) avFrameUnref;
  late final int Function(Pointer<Void>, int) avFrameGetBuffer;
  late final int Function(Pointer<Void>) avFrameMakeWritable;
  late final Pointer<Void> Function(Pointer<Void>, int) avFrameGetSideData;
  late final double Function(Pointer<Int32>) avDisplayRotationGet;
  late final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int) avOptSet;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int, int) avOptSetInt;
  late final int Function(Pointer<Void>, Pointer<Utf8>, AVRational, int) avOptSetQ;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int, int, int) avOptSetImageSize;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int, int) avOptSetPixelFmt;
  late final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>, int) avOptSetChlayout;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Int64>) avOptGetInt;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Int32>, Pointer<Int32>) avOptGetImageSize;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Int32>) avOptGetPixelFmt;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<AVRational>) avOptGetQ;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Void>) avOptGetChlayout;
  late final Pointer<Void> Function(Pointer<Void>, Pointer<Void>) avOptNext;
  late final void Function(Pointer<Void>, int) avChannelLayoutDefault;
  late final void Function(Pointer<Void>) avChannelLayoutUninit;
  late final int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Pointer<Utf8>, int) avDictSet;
  late final void Function(Pointer<Pointer<Void>>) avDictFree;
  late final Pointer<Void> Function(int) avMalloc;
  late final void Function(Pointer<Void>) avFree;

  late final int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Pointer<Void>, Pointer<Pointer<Void>>)
  avformatOpenInput;
  late final int Function(Pointer<Void>, Pointer<Pointer<Void>>) avformatFindStreamInfo;
  late final int Function(Pointer<Void>, int, int, int, Pointer<Pointer<Void>>, int) avFindBestStream;
  late final int Function(Pointer<Void>, Pointer<Void>) avReadFrame;
  late final int Function(Pointer<Void>, int, int, int) avSeekFrame;
  late final void Function(Pointer<Pointer<Void>>) avformatCloseInput;

  /// `avformat_index_get_entry_from_timestamp`: the demuxer's index entry at
  /// or before a time (keyframes only unless `AVSEEK_FLAG_ANY`); null when
  /// this build lacks it.
  late final Pointer<Void> Function(Pointer<Void>, int, int)? avformatIndexEntryAt;
  late final int Function(Pointer<Pointer<Void>>, Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>)
  avformatAllocOutputContext2;
  late final Pointer<Void> Function(Pointer<Void>, Pointer<Void>) avformatNewStream;
  late final int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, int) avioOpen;
  late final int Function(Pointer<Pointer<Void>>) avioClosep;
  late final int Function(Pointer<Void>, Pointer<Pointer<Void>>) avformatWriteHeader;
  late final int Function(Pointer<Void>, Pointer<Void>) avInterleavedWriteFrame;
  late final int Function(Pointer<Void>) avWriteTrailer;
  late final void Function(Pointer<Void>) avformatFreeContext;

  late final Pointer<Void> Function(int) avcodecFindDecoder;
  late final Pointer<Void> Function(int) avcodecFindEncoder;
  late final Pointer<Void> Function(Pointer<Utf8>) avcodecFindEncoderByName;
  late final Pointer<Void> Function(Pointer<Void>) avcodecAllocContext3;
  late final int Function(Pointer<Void>, Pointer<Void>) avcodecParametersToContext;
  late final int Function(Pointer<Void>, Pointer<Void>) avcodecParametersFromContext;
  late final int Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Void>>) avcodecOpen2;
  late final int Function(Pointer<Void>, Pointer<Void>) avcodecSendPacket;
  late final int Function(Pointer<Void>, Pointer<Void>) avcodecReceiveFrame;
  late final int Function(Pointer<Void>, Pointer<Void>) avcodecSendFrame;
  late final int Function(Pointer<Void>, Pointer<Void>) avcodecReceivePacket;
  late final void Function(Pointer<Void>) avcodecFlushBuffers;
  late final void Function(Pointer<Pointer<Void>>) avcodecFreeContext;
  late final Pointer<Void> Function() avPacketAlloc;
  late final void Function(Pointer<Pointer<Void>>) avPacketFree;
  late final void Function(Pointer<Void>) avPacketUnref;
  late final void Function(Pointer<Void>, AVRational, AVRational) avPacketRescaleTs;
  late final Pointer<Void> Function() avcodecGetClass;

  late final Pointer<Void> Function(int, int, int, int, int, int, int, Pointer<Void>, Pointer<Void>, Pointer<Double>)
  swsGetContext;
  late final int Function(
    Pointer<Void>,
    Pointer<Pointer<Uint8>>,
    Pointer<Int32>,
    int,
    int,
    Pointer<Pointer<Uint8>>,
    Pointer<Int32>,
  )
  swsScale;
  late final void Function(Pointer<Void>) swsFreeContext;
  late final int Function(Pointer<Void>, Pointer<Int32>, int, Pointer<Int32>, int, int, int, int)
  swsSetColorspaceDetails;
  late final Pointer<Int32> Function(int) swsGetCoefficients;

  late final int Function(Pointer<Pointer<Void>>, Pointer<Void>, int, int, Pointer<Void>, int, int, int, Pointer<Void>)
  swrAllocSetOpts2;
  late final int Function(Pointer<Void>) swrInit;
  late final int Function(Pointer<Void>, Pointer<Pointer<Uint8>>, int, Pointer<Pointer<Uint8>>, int) swrConvert;
  late final void Function(Pointer<Pointer<Void>>) swrFree;

  void _bind() {
    final u = _avutil;
    final c = _avcodec;
    final f = _avformat;
    avutilVersion = u.lookupFunction<Uint32 Function(), int Function()>('avutil_version');
    avcodecVersion = c.lookupFunction<Uint32 Function(), int Function()>('avcodec_version');
    avformatVersion = f.lookupFunction<Uint32 Function(), int Function()>('avformat_version');
    avLogSetLevel = u.lookupFunction<Void Function(Int32), void Function(int)>('av_log_set_level');
    avStrerror = u.lookupFunction<Int32 Function(Int32, Pointer<Utf8>, Size), int Function(int, Pointer<Utf8>, int)>(
      'av_strerror',
    );
    avFrameAlloc = u.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('av_frame_alloc');
    avFrameFree = u.lookupFunction<Void Function(Pointer<Pointer<Void>>), void Function(Pointer<Pointer<Void>>)>(
      'av_frame_free',
    );
    avFrameUnref = u.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('av_frame_unref');
    avFrameGetBuffer = u.lookupFunction<Int32 Function(Pointer<Void>, Int32), int Function(Pointer<Void>, int)>(
      'av_frame_get_buffer',
    );
    avFrameMakeWritable = u.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'av_frame_make_writable',
    );
    avFrameGetSideData = u
        .lookupFunction<Pointer<Void> Function(Pointer<Void>, Int32), Pointer<Void> Function(Pointer<Void>, int)>(
          'av_frame_get_side_data',
        );
    avDisplayRotationGet = u.lookupFunction<Double Function(Pointer<Int32>), double Function(Pointer<Int32>)>(
      'av_display_rotation_get',
    );
    avOptSet = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, Int32),
          int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>, int)
        >('av_opt_set');
    avOptSetInt = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int64, Int32),
          int Function(Pointer<Void>, Pointer<Utf8>, int, int)
        >('av_opt_set_int');
    avOptSetQ = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, AVRational, Int32),
          int Function(Pointer<Void>, Pointer<Utf8>, AVRational, int)
        >('av_opt_set_q');
    avOptSetImageSize = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Int32, Int32),
          int Function(Pointer<Void>, Pointer<Utf8>, int, int, int)
        >('av_opt_set_image_size');
    avOptSetPixelFmt = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Int32),
          int Function(Pointer<Void>, Pointer<Utf8>, int, int)
        >('av_opt_set_pixel_fmt');
    avOptSetChlayout = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>, Int32),
          int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>, int)
        >('av_opt_set_chlayout');
    avOptGetInt = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Pointer<Int64>),
          int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Int64>)
        >('av_opt_get_int');
    avOptGetImageSize = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Pointer<Int32>, Pointer<Int32>),
          int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Int32>, Pointer<Int32>)
        >('av_opt_get_image_size');
    avOptGetPixelFmt = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Pointer<Int32>),
          int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Int32>)
        >('av_opt_get_pixel_fmt');
    avOptGetQ = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Pointer<AVRational>),
          int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<AVRational>)
        >('av_opt_get_q');
    avOptGetChlayout = u
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int32, Pointer<Void>),
          int Function(Pointer<Void>, Pointer<Utf8>, int, Pointer<Void>)
        >('av_opt_get_chlayout');
    avOptNext = u
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>, Pointer<Void>),
          Pointer<Void> Function(Pointer<Void>, Pointer<Void>)
        >('av_opt_next');
    avChannelLayoutDefault = u.lookupFunction<Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>(
      'av_channel_layout_default',
    );
    avChannelLayoutUninit = u.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'av_channel_layout_uninit',
    );
    avDictSet = u
        .lookupFunction<
          Int32 Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Pointer<Utf8>, Int32),
          int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Pointer<Utf8>, int)
        >('av_dict_set');
    avDictFree = u.lookupFunction<Void Function(Pointer<Pointer<Void>>), void Function(Pointer<Pointer<Void>>)>(
      'av_dict_free',
    );
    avMalloc = u.lookupFunction<Pointer<Void> Function(Size), Pointer<Void> Function(int)>('av_malloc');
    avFree = u.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('av_free');

    avformatOpenInput = f
        .lookupFunction<
          Int32 Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Pointer<Void>, Pointer<Pointer<Void>>),
          int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Pointer<Void>, Pointer<Pointer<Void>>)
        >('avformat_open_input');
    try {
      avformatIndexEntryAt = f
          .lookupFunction<
            Pointer<Void> Function(Pointer<Void>, Int64, Int32),
            Pointer<Void> Function(Pointer<Void>, int, int)
          >('avformat_index_get_entry_from_timestamp');
    } on ArgumentError {
      avformatIndexEntryAt = null;
    }
    avformatFindStreamInfo = f
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
          int Function(Pointer<Void>, Pointer<Pointer<Void>>)
        >('avformat_find_stream_info');
    avFindBestStream = f
        .lookupFunction<
          Int32 Function(Pointer<Void>, Int32, Int32, Int32, Pointer<Pointer<Void>>, Int32),
          int Function(Pointer<Void>, int, int, int, Pointer<Pointer<Void>>, int)
        >('av_find_best_stream');
    avReadFrame = f
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'av_read_frame',
        );
    avSeekFrame = f
        .lookupFunction<Int32 Function(Pointer<Void>, Int32, Int64, Int32), int Function(Pointer<Void>, int, int, int)>(
          'av_seek_frame',
        );
    avformatCloseInput = f.lookupFunction<Void Function(Pointer<Pointer<Void>>), void Function(Pointer<Pointer<Void>>)>(
      'avformat_close_input',
    );
    avformatAllocOutputContext2 = f
        .lookupFunction<
          Int32 Function(Pointer<Pointer<Void>>, Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>),
          int Function(Pointer<Pointer<Void>>, Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>)
        >('avformat_alloc_output_context2');
    avformatNewStream = f
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>, Pointer<Void>),
          Pointer<Void> Function(Pointer<Void>, Pointer<Void>)
        >('avformat_new_stream');
    avioOpen = f
        .lookupFunction<
          Int32 Function(Pointer<Pointer<Void>>, Pointer<Utf8>, Int32),
          int Function(Pointer<Pointer<Void>>, Pointer<Utf8>, int)
        >('avio_open');
    avioClosep = f.lookupFunction<Int32 Function(Pointer<Pointer<Void>>), int Function(Pointer<Pointer<Void>>)>(
      'avio_closep',
    );
    avformatWriteHeader = f
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
          int Function(Pointer<Void>, Pointer<Pointer<Void>>)
        >('avformat_write_header');
    avInterleavedWriteFrame = f
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'av_interleaved_write_frame',
        );
    avWriteTrailer = f.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('av_write_trailer');
    avformatFreeContext = f.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'avformat_free_context',
    );

    avcodecFindDecoder = c.lookupFunction<Pointer<Void> Function(Int32), Pointer<Void> Function(int)>(
      'avcodec_find_decoder',
    );
    avcodecFindEncoder = c.lookupFunction<Pointer<Void> Function(Int32), Pointer<Void> Function(int)>(
      'avcodec_find_encoder',
    );
    avcodecFindEncoderByName = c
        .lookupFunction<Pointer<Void> Function(Pointer<Utf8>), Pointer<Void> Function(Pointer<Utf8>)>(
          'avcodec_find_encoder_by_name',
        );
    avcodecAllocContext3 = c
        .lookupFunction<Pointer<Void> Function(Pointer<Void>), Pointer<Void> Function(Pointer<Void>)>(
          'avcodec_alloc_context3',
        );
    avcodecParametersToContext = c
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'avcodec_parameters_to_context',
        );
    avcodecParametersFromContext = c
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'avcodec_parameters_from_context',
        );
    avcodecOpen2 = c
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Void>>),
          int Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Void>>)
        >('avcodec_open2');
    avcodecSendPacket = c
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'avcodec_send_packet',
        );
    avcodecReceiveFrame = c
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'avcodec_receive_frame',
        );
    avcodecSendFrame = c
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'avcodec_send_frame',
        );
    avcodecReceivePacket = c
        .lookupFunction<Int32 Function(Pointer<Void>, Pointer<Void>), int Function(Pointer<Void>, Pointer<Void>)>(
          'avcodec_receive_packet',
        );
    avcodecFlushBuffers = c.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'avcodec_flush_buffers',
    );
    avcodecFreeContext = c.lookupFunction<Void Function(Pointer<Pointer<Void>>), void Function(Pointer<Pointer<Void>>)>(
      'avcodec_free_context',
    );
    avPacketAlloc = c.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('av_packet_alloc');
    avPacketFree = c.lookupFunction<Void Function(Pointer<Pointer<Void>>), void Function(Pointer<Pointer<Void>>)>(
      'av_packet_free',
    );
    avPacketUnref = c.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('av_packet_unref');
    avPacketRescaleTs = c
        .lookupFunction<
          Void Function(Pointer<Void>, AVRational, AVRational),
          void Function(Pointer<Void>, AVRational, AVRational)
        >('av_packet_rescale_ts');
    avcodecGetClass = c.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('avcodec_get_class');

    swsGetContext = _swscale
        .lookupFunction<
          Pointer<Void> Function(
            Int32,
            Int32,
            Int32,
            Int32,
            Int32,
            Int32,
            Int32,
            Pointer<Void>,
            Pointer<Void>,
            Pointer<Double>,
          ),
          Pointer<Void> Function(int, int, int, int, int, int, int, Pointer<Void>, Pointer<Void>, Pointer<Double>)
        >('sws_getContext');
    swsScale = _swscale
        .lookupFunction<
          Int32 Function(
            Pointer<Void>,
            Pointer<Pointer<Uint8>>,
            Pointer<Int32>,
            Int32,
            Int32,
            Pointer<Pointer<Uint8>>,
            Pointer<Int32>,
          ),
          int Function(
            Pointer<Void>,
            Pointer<Pointer<Uint8>>,
            Pointer<Int32>,
            int,
            int,
            Pointer<Pointer<Uint8>>,
            Pointer<Int32>,
          )
        >('sws_scale');
    swsFreeContext = _swscale.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>(
      'sws_freeContext',
    );
    swsSetColorspaceDetails = _swscale
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Int32>, Int32, Pointer<Int32>, Int32, Int32, Int32, Int32),
          int Function(Pointer<Void>, Pointer<Int32>, int, Pointer<Int32>, int, int, int, int)
        >('sws_setColorspaceDetails');
    swsGetCoefficients = _swscale.lookupFunction<Pointer<Int32> Function(Int32), Pointer<Int32> Function(int)>(
      'sws_getCoefficients',
    );

    swrAllocSetOpts2 = _swresample
        .lookupFunction<
          Int32 Function(
            Pointer<Pointer<Void>>,
            Pointer<Void>,
            Int32,
            Int32,
            Pointer<Void>,
            Int32,
            Int32,
            Int32,
            Pointer<Void>,
          ),
          int Function(Pointer<Pointer<Void>>, Pointer<Void>, int, int, Pointer<Void>, int, int, int, Pointer<Void>)
        >('swr_alloc_set_opts2');
    swrInit = _swresample.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('swr_init');
    swrConvert = _swresample
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Pointer<Uint8>>, Int32, Pointer<Pointer<Uint8>>, Int32),
          int Function(Pointer<Void>, Pointer<Pointer<Uint8>>, int, Pointer<Pointer<Uint8>>, int)
        >('swr_convert');
    swrFree = _swresample.lookupFunction<Void Function(Pointer<Pointer<Void>>), void Function(Pointer<Pointer<Void>>)>(
      'swr_free',
    );
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  String errorText(int code) {
    final buf = calloc<Uint8>(256);
    try {
      avStrerror(code, buf.cast(), 256);
      return buf.cast<Utf8>().toDartString();
    } finally {
      calloc.free(buf);
    }
  }

  /// Throws [FFmpegException] for negative return codes.
  int check(int code, String what) {
    if (code < 0) throw FFmpegException('$what: ${errorText(code)}', code);
    return code;
  }

  int optInt(Pointer<Void> obj, String name) => using((a) {
    final out = a<Int64>();
    final n = name.toNativeUtf8(allocator: a);
    return avOptGetInt(obj, n, 0, out) < 0 ? 0 : out.value;
  });

  void setOpt(Pointer<Void> obj, String name, String value, {bool children = false}) => using((a) {
    avOptSet(obj, name.toNativeUtf8(allocator: a), value.toNativeUtf8(allocator: a), children ? 1 : 0);
  });

  void setOptInt(Pointer<Void> obj, String name, int value, {bool children = false}) => using((a) {
    avOptSetInt(obj, name.toNativeUtf8(allocator: a), value, children ? 1 : 0);
  });

  bool get isFFmpeg7OrLater => avcodecVersion() >> 16 >= 61;

  int get eagain => -(Platform.isMacOS ? 35 : 11);
}

/// `{num, den}` passed by value.
final class AVRational extends Struct {
  @Int32()
  external int num;
  @Int32()
  external int den;

  static AVRational of(int num, int den) {
    final r = Struct.create<AVRational>();
    r.num = num;
    r.den = den;
    return r;
  }
}

class FFmpegException implements Exception {
  const FFmpegException(this.message, [this.code = 0]);

  final String message;
  final int code;

  @override
  String toString() => message;
}

/// Constants that have not changed in any supported version.
abstract final class FF {
  static const mediaVideo = 0;
  static const mediaAudio = 1;
  static const pixYuv420p = 0;
  static const pixRgba = 26;
  static const sampleS16 = 1;
  static const sampleFlt = 3;
  static const sampleFltp = 8;
  static const codecH264 = 27;
  static const codecMpeg4 = 12;
  static const codecHevc = 173;
  static const codecAac = 0x15002;
  static const seekBackward = 1;

  /// `AV_DISPOSITION_ATTACHED_PIC`: a stream that is one picture, such as
  /// the cover art of an MP3.
  static const dispositionAttachedPic = 0x400;

  /// `AVDiscard`: what a decoder or demuxer may drop.
  static const discardNonKey = 32;
  static const discardAll = 48;
  static const averrorEof = -0x20464F45;
  static const noPts = -0x8000000000000000;
  static const frameDisplayMatrix = 6;
  static const avioWrite = 2;
  static const fmtNoFile = 0x1;
  static const fmtGlobalHeader = 0x40;
  static const swsBilinear = 2;
  static const swsBicubic = 4;
  static const swsArea = 0x20;
  static const swsAccurateRnd = 0x40000;
  static const swsFullChrH = 0x2000;
  static const csItu709 = 1;
  static const csItu601 = 5;
  static const csBt2020 = 9;
}

/// Field offsets for the loaded build.
final class FFLayout {
  FFLayout._({
    required this.formatStreams,
    required this.formatNbStreams,
    required this.formatDuration,
    required this.formatOFormat,
    required this.formatPb,
    required this.streamCodecpar,
    required this.streamTimeBase,
    required this.streamDuration,
    required this.streamAvgFrameRate,
    required this.streamDiscard,
    required this.streamDisposition,
    required this.streamIndex,
    required this.ctxTimeBase,
    required this.ctxFramerate,
    required this.ctxWidth,
    required this.ctxPixFmt,
    required this.ctxSampleRate,
    required this.ctxSampleFmt,
    required this.ctxChLayout,
    required this.ctxFrameSize,
  });

  // AVFormatContext
  final int formatStreams;
  final int formatNbStreams;
  final int formatDuration;
  final int formatOFormat;
  final int formatPb;

  // AVStream
  final int streamIndex;
  final int streamCodecpar;
  final int streamTimeBase;
  final int streamDuration;
  final int streamAvgFrameRate;

  /// `AVStream.discard`: set to [FF.discardAll] so the demuxer skips a stream.
  final int streamDiscard;

  /// `AVStream.disposition` flags (see [FF.dispositionAttachedPic]).
  final int streamDisposition;

  // AVCodecContext
  final int ctxTimeBase;
  final int? ctxFramerate;
  final int ctxWidth;
  final int ctxPixFmt;
  final int ctxSampleRate;
  final int ctxSampleFmt;
  final int ctxChLayout;
  final int ctxFrameSize;

  // AVFrame (unchanged since FFmpeg 4)
  static const frameData = 0;
  static const frameLinesize = 64;
  static const frameWidth = 104;
  static const frameHeight = 108;
  static const frameNbSamples = 112;
  static const frameFormat = 116;
  static const framePts = 136;

  // AVPacket
  static const packetPts = 8;
  static const packetDts = 16;
  static const packetData = 24;
  static const packetSize = 32;
  static const packetStreamIndex = 36;
  static const packetFlags = 40;
  static const packetDuration = 64;

  // AVCodec
  static const codecType = 16;
  static const codecId = 20;

  // AVOutputFormat
  static const outputFormatFlags = 44;

  // AVIndexEntry: pos, timestamp, flags and size, min_distance.
  static const indexEntryTimestamp = 8;

  // AVFrameSideData
  static const sideDataData = 8;

  static FFLayout _probe(FFmpeg ff) {
    Map<String, int> offsets(Pointer<Void> cls) {
      final obj = calloc<Pointer<Void>>()..value = cls;
      final out = <String, int>{};
      try {
        var o = ff.avOptNext(obj.cast(), nullptr);
        while (o != nullptr) {
          final p = o.cast<Uint8>();
          final name = p.cast<Pointer<Utf8>>().value.toDartString();
          final offset = (p + 16).cast<Int32>().value;
          if (offset > 0) out.putIfAbsent(name, () => offset);
          o = ff.avOptNext(obj.cast(), o);
        }
      } finally {
        calloc.free(obj);
      }
      return out;
    }

    final formatClass = ff._avformat.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
      'avformat_get_class',
    )();
    final fmt = offsets(formatClass);
    final ctx = offsets(ff.avcodecGetClass());
    Pointer<Void> Function()? streamClass;
    try {
      streamClass = ff._avformat.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
        'av_stream_get_class',
      );
    } on ArgumentError {
      streamClass = null;
    }
    final stream = streamClass == null ? const <String, int>{} : offsets(streamClass());

    int need(Map<String, int> m, String name) => m[name] ?? (throw StateError('FFmpeg option $name not found'));

    // AVFormatContext: ... url, start_time, duration, bit_rate, packet_size.
    final packetSize = need(fmt, 'packetsize');
    // AVStream: (av_class,) index, id, codecpar, priv_data, time_base,
    // start_time, duration, nb_frames, disposition, discard,
    // sample_aspect_ratio, metadata, avg_frame_rate.
    final disposition = stream['disposition'] ?? 56;
    final timeBase = need(ctx, 'time_base');
    final pktTimebase = ctx['pkt_timebase'];
    final delay = ctx['delay'];
    final sampleRate = need(ctx, 'ar');
    final layout = FFLayout._(
      formatStreams: 48,
      formatNbStreams: 44,
      formatDuration: packetSize - 16,
      formatOFormat: 16,
      formatPb: 32,
      streamIndex: disposition - 56,
      streamCodecpar: disposition - 48,
      streamTimeBase: disposition - 32,
      streamDuration: disposition - 16,
      streamAvgFrameRate: disposition + 24,
      streamDiscard: stream['discard'] ?? disposition + 4,
      streamDisposition: disposition,
      ctxTimeBase: timeBase,
      // FFmpeg 7+: time_base, pkt_timebase, framerate, delay are adjacent.
      ctxFramerate: pktTimebase != null && pktTimebase == timeBase + 8 && delay == pktTimebase + 16
          ? pktTimebase + 8
          : null,
      ctxWidth: need(ctx, 'video_size'),
      ctxPixFmt: need(ctx, 'pixel_format'),
      ctxSampleRate: sampleRate,
      // channels (FFmpeg 6) sits between sample_rate and sample_fmt.
      ctxSampleFmt: (ctx['ac'] ?? sampleRate) + 4,
      ctxChLayout: need(ctx, 'ch_layout'),
      ctxFrameSize: need(ctx, 'frame_size'),
    );
    if (layout.streamIndex < 0 || layout.formatDuration < 56) {
      throw StateError('Unsupported FFmpeg layout');
    }
    return layout;
  }
}

/// Reads and writes struct fields by byte offset.
extension FFPointer on Pointer<Void> {
  Pointer<Uint8> get _b => cast<Uint8>();
  int i32(int offset) => (_b + offset).cast<Int32>().value;
  void setI32(int offset, int v) => (_b + offset).cast<Int32>().value = v;
  int u32(int offset) => (_b + offset).cast<Uint32>().value;
  int i64(int offset) => (_b + offset).cast<Int64>().value;
  void setI64(int offset, int v) => (_b + offset).cast<Int64>().value = v;
  Pointer<Void> ptr(int offset) => (_b + offset).cast<Pointer<Void>>().value;
  Pointer<Pointer<Void>> ptrAt(int offset) => (_b + offset).cast<Pointer<Void>>();
  Pointer<Void> at(int offset) => (_b + offset).cast<Void>();
  (int, int) rational(int offset) => (i32(offset), i32(offset + 4));
  void setRational(int offset, int num, int den) {
    setI32(offset, num);
    setI32(offset + 4, den);
  }
}
