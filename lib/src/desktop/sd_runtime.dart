import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../generation.dart';

/// stable-diffusion.cpp (with ggml) loaded from a downloaded runtime folder.
///
/// One runtime per process: its libraries share names across builds
/// (Vulkan, CUDA), so switching to another folder needs a restart.
class SdRuntime {
  SdRuntime._(this.directory, this._lib) {
    _bind();
  }

  final String directory;
  final DynamicLibrary _lib;

  static SdRuntime? _instance;
  static String? _claimed;

  /// Records (on the main isolate, which starts every load) that this
  /// process uses the runtime in [directory]; throws if it already uses
  /// another one.
  static void claim(String directory) {
    final dir = Directory(directory).absolute.path;
    final claimed = _claimed;
    if (claimed != null && !_same(claimed, dir)) {
      throw const SdRuntimeException('Restart the app to switch to the other generation runtime');
    }
    if (!File('$dir${Platform.pathSeparator}${_name('stable-diffusion')}').existsSync()) {
      throw SdRuntimeException('No generation runtime in $dir');
    }
    _claimed = dir;
  }

  /// Loads the runtime in [directory], once per isolate (the libraries
  /// themselves load once per process). Throws [SdRuntimeException] when it
  /// cannot.
  static SdRuntime load(String directory) {
    final dir = Directory(directory).absolute.path;
    final loaded = _instance;
    if (loaded != null) {
      if (_same(loaded.directory, dir)) return loaded;
      throw const SdRuntimeException('Restart the app to switch to the other generation runtime');
    }
    final library = File('$dir${Platform.pathSeparator}${_name('stable-diffusion')}');
    if (!library.existsSync()) throw SdRuntimeException('No generation runtime in $dir');
    if (Platform.isWindows) _prependPath(dir);
    // ggml first, by full path, so the runtime links against these copies
    // whatever the system search path holds.
    DynamicLibrary? ggml;
    for (final name in ['ggml-base', 'ggml']) {
      final f = File('$dir${Platform.pathSeparator}${_name(name)}');
      if (f.existsSync()) {
        try {
          final l = DynamicLibrary.open(f.path);
          if (name == 'ggml') ggml = l;
        } on Object catch (e) {
          throw SdRuntimeException('Cannot load ${_name(name)}: $e');
        }
      }
    }
    final DynamicLibrary lib;
    try {
      lib = DynamicLibrary.open(library.path);
    } on Object catch (e) {
      throw SdRuntimeException('Cannot load the generation runtime: $e');
    }
    // Backends (CPU variants, Vulkan, CUDA) are separate libraries that ggml
    // looks for next to the executable; point it at the runtime folder, once
    // per process (registration is global).
    if (ggml != null && ggml.providesSymbol('ggml_backend_load_all_from_path')) {
      final count = ggml.lookupFunction<Size Function(), int Function()>('ggml_backend_reg_count');
      if (count() == 0) {
        final p = dir.toNativeUtf8();
        try {
          ggml.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>(
            'ggml_backend_load_all_from_path',
          )(p);
        } finally {
          calloc.free(p);
        }
      }
    }
    return _instance = SdRuntime._(dir, lib);
  }

  static bool _same(String a, String b) => Platform.isWindows ? a.toLowerCase() == b.toLowerCase() : a == b;

  static String _name(String base) => Platform.isWindows
      ? '$base.dll'
      : Platform.isMacOS
      ? 'lib$base.dylib'
      : 'lib$base.so';

  /// CUDA's own libraries (cudart, cuBLAS) sit in the runtime folder and are
  /// found through PATH when ggml loads its CUDA backend.
  static void _prependPath(String dir) {
    final k32 = DynamicLibrary.open('kernel32.dll');
    final get = k32
        .lookupFunction<
          Uint32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
          int Function(Pointer<Utf16>, Pointer<Utf16>, int)
        >('GetEnvironmentVariableW');
    final set = k32
        .lookupFunction<Int32 Function(Pointer<Utf16>, Pointer<Utf16>), int Function(Pointer<Utf16>, Pointer<Utf16>)>(
          'SetEnvironmentVariableW',
        );
    final name = 'PATH'.toNativeUtf16();
    try {
      final size = get(name, nullptr, 0);
      final buffer = calloc<Uint16>(size + 1);
      try {
        final n = get(name, buffer.cast(), size + 1);
        final current = n == 0 ? '' : buffer.cast<Utf16>().toDartString(length: n);
        if (current.toLowerCase().split(';').contains(dir.toLowerCase())) return;
        final value = (current.isEmpty ? dir : '$dir;$current').toNativeUtf16();
        try {
          set(name, value);
        } finally {
          calloc.free(value);
        }
      } finally {
        calloc.free(buffer);
      }
    } finally {
      calloc.free(name);
    }
  }

  // ---------------------------------------------------------------------------
  // Bindings
  // ---------------------------------------------------------------------------

  late final Pointer<Utf8> Function() _lastError;
  late final Pointer<Utf8> Function() _version;
  late final Pointer<Utf8> Function() _commit;
  late final int Function(Pointer<Utf8>, int) _listDevices;
  late final bool Function(Pointer<Utf8>, Pointer<Size>, Pointer<Size>) _deviceMemory;

  late final Pointer<Void> Function() ctxOptCreate;
  late final Pointer<Void> Function() vidGenOptCreate;
  late final void Function(Pointer<Void>) optFree;
  late final int Function(Pointer<Void>, Pointer<Utf8>, bool) _setBool;
  late final int Function(Pointer<Void>, Pointer<Utf8>, int) _setInt;
  late final int Function(Pointer<Void>, Pointer<Utf8>, double) _setFloat;
  late final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>) _setString;
  late final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>) _setTensor;

  late final int Function(Pointer<Void>, Pointer<Pointer<Void>>) ctxCreate;
  late final void Function(Pointer<Void>) ctxFree;
  late final int Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Void>>) generateVideo;
  late final int Function(Pointer<Void>, Pointer<Void>, int) videoFrameCount;
  late final void Function(Pointer<Void>, int) cancel;
  late final int Function(Pointer<Void>, Pointer<NativeFunction<SdProgressCallback>>, Pointer<Void>, Pointer<Void>)
  setProgressCallback;

  late final Pointer<Void> Function(int, int, Pointer<Int64>, Pointer<Void>, int) tensorCreate;
  late final void Function(Pointer<Void>) tensorFree;
  late final int Function(Pointer<Void>) tensorRank;
  late final int Function(Pointer<Void>, int) tensorDim;
  late final int Function(Pointer<Void>) tensorByteSize;
  late final Pointer<Void> Function(Pointer<Void>) tensorData;

  late final int Function(Pointer<Void>) resultImageCount;
  late final Pointer<Void> Function(Pointer<Void>, int) resultImage;
  late final Pointer<SdAudio> Function(Pointer<Void>) resultAudio;
  late final int Function(Pointer<Void>) resultFps;
  late final void Function(Pointer<Void>) resultFree;

  void _bind() {
    final l = _lib;
    _lastError = l.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('sd_get_last_error');
    _version = l.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('sd_version');
    _commit = l.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>('sd_commit');
    _listDevices = l.lookupFunction<Size Function(Pointer<Utf8>, Size), int Function(Pointer<Utf8>, int)>(
      'sd_list_devices',
    );
    _deviceMemory = l
        .lookupFunction<
          Bool Function(Pointer<Utf8>, Pointer<Size>, Pointer<Size>),
          bool Function(Pointer<Utf8>, Pointer<Size>, Pointer<Size>)
        >('sd_device_memory');

    ctxOptCreate = l.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('sd_ctx_opt_create');
    vidGenOptCreate = l.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('sd_vid_gen_opt_create');
    optFree = l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('sd_opt_free');
    _setBool = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Bool),
          int Function(Pointer<Void>, Pointer<Utf8>, bool)
        >('sd_opt_set_bool');
    _setInt = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Int64),
          int Function(Pointer<Void>, Pointer<Utf8>, int)
        >('sd_opt_set_int');
    _setFloat = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Double),
          int Function(Pointer<Void>, Pointer<Utf8>, double)
        >('sd_opt_set_float');
    _setString = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>),
          int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>)
        >('sd_opt_set_string');
    _setTensor = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>),
          int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Void>)
        >('sd_opt_set_tensor');

    ctxCreate = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Pointer<Void>>),
          int Function(Pointer<Void>, Pointer<Pointer<Void>>)
        >('sd_ctx_create');
    ctxFree = l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('sd_ctx_free');
    generateVideo = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Void>>),
          int Function(Pointer<Void>, Pointer<Void>, Pointer<Pointer<Void>>)
        >('sd_generate_video');
    videoFrameCount = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Void>, Int32),
          int Function(Pointer<Void>, Pointer<Void>, int)
        >('sd_ctx_get_video_frame_count');
    cancel = l.lookupFunction<Void Function(Pointer<Void>, Int32), void Function(Pointer<Void>, int)>(
      'sd_cancel_generation',
    );
    setProgressCallback = l
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<NativeFunction<SdProgressCallback>>, Pointer<Void>, Pointer<Void>),
          int Function(Pointer<Void>, Pointer<NativeFunction<SdProgressCallback>>, Pointer<Void>, Pointer<Void>)
        >('sd_ctx_set_progress_callback');

    tensorCreate = l
        .lookupFunction<
          Pointer<Void> Function(Int32, Size, Pointer<Int64>, Pointer<Void>, Size),
          Pointer<Void> Function(int, int, Pointer<Int64>, Pointer<Void>, int)
        >('sd_tensor_create');
    tensorFree = l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('sd_tensor_free');
    tensorRank = l.lookupFunction<Size Function(Pointer<Void>), int Function(Pointer<Void>)>('sd_tensor_rank');
    tensorDim = l.lookupFunction<Int64 Function(Pointer<Void>, Size), int Function(Pointer<Void>, int)>(
      'sd_tensor_dim',
    );
    tensorByteSize = l.lookupFunction<Size Function(Pointer<Void>), int Function(Pointer<Void>)>('sd_tensor_byte_size');
    tensorData = l.lookupFunction<Pointer<Void> Function(Pointer<Void>), Pointer<Void> Function(Pointer<Void>)>(
      'sd_tensor_data',
    );

    resultImageCount = l.lookupFunction<Size Function(Pointer<Void>), int Function(Pointer<Void>)>(
      'sd_result_get_image_count',
    );
    resultImage = l
        .lookupFunction<Pointer<Void> Function(Pointer<Void>, Size), Pointer<Void> Function(Pointer<Void>, int)>(
          'sd_result_get_image',
        );
    resultAudio = l.lookupFunction<Pointer<SdAudio> Function(Pointer<Void>), Pointer<SdAudio> Function(Pointer<Void>)>(
      'sd_result_get_audio',
    );
    resultFps = l.lookupFunction<Int32 Function(Pointer<Void>), int Function(Pointer<Void>)>('sd_result_get_fps');
    resultFree = l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('sd_result_free');
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  String get lastError {
    final p = _lastError();
    final e = p == nullptr ? '' : p.toDartString();
    return e.isEmpty ? 'Unknown error' : e;
  }

  String get version {
    final v = _version();
    final c = _commit();
    final version = v == nullptr ? '' : v.toDartString();
    final commit = c == nullptr ? '' : c.toDartString();
    return [version, commit].where((s) => s.isNotEmpty && s != 'unknown').join(' ');
  }

  /// The devices ggml can run on, with their memory.
  List<GenerationDevice> devices() {
    final size = _listDevices(nullptr, 0);
    if (size == 0) return const [];
    final buffer = calloc<Uint8>(size + 1);
    final free = calloc<Size>();
    final total = calloc<Size>();
    try {
      _listDevices(buffer.cast(), size + 1);
      final text = buffer.cast<Utf8>().toDartString();
      return [
        for (final line in text.split('\n'))
          if (line.trim().isNotEmpty)
            () {
              final tab = line.indexOf('\t');
              final name = (tab < 0 ? line : line.substring(0, tab)).trim();
              final description = tab < 0 ? '' : line.substring(tab + 1).trim();
              final n = name.toNativeUtf8();
              try {
                final ok = _deviceMemory(n, free, total);
                return GenerationDevice(
                  name: name,
                  description: description,
                  kind: GenerationDevice.kindOf(name, description),
                  freeBytes: ok ? free.value : 0,
                  totalBytes: ok ? total.value : 0,
                );
              } finally {
                calloc.free(n);
              }
            }(),
      ];
    } finally {
      calloc
        ..free(buffer)
        ..free(free)
        ..free(total);
    }
  }

  void _check(int status, String key) {
    if (status != 0) throw SdRuntimeException('Option $key: $lastError');
  }

  void setBool(Pointer<Void> opt, String key, bool value) => using((a) {
    _check(_setBool(opt, key.toNativeUtf8(allocator: a), value), key);
  });

  void setInt(Pointer<Void> opt, String key, int value) => using((a) {
    _check(_setInt(opt, key.toNativeUtf8(allocator: a), value), key);
  });

  void setFloat(Pointer<Void> opt, String key, double value) => using((a) {
    _check(_setFloat(opt, key.toNativeUtf8(allocator: a), value), key);
  });

  void setString(Pointer<Void> opt, String key, String value) => using((a) {
    _check(_setString(opt, key.toNativeUtf8(allocator: a), value.toNativeUtf8(allocator: a)), key);
  });

  /// Sets an RGB image (U8 [3, width, height]).
  void setImage(Pointer<Void> opt, String key, Uint8List rgb, int width, int height) => using((a) {
    final shape = a<Int64>(3)
      ..[0] = 3
      ..[1] = width
      ..[2] = height;
    final data = a<Uint8>(rgb.length);
    data.asTypedList(rgb.length).setAll(0, rgb);
    final tensor = tensorCreate(sdTensorU8, 3, shape, data.cast(), rgb.length);
    if (tensor == nullptr) throw SdRuntimeException('Image: $lastError');
    try {
      _check(_setTensor(opt, key.toNativeUtf8(allocator: a), tensor), key);
    } finally {
      tensorFree(tensor);
    }
  });

  static const sdTensorU8 = 1;
  static const sdTensorF32 = 4;
  static const statusCancelled = 10;
  static const cancelAll = 0;
}

typedef SdProgressCallback = Void Function(Pointer<SdGenerationProgress>, Pointer<Void>);

/// `sd_audio_t`
final class SdAudio extends Struct {
  @Uint32()
  external int sampleRate;
  external Pointer<Void> data;
}

/// `sd_generation_progress_t`
final class SdGenerationProgress extends Struct {
  external Pointer<Utf8> stage;
  external Pointer<Utf8> detail;
  external Pointer<Utf8> unit;
  @Int64()
  external int completed;
  @Int64()
  external int total;
  external Pointer<Void> stageData;
}

/// `sd_sampling_progress_t` (start of it)
final class SdSamplingProgress extends Struct {
  @Int32()
  external int samplePass;
  @Float()
  external double stepSeconds;
}

class SdRuntimeException implements Exception {
  const SdRuntimeException(this.message);

  final String message;

  @override
  String toString() => message;
}
