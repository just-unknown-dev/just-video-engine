import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show Widget;

import 'analysis.dart';
import 'core/core.dart';
import 'generation.dart';
import 'video_engine.dart';

/// Stand-in where no backend can run (other platforms, or a desktop without
/// FFmpeg libraries). Engines also extend it for what they lack.
///
/// Keeps the editor fully usable for timeline work: previews report the
/// plan's duration and advance a virtual clock, but render nothing.
class UnsupportedVideoEngine implements VideoEngine {
  @override
  String get name => 'Unavailable';

  @override
  bool get canPreview => false;

  @override
  bool get canExport => false;

  @override
  Future<List<String>> pickMedia(MediaPickRequest request) async => const [];

  @override
  Future<MediaProbe> probe(String uri) async =>
      throw const VideoEngineException('Media import is not available on this platform yet');

  @override
  Future<Uint8List?> thumbnail(String uri, int timeUs, {int maxSize = 160}) async => null;

  @override
  Future<PreviewSession> createPreview() async => _VirtualPreview();

  @override
  Future<ExportJob> export(RenderPlan plan, ExportSettings settings) async =>
      throw const VideoEngineException('Export is not available on this platform yet');

  @override
  Future<({String uri, String name})?> importFile({
    required String directory,
    List<String> extensions = const [],
  }) async => null;

  @override
  Future<bool> hdrExportSupported() async => false;

  static Never _unavailable() => throw const VideoEngineException('Not available on this platform yet');

  @override
  Future<AnalysisJob<List<int>>> detectScenes(
    String uri, {
    required int startUs,
    required int endUs,
    double sensitivity = 0.5,
  }) async => _unavailable();

  @override
  Future<AnalysisJob<List<FramePoint>>> detectFaces(
    String uri, {
    required int startUs,
    required int endUs,
    double fps = 4,
  }) async => _unavailable();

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
  }) async => _unavailable();

  @override
  Future<AnalysisJob<String>> buildMatte(
    String uri, {
    required int startUs,
    required int endUs,
    double fps = 15,
  }) async => _unavailable();

  @override
  Future<AnalysisJob<Transcript>> transcribe(
    String uri, {
    required int startUs,
    required int endUs,
    String? language,
  }) async => _unavailable();

  @override
  Future<bool> requestMicrophone() async => false;

  @override
  Future<List<SpeechVoice>> speechVoices() async => const [];

  @override
  Future<({String uri, int durationUs})> synthesizeSpeech(
    String text, {
    String? voice,
    String? language,
    double rate = 1,
    double pitch = 1,
  }) async => _unavailable();

  @override
  Future<Uint8List?> waveform(String uri, {int peaksPerSecond = 50}) async => null;

  @override
  Future<void> startRecording() async =>
      throw const VideoEngineException('Recording is not available on this platform yet');

  @override
  Future<double> recordingLevel() async => 0;

  @override
  Future<({String uri, int durationUs})?> stopRecording() async => null;

  @override
  Future<void> cancelRecording() async {}

  @override
  Future<({String uri, int width, int height})> extractFrame(String uri, int timeUs, {int maxSide = 1920}) async =>
      throw const VideoEngineException('Frame capture is not available on this platform yet');

  @override
  Future<ExportJob> reverse(
    String uri, {
    required int startUs,
    required int endUs,
    int frameRate = 30,
    int maxShortSide = 1080,
  }) async => throw const VideoEngineException('Reverse is not available on this platform yet');

  @override
  Future<String> saveToGallery(String path, {required String displayName}) async =>
      throw const VideoEngineException('Saving is not available on this platform yet');

  @override
  Future<ExportJob> makeProxy(String uri, {int shortSide = 540}) async =>
      throw const VideoEngineException('Proxies are not available on this platform yet');

  @override
  Future<int> copyToFile(String uri, String path) async =>
      throw const VideoEngineException('Copying media is not available on this platform yet');

  @override
  Future<String> saveToDownloads(String path, {required String displayName, required String mimeType}) async =>
      throw const VideoEngineException('Saving is not available on this platform yet');

  @override
  Future<void> shareFile(String path, {required String mimeType, String? title}) async =>
      throw const VideoEngineException('Sharing is not available on this platform yet');

  @override
  Future<GenerationSupport> generationSupport({String? runtimeDirectory, String? storageDirectory}) async =>
      const GenerationSupport.unavailable('Video generation is not available on this platform yet');

  @override
  Future<VideoGenerationJob> generateVideo(VideoGenerationRequest request) async =>
      throw const VideoEngineException('Video generation is not available on this platform yet');
}

class _VirtualPreview implements PreviewSession {
  @override
  Widget? view() => null;

  final ValueNotifier<PreviewState> _state = ValueNotifier(const PreviewState(isReady: true));
  final Stopwatch _clock = Stopwatch();
  int _base = 0;

  @override
  int? get textureId => null;

  @override
  ValueListenable<PreviewState> get state => _state;

  @override
  int get estimatedPositionUs {
    final s = _state.value;
    if (!_clock.isRunning) return s.positionUs;
    final p = _base + _clock.elapsedMicroseconds;
    if (p >= s.durationUs) {
      _clock.stop();
      _set(positionUs: s.durationUs, isPlaying: false);
      return s.durationUs;
    }
    return p;
  }

  void _set({int? positionUs, int? durationUs, bool? isPlaying}) {
    final s = _state.value;
    _state.value = PreviewState(
      positionUs: positionUs ?? s.positionUs,
      durationUs: durationUs ?? s.durationUs,
      isPlaying: isPlaying ?? s.isPlaying,
      isReady: true,
    );
  }

  @override
  Future<void> setPlan(RenderPlan plan, {int? positionUs}) async {
    final pos = (positionUs ?? estimatedPositionUs).clamp(0, plan.durationUs);
    _set(positionUs: pos, durationUs: plan.durationUs);
    if (_clock.isRunning) {
      _base = pos;
      _clock
        ..reset()
        ..start();
    }
  }

  @override
  Future<void> updateLive(RenderPlan plan) async {}

  @override
  Future<void> play() async {
    var pos = _state.value.positionUs;
    if (pos >= _state.value.durationUs) pos = 0;
    _base = pos;
    _clock
      ..reset()
      ..start();
    _set(positionUs: pos, isPlaying: true);
  }

  @override
  Future<void> pause() async {
    final pos = estimatedPositionUs;
    _clock.stop();
    _set(positionUs: pos, isPlaying: false);
  }

  @override
  Future<void> seekTo(int positionUs) async {
    _base = positionUs;
    if (_clock.isRunning) {
      _clock
        ..reset()
        ..start();
    }
    _set(positionUs: positionUs);
  }

  @override
  Future<void> setScrubbing(bool enabled) async {}

  @override
  Future<void> dispose() async => _state.dispose();
}
