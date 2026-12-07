import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../analysis.dart';
import '../compositor/compositor.dart';
import '../compositor/flutter_preview.dart';
import '../core/core.dart';
import '../generation.dart';
import '../system_info_io.dart';
import '../unsupported_engine.dart';
import '../video_engine.dart';
import 'desktop_analysis.dart';
import 'desktop_export.dart';
import 'desktop_generation.dart';
import 'desktop_sources.dart';
import 'desktop_speech.dart';
import 'ffmpeg.dart';
import 'media_reader.dart';
import 'media_worker.dart';
import 'pcm_input.dart';
import 'pcm_output.dart';
import 'sd_runtime.dart';

/// Windows, macOS and Linux: FFmpeg over FFI for decoding and encoding, the
/// Flutter compositor (GPU shader) for previews and exports.
///
/// On-device AI (faces, background removal, captions), text-to-speech and
/// voice-over recording are Android-only for now; those calls fail with a
/// clear message, as on [UnsupportedVideoEngine].
class DesktopVideoEngine extends UnsupportedVideoEngine {
  DesktopVideoEngine._();

  /// The engine, or null when FFmpeg cannot be loaded (see [FFmpeg.loadError]).
  static DesktopVideoEngine? create() => FFmpeg.instanceOrNull == null ? null : DesktopVideoEngine._();

  Future<MediaWorker>? _worker;
  Future<MediaWorker>? _previewWorker;
  Future<FrameCompositor>? _compositor;
  final Map<String, Future<MediaInfo>> _probes = {};
  final Map<String, Future<MediaInfo>> _previewProbes = {};
  final Map<String, MediaInfo> _known = {};

  /// Background media work: probes, thumbnails, waveforms, exports, proxies.
  Future<MediaWorker> get worker => _worker ??= MediaWorker.spawn();

  /// Decoding for previews alone, so playback never waits behind background
  /// work (a page of thumbnails, a waveform, a proxy being made).
  Future<MediaWorker> get previewWorker => _previewWorker ??= MediaWorker.spawn();

  Future<FrameCompositor> get compositor => _compositor ??= FrameCompositor.load();

  @override
  String get name => 'FFmpeg ${FFmpeg.instance.avcodecVersion() >> 16} (desktop)';

  @override
  bool get canPreview => true;

  @override
  bool get canExport => true;

  Future<MediaInfo> _info(String path) => _probeOn(worker, _probes, path);

  /// Previews probe on their own worker, unless the file is already known.
  Future<MediaInfo> _previewInfo(String path) => _probeOn(previewWorker, _previewProbes, path);

  Future<MediaInfo> _probeOn(Future<MediaWorker> worker, Map<String, Future<MediaInfo>> pending, String path) {
    final known = _known[path];
    if (known != null) return Future.value(known);
    return pending[path] ??= worker
        .then((w) => w.probe(path))
        .then(
          (info) => _known[path] = info,
          onError: (Object e, StackTrace s) {
            pending.remove(path);
            Error.throwWithStackTrace(e, s);
          },
        );
  }

  Future<Directory> _appDir(String name) async {
    final dir = Directory('${(await getApplicationSupportDirectory()).path}${Platform.pathSeparator}$name');
    await dir.create(recursive: true);
    return dir;
  }

  static const _video = ['mp4', 'mov', 'm4v', 'mkv', 'webm', 'avi', 'mts', 'm2ts', '3gp'];
  static const _image = ['jpg', 'jpeg', 'png', 'webp', 'gif', 'bmp', 'heic', 'tif', 'tiff'];
  static const _audio = ['mp3', 'm4a', 'aac', 'wav', 'flac', 'ogg', 'opus', 'wma'];

  /// File dialog filters for [request]. Windows and Linux dialogs show one
  /// filter at a time, starting with the first, so when several kinds are
  /// asked for, a filter with all of them comes first.
  @visibleForTesting
  static List<XTypeGroup> typeGroupsFor(MediaPickRequest request) {
    final kinds = [
      if (request.video) const XTypeGroup(label: 'Videos', extensions: _video),
      if (request.image) const XTypeGroup(label: 'Pictures', extensions: _image),
      if (request.audio) const XTypeGroup(label: 'Audio', extensions: _audio),
    ];
    if (kinds.length < 2) return kinds;
    final names = kinds.map((k) => k.label!.toLowerCase()).join(' and ');
    return [
      XTypeGroup(
        label: kinds.length == 3 ? 'All media' : '${names[0].toUpperCase()}${names.substring(1)}',
        extensions: [for (final k in kinds) ...?k.extensions],
      ),
      ...kinds,
    ];
  }

  @override
  Future<List<String>> pickMedia(MediaPickRequest request) async {
    final groups = typeGroupsFor(request);
    final files = request.multiple
        ? await openFiles(acceptedTypeGroups: groups)
        : [?await openFile(acceptedTypeGroups: groups)];
    return [for (final f in files) Uri.file(f.path).toString()];
  }

  @override
  Future<MediaProbe> probe(String uri) async {
    final path = pathOfUri(uri);
    final MediaInfo info;
    try {
      info = await _info(path);
    } on Object catch (e) {
      throw VideoEngineException('Cannot read ${path.split(Platform.pathSeparator).last}: $e');
    }
    final ext = path.split('.').last.toLowerCase();
    return MediaProbe(
      kind: info.isStill
          ? MediaKind.image
          : info.hasVideo
          ? MediaKind.video
          : MediaKind.audio,
      name: path.split(RegExp(r'[\\/]')).last,
      mimeType: _mime(ext),
      sizeBytes: await File(path).length(),
      durationUs: info.durationUs,
      width: info.width,
      height: info.height,
      rotation: info.rotation,
      frameRate: info.frameRate,
      hasAudio: info.hasAudio,
      hasVideo: info.hasVideo,
      colorTransfer: info.colorTransfer,
    );
  }

  static String? _mime(String ext) => switch (ext) {
    'mp4' || 'm4v' => 'video/mp4',
    'mov' => 'video/quicktime',
    'webm' => 'video/webm',
    'mkv' => 'video/x-matroska',
    'jpg' || 'jpeg' => 'image/jpeg',
    'png' => 'image/png',
    'webp' => 'image/webp',
    'gif' => 'image/gif',
    'mp3' => 'audio/mpeg',
    'm4a' || 'aac' => 'audio/mp4',
    'wav' => 'audio/wav',
    'flac' => 'audio/flac',
    'ogg' || 'opus' => 'audio/ogg',
    _ => null,
  };

  @override
  Future<Uint8List?> thumbnail(String uri, int timeUs, {int maxSize = 160}) async {
    try {
      return await (await worker).thumbnail(pathOfUri(uri), timeUs, maxSize);
    } on Object {
      return null;
    }
  }

  @override
  Future<Uint8List?> waveform(String uri, {int peaksPerSecond = 50}) async {
    try {
      return await (await worker).waveform(pathOfUri(uri), peaksPerSecond);
    } on Object {
      return null;
    }
  }

  @override
  Future<PreviewSession> createPreview() async {
    final w = await previewWorker;
    return FlutterPreviewSession(
      DesktopSourceLoader(w, _previewInfo),
      await compositor,
      audio: DesktopPreviewAudio.create(w),
    );
  }

  @override
  Future<ExportJob> export(RenderPlan plan, ExportSettings settings) async {
    final out = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}jve_exports');
    await out.create(recursive: true);
    final w = await worker;
    final job = DesktopExportJob(w, await compositor, DesktopSourceLoader(w, _info), plan, settings, out.path);
    job.start();
    return job;
  }

  @override
  Future<({String uri, int width, int height})> extractFrame(String uri, int timeUs, {int maxSide = 1920}) async {
    final dir = await _appDir('jve_media');
    final path =
        '${dir.path}${Platform.pathSeparator}frame_${uri.hashCode.toUnsigned(32).toRadixString(16)}_$timeUs.png';
    final (w, h) = await (await worker).extractFrame(pathOfUri(uri), timeUs, maxSide, path);
    return (uri: Uri.file(path).toString(), width: w, height: h);
  }

  @override
  Future<ExportJob> reverse(
    String uri, {
    required int startUs,
    required int endUs,
    int frameRate = 30,
    int maxShortSide = 1080,
  }) async {
    final dir = await _appDir('jve_media');
    final path =
        '${dir.path}${Platform.pathSeparator}reversed_${uri.hashCode.toUnsigned(32).toRadixString(16)}_${startUs}_$endUs.mp4';
    final w = await worker;
    return WorkerJob(
      (progress) => w.reverse(pathOfUri(uri), startUs, endUs, frameRate, maxShortSide, path, onProgress: progress),
      path,
    );
  }

  @override
  Future<ExportJob> makeProxy(String uri, {int shortSide = 540}) async {
    final dir = await _appDir('jve_proxies');
    final path =
        '${dir.path}${Platform.pathSeparator}proxy_${uri.hashCode.toUnsigned(32).toRadixString(16)}_$shortSide.mp4';
    if (File(path).existsSync()) return WorkerJob((_) async {}, path);
    final w = await worker;
    return WorkerJob((progress) => w.transcode(pathOfUri(uri), path, shortSide, onProgress: progress), path);
  }

  @override
  Future<({String uri, String name})?> importFile({
    required String directory,
    List<String> extensions = const [],
  }) async {
    final file = await openFile(
      acceptedTypeGroups: [if (extensions.isNotEmpty) XTypeGroup(label: 'Files', extensions: extensions)],
    );
    if (file == null) return null;
    final name = file.name;
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    if (extensions.isNotEmpty && !extensions.map((e) => e.toLowerCase()).contains(ext)) {
      throw VideoEngineException('Expected a .${extensions.join(' / .')} file');
    }
    final dir = await _appDir(directory);
    var target = File('${dir.path}${Platform.pathSeparator}$name');
    var n = 1;
    while (target.existsSync()) {
      target = File(
        '${dir.path}${Platform.pathSeparator}${name.substring(0, name.length - ext.length - 1)}_${n++}.$ext',
      );
    }
    await File(file.path).copy(target.path);
    return (
      uri: Uri.file(target.path).toString(),
      name: name.contains('.') ? name.substring(0, name.lastIndexOf('.')) : name,
    );
  }

  @override
  Future<int> copyToFile(String uri, String path) async {
    final copy = await File(pathOfUri(uri)).copy(path);
    return copy.length();
  }

  /// The user's Videos (Movies) or Pictures folder, in a "Just Video Editor"
  /// subfolder.
  static Directory _userFolder(String kind) {
    final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? Directory.systemTemp.path;
    final name = switch (kind) {
      'videos' => Platform.isMacOS ? 'Movies' : 'Videos',
      'pictures' => 'Pictures',
      _ => 'Downloads',
    };
    return Directory('$home${Platform.pathSeparator}$name${Platform.pathSeparator}Just Video Editor')
      ..createSync(recursive: true);
  }

  @override
  Future<String> saveToGallery(String path, {required String displayName}) async {
    final ext = path.split('.').last;
    final dir = _userFolder(ext == 'gif' ? 'pictures' : 'videos');
    final target = File('${dir.path}${Platform.pathSeparator}$displayName.$ext');
    await File(path).copy(target.path);
    return Uri.file(target.path).toString();
  }

  @override
  Future<String> saveToDownloads(String path, {required String displayName, required String mimeType}) async {
    final target = File('${_userFolder('downloads').path}${Platform.pathSeparator}$displayName');
    await File(path).copy(target.path);
    return Uri.file(target.path).toString();
  }

  // ---------------------------------------------------------------------------
  // Analysis, speech and recording
  // ---------------------------------------------------------------------------

  @override
  Future<AnalysisJob<List<int>>> detectScenes(
    String uri, {
    required int startUs,
    required int endUs,
    double sensitivity = 0.5,
  }) => IsolateAnalysisJob.start(detectScenesTask, (pathOfUri(uri), startUs, endUs, sensitivity));

  @override
  Future<AnalysisJob<List<FramePoint>>> trackRegion(
    String uri, {
    required int startUs,
    required int endUs,
    required double x,
    required double y,
    required double w,
    required double h,
    double fps = 15,
  }) => IsolateAnalysisJob.start(trackRegionTask, (pathOfUri(uri), startUs, endUs, x, y, w, h, fps));

  @override
  Future<AnalysisJob<Transcript>> transcribe(
    String uri, {
    required int startUs,
    required int endUs,
    String? language,
  }) async {
    if (!Platform.isWindows) {
      throw const VideoEngineException(
        'Auto captions on this computer are not available yet (Windows and Android only)',
      );
    }
    final dir = Directory.systemTemp.createTempSync('jve_speech');
    final wav = '${dir.path}${Platform.pathSeparator}speech.wav';
    final job = _CaptionJob();
    unawaited(() async {
      try {
        final duration = await (await worker).speechWav(pathOfUri(uri), startUs, endUs, wav);
        job.progress.value = 0.05;
        final segments = await DesktopSpeech.recognize(
          wav,
          duration,
          language: language,
          onProgress: (p) => job.progress.value = 0.05 + 0.95 * p,
          cancel: job.cancelSignal,
        );
        job.complete(
          Transcript([
            for (final s in segments)
              CaptionSegment(startUs: startUs + s.startUs, endUs: startUs + s.endUs, text: s.text),
          ], onDevice: true),
        );
      } on Object catch (e) {
        job.fail(e);
      } finally {
        dir.deleteSync(recursive: true);
      }
    }());
    return job;
  }

  @override
  Future<bool> requestMicrophone() async => true;

  @override
  Future<List<SpeechVoice>> speechVoices() => DesktopSpeech.voices();

  @override
  Future<({String uri, int durationUs})> synthesizeSpeech(
    String text, {
    String? voice,
    String? language,
    double rate = 1,
    double pitch = 1,
  }) async {
    final dir = await _appDir('jve_tts');
    final out = await DesktopSpeech.synthesize(
      text,
      '${dir.path}${Platform.pathSeparator}tts_${DateTime.now().millisecondsSinceEpoch}.wav',
      voice: voice,
      rate: rate,
    );
    final info = await _info(out);
    return (uri: Uri.file(out).toString(), durationUs: info.durationUs);
  }

  MicRecorder? _recorder;
  String? _recording;

  @override
  Future<void> startRecording() async {
    final dir = await _appDir('jve_voice');
    final path = '${dir.path}${Platform.pathSeparator}voice_${DateTime.now().millisecondsSinceEpoch}.wav';
    try {
      _recorder = MicRecorder.start(path);
      _recording = path;
    } on Object catch (e) {
      throw VideoEngineException('Cannot record: $e');
    }
  }

  @override
  Future<double> recordingLevel() async => _recorder?.level ?? 0;

  @override
  Future<({String uri, int durationUs})?> stopRecording() async {
    final r = _recorder;
    final path = _recording;
    _recorder = null;
    _recording = null;
    if (r == null || path == null) return null;
    final duration = r.stop();
    if (duration < 200000) {
      File(path).deleteSync();
      return null;
    }
    return (uri: Uri.file(path).toString(), durationUs: duration);
  }

  @override
  Future<void> cancelRecording() async {
    final r = _recorder;
    final path = _recording;
    _recorder = null;
    _recording = null;
    if (r != null && path != null) r.cancel(path);
  }

  // ---------------------------------------------------------------------------
  // Video generation
  // ---------------------------------------------------------------------------

  @override
  Future<GenerationSupport> generationSupport({String? runtimeDirectory, String? storageDirectory}) async {
    final memory = await systemMemory();
    final disk = storageDirectory == null ? null : await freeDiskBytes(storageDirectory);
    if (runtimeDirectory == null) {
      return GenerationSupport.unavailable(
        'The generation runtime is not downloaded',
        ramBytes: memory.total,
        freeRamBytes: memory.free,
        freeDiskBytes: disk,
      );
    }
    try {
      SdRuntime.claim(runtimeDirectory);
      // Loading initialises the graphics backends: off the UI thread.
      final (devices, version) = await Isolate.run(() {
        final sd = SdRuntime.load(runtimeDirectory);
        return (sd.devices(), sd.version);
      }, debugName: 'jve-generation-devices');
      return GenerationSupport(
        runtimeLoaded: true,
        devices: devices,
        ramBytes: memory.total,
        freeRamBytes: memory.free,
        freeDiskBytes: disk,
        runtimeVersion: version,
      );
    } on Object catch (e) {
      return GenerationSupport.unavailable(
        e.toString(),
        ramBytes: memory.total,
        freeRamBytes: memory.free,
        freeDiskBytes: disk,
      );
    }
  }

  @override
  Future<VideoGenerationJob> generateVideo(VideoGenerationRequest request) async {
    final dir = await _appDir('jve_media');
    final path = '${dir.path}${Platform.pathSeparator}generated_${DateTime.now().millisecondsSinceEpoch}.mp4';
    try {
      return DesktopGenerationJob.start(request, path);
    } on SdRuntimeException catch (e) {
      throw VideoEngineException(e.message);
    }
  }

  /// Desktop has no share sheet: shows the file in the file manager instead.
  @override
  Future<void> shareFile(String path, {required String mimeType, String? title}) async {
    if (Platform.isWindows) {
      await Process.run('explorer', ['/select,', path]);
    } else if (Platform.isMacOS) {
      await Process.run('open', ['-R', path]);
    } else {
      await Process.run('xdg-open', [File(path).parent.path]);
    }
  }
}

class _CaptionJob implements AnalysisJob<Transcript> {
  @override
  final ValueNotifier<double> progress = ValueNotifier(0);
  final Completer<Transcript> _result = Completer();
  final Completer<void> cancelSignal = Completer();

  void complete(Transcript t) {
    if (!_result.isCompleted) _result.complete(t);
  }

  void fail(Object e) {
    if (_result.isCompleted) return;
    _result.completeError(e is VideoEngineException || e is AnalysisCancelled ? e : VideoEngineException('$e'));
  }

  @override
  Future<Transcript> get result => _result.future;

  @override
  Future<void> cancel() async {
    if (!cancelSignal.isCompleted) cancelSignal.complete();
    fail(const AnalysisCancelled());
  }
}
