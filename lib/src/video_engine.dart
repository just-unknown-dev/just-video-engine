import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show Widget;

import 'analysis.dart';
import 'core/core.dart';
import 'engine_factory_io.dart' if (dart.library.js_interop) 'engine_factory_web.dart';
import 'generation.dart';

/// What the media picker should offer.
class MediaPickRequest {
  const MediaPickRequest({this.video = true, this.image = true, this.audio = false, this.multiple = true});

  static const visual = MediaPickRequest();
  static const audioOnly = MediaPickRequest(video: false, image: false, audio: true);

  /// Everything the editor imports: video, pictures and sound.
  static const all = MediaPickRequest(audio: true);

  final bool video;
  final bool image;
  final bool audio;
  final bool multiple;
}

/// Facts about a media file, as reported by the platform.
class MediaProbe {
  const MediaProbe({
    required this.kind,
    this.name,
    this.mimeType,
    this.sizeBytes = 0,
    this.durationUs = 0,
    this.width = 0,
    this.height = 0,
    this.rotation = 0,
    this.frameRate = 0,
    this.hasAudio = false,
    this.hasVideo = false,
    this.colorTransfer,
  });

  final MediaKind kind;
  final String? name;
  final String? mimeType;
  final int sizeBytes;
  final int durationUs;
  final int width;
  final int height;
  final int rotation;
  final double frameRate;
  final bool hasAudio;
  final bool hasVideo;

  /// `hlg` or `pq` for HDR video.
  final String? colorTransfer;

  MediaAsset toAsset({required String id, required String uri}) => MediaAsset(
    id: id,
    uri: uri,
    name: name ?? uri.split('/').last,
    kind: kind,
    durationUs: durationUs,
    width: width,
    height: height,
    rotation: rotation,
    frameRate: frameRate,
    hasAudio: hasAudio,
    hasVideo: hasVideo,
    sizeBytes: sizeBytes,
    mimeType: mimeType,
    colorTransfer: colorTransfer,
  );

  static MediaProbe fromMap(Map<Object?, Object?> map) => MediaProbe(
    kind: MediaKind.fromName(map['kind']),
    name: map['name'] as String?,
    mimeType: map['mimeType'] as String?,
    sizeBytes: (map['sizeBytes'] as num?)?.toInt() ?? 0,
    durationUs: (map['durationUs'] as num?)?.toInt() ?? 0,
    width: (map['width'] as num?)?.toInt() ?? 0,
    height: (map['height'] as num?)?.toInt() ?? 0,
    rotation: (map['rotation'] as num?)?.toInt() ?? 0,
    frameRate: (map['frameRate'] as num?)?.toDouble() ?? 0,
    hasAudio: map['hasAudio'] as bool? ?? false,
    hasVideo: map['hasVideo'] as bool? ?? false,
    colorTransfer: map['colorTransfer'] as String?,
  );
}

@immutable
class PreviewState {
  const PreviewState({
    this.positionUs = 0,
    this.durationUs = 0,
    this.isPlaying = false,
    this.isBuffering = false,
    this.isReady = false,
    this.width = 0,
    this.height = 0,
    this.error,
  });

  final int positionUs;
  final int durationUs;
  final bool isPlaying;
  final bool isBuffering;
  final bool isReady;
  final int width;
  final int height;
  final String? error;

  @override
  bool operator ==(Object other) =>
      other is PreviewState &&
      other.positionUs == positionUs &&
      other.durationUs == durationUs &&
      other.isPlaying == isPlaying &&
      other.isBuffering == isBuffering &&
      other.isReady == isReady &&
      other.width == width &&
      other.height == height &&
      other.error == error;

  @override
  int get hashCode => Object.hash(positionUs, durationUs, isPlaying, isBuffering, isReady, width, height, error);
}

/// A live preview rendering into a Flutter [textureId].
abstract class PreviewSession {
  /// Texture to show with `Texture(textureId: …)`, or null when the engine
  /// renders another way ([view]) or cannot render (placeholder).
  int? get textureId;

  /// The preview as a widget, for engines that composite in Flutter
  /// (desktop, web); null when [textureId] is used.
  Widget? view();

  ValueListenable<PreviewState> get state;

  /// Best estimate of the current position, advancing smoothly between
  /// engine updates while playing.
  int get estimatedPositionUs;

  Future<void> setPlan(RenderPlan plan, {int? positionUs});

  /// Applies a plan that differs from the current one only in clip
  /// transforms, without rebuilding the composition (gestures, sliders).
  Future<void> updateLive(RenderPlan plan);
  Future<void> play();
  Future<void> pause();
  Future<void> seekTo(int positionUs);

  /// Optimises seeking for continuous scrubbing.
  Future<void> setScrubbing(bool enabled);
  Future<void> dispose();
}

enum ExportCodec { h264, hevc }

class ExportSettings {
  const ExportSettings({
    required this.width,
    required this.height,
    required this.frameRate,
    required this.videoBitrate,
    this.codec = ExportCodec.h264,
    this.fileName = 'export',
    this.hdr = false,
    this.format = ExportFormat.mp4,
  });

  final int width;
  final int height;
  final double frameRate;
  final int videoBitrate;
  final ExportCodec codec;
  final String fileName;

  /// Keep HDR (10-bit HEVC with the sources' HLG/PQ transfer) instead of
  /// tone-mapping to SDR. Only when [VideoEngine.hdrExportSupported].
  final bool hdr;
  final ExportFormat format;

  Map<String, Object?> toMap() => {
    'width': width,
    'height': height,
    'frameRate': frameRate,
    'videoBitrate': videoBitrate,
    'codec': codec.name,
    'fileName': fileName,
    if (hdr) 'hdr': true,
    'format': format.name,
  };
}

/// Container of an export: video, or a looping animated GIF (no sound).
enum ExportFormat { mp4, gif }

enum ExportState { running, completed, failed, cancelled }

@immutable
class ExportStatus {
  const ExportStatus({
    required this.state,
    this.progress = 0,
    this.path,
    this.sizeBytes = 0,
    this.elapsedMs = 0,
    this.error,
  });

  final ExportState state;

  /// 0..1
  final double progress;
  final String? path;
  final int sizeBytes;
  final int elapsedMs;
  final String? error;

  bool get isDone => state != ExportState.running;
}

/// The media URI of a finished job's [ExportStatus.path]: local paths
/// (devices, desktops) become `file:` URIs; the browser engine's paths are
/// URIs already.
String mediaUriOfPath(String path) =>
    path.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path) ? Uri.file(path).toString() : path;

abstract class ExportJob {
  ValueListenable<ExportStatus> get status;

  /// Completes with the final status (completed, failed or cancelled).
  Future<ExportStatus> get done;
  Future<void> cancel();
}

class VideoEngineException implements Exception {
  const VideoEngineException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Platform rendering backend.
///
/// Android runs on Jetpack Media3; Windows, macOS and Linux on FFmpeg with
/// the Flutter compositor; browsers on WebCodecs with the same compositor;
/// anything else (or a desktop without FFmpeg) gets the non-rendering
/// stand-in so the editor UI still runs.
abstract class VideoEngine {
  static VideoEngine create() => createPlatformEngine();

  String get name;
  bool get canPreview;
  bool get canExport;

  /// Opens the system picker. Returns URIs, empty if cancelled.
  Future<List<String>> pickMedia(MediaPickRequest request);

  Future<MediaProbe> probe(String uri);

  /// JPEG bytes of the frame near [timeUs], longest side ≤ [maxSize].
  Future<Uint8List?> thumbnail(String uri, int timeUs, {int maxSize = 160});

  Future<PreviewSession> createPreview();

  Future<ExportJob> export(RenderPlan plan, ExportSettings settings);

  /// Saves the frame of [uri] at [timeUs] as an image in app storage.
  Future<({String uri, int width, int height})> extractFrame(String uri, int timeUs, {int maxSide = 1920});

  /// Renders `[startUs, endUs)` of [uri] backwards into a new file; the
  /// finished status carries its path.
  Future<ExportJob> reverse(
    String uri, {
    required int startUs,
    required int endUs,
    int frameRate = 30,
    int maxShortSide = 1080,
  });

  /// Lets the user pick any file, copies it into app storage under
  /// [directory] and returns its URI and name (without extension); null if
  /// cancelled. Throws if its extension is not one of [extensions].
  Future<({String uri, String name})?> importFile({required String directory, List<String> extensions = const []});

  /// Whether exports can keep HDR (10-bit HEVC) on this device.
  Future<bool> hdrExportSupported();

  // ---------------------------------------------------------------------------
  // On-device analysis. Times are source times of [uri].
  // ---------------------------------------------------------------------------

  /// Hard cuts between [startUs] and [endUs]; [sensitivity] 0..1.
  Future<AnalysisJob<List<int>>> detectScenes(
    String uri, {
    required int startUs,
    required int endUs,
    double sensitivity = 0.5,
  });

  /// The most prominent face, sampled [fps] times a second (frames without a
  /// face are left out).
  Future<AnalysisJob<List<FramePoint>>> detectFaces(
    String uri, {
    required int startUs,
    required int endUs,
    double fps = 4,
  });

  /// Follows the region centred at ([x], [y]) of size ([w], [h]) (fractions of
  /// the frame at [startUs]) forward to [endUs].
  Future<AnalysisJob<List<FramePoint>>> trackRegion(
    String uri, {
    required int startUs,
    required int endUs,
    required double x,
    required double y,
    required double w,
    required double h,
    double fps = 15,
  });

  /// Separates the subject from the background; the result is a matte URI
  /// for a `key.matte` effect.
  Future<AnalysisJob<String>> buildMatte(String uri, {required int startUs, required int endUs, double fps = 15});

  /// Speech to text, phrase by phrase ([language] as a BCP-47 tag).
  Future<AnalysisJob<Transcript>> transcribe(String uri, {required int startUs, required int endUs, String? language});

  /// Asks for the microphone permission (some speech services need it even
  /// when they don't record). True when granted.
  Future<bool> requestMicrophone();

  /// Text-to-speech voices installed on the device.
  Future<List<SpeechVoice>> speechVoices();

  /// Speaks [text] into an audio file.
  Future<({String uri, int durationUs})> synthesizeSpeech(
    String text, {
    String? voice,
    String? language,
    double rate = 1,
    double pitch = 1,
  });

  /// Peak levels (0..255), [peaksPerSecond] per second of audio; null if the
  /// file has no audio.
  Future<Uint8List?> waveform(String uri, {int peaksPerSecond = 50});

  /// Starts a voice-over recording (asks for the microphone if needed).
  Future<void> startRecording();

  /// Current microphone level 0..1 while recording.
  Future<double> recordingLevel();

  /// Stops recording; returns the new file's URI and duration.
  Future<({String uri, int durationUs})?> stopRecording();

  Future<void> cancelRecording();

  /// Makes (or finds the cached) editing proxy of video [uri]: a small SDR
  /// copy with frequent key frames, used instead of the original while
  /// editing. Completes with the proxy's path.
  Future<ExportJob> makeProxy(String uri, {int shortSide = 540});

  /// Copies an exported file into the device gallery; returns its URI.
  Future<String> saveToGallery(String path, {required String displayName});

  /// Copies any readable [uri] (`content://`, `file://`) to the local file
  /// [path]; returns the number of bytes copied.
  Future<int> copyToFile(String uri, String path);

  /// Copies a local file into the user's Downloads; returns its URI.
  Future<String> saveToDownloads(String path, {required String displayName, required String mimeType});

  /// Offers a local file (in the app's cache or support directory) to other
  /// apps through the system share sheet.
  Future<void> shareFile(String path, {required String mimeType, String? title});

  // ---------------------------------------------------------------------------
  // On-device video generation with downloaded open models.
  // ---------------------------------------------------------------------------

  /// What this device offers for generating video: the computer's memory,
  /// and, when a runtime is in [runtimeDirectory], the devices it can run
  /// on. [storageDirectory] asks for the free space there.
  Future<GenerationSupport> generationSupport({String? runtimeDirectory, String? storageDirectory});

  /// Generates a video with the model files of [request]; the result is an
  /// MP4 in app storage.
  Future<VideoGenerationJob> generateVideo(VideoGenerationRequest request);
}
