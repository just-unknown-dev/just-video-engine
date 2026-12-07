import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Widget;

import 'analysis.dart';
import 'core/core.dart';
import 'generation.dart';
import 'system_info_io.dart' if (dart.library.js_interop) 'system_info_web.dart';
import 'video_engine.dart';

/// [VideoEngine] backed by the Kotlin/Media3 implementation.
class MethodChannelVideoEngine implements VideoEngine {
  MethodChannelVideoEngine() {
    _subscription = _events.receiveBroadcastStream().listen(_onEvent);
  }

  static const _channel = MethodChannel('just_video_engine');
  static const _events = EventChannel('just_video_engine/events');

  late final StreamSubscription<dynamic> _subscription;
  final Map<int, _ChannelPreviewSession> _previews = {};
  final Map<int, _ChannelExportJob> _exports = {};

  @override
  String get name => 'Media3';

  @override
  bool get canPreview => true;

  @override
  bool get canExport => true;

  void _onEvent(dynamic event) {
    if (event is! Map) return;
    switch (event['type']) {
      case 'preview':
        _previews[event['sessionId']]?._onEvent(event);
      case 'export' || 'reverse' || 'proxy':
        _exports[event['jobId']]?._onEvent(event);
      case 'analysis':
        _analyses[event['jobId']]?._onEvent(event);
    }
  }

  Future<T?> _invoke<T>(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on PlatformException catch (e) {
      throw VideoEngineException(e.message ?? e.code);
    }
  }

  @override
  Future<List<String>> pickMedia(MediaPickRequest request) async {
    final uris = await _invoke<List<Object?>>('pickMedia', {
      'video': request.video,
      'image': request.image,
      'audio': request.audio,
      'multiple': request.multiple,
    });
    return [for (final u in uris ?? const []) u as String];
  }

  @override
  Future<MediaProbe> probe(String uri) async {
    final map = await _invoke<Map<Object?, Object?>>('probe', {'uri': uri});
    if (map == null) throw VideoEngineException('Could not read $uri');
    return MediaProbe.fromMap(map);
  }

  @override
  Future<Uint8List?> thumbnail(String uri, int timeUs, {int maxSize = 160}) =>
      _invoke<Uint8List>('thumbnail', {'uri': uri, 'timeUs': timeUs, 'maxSize': maxSize});

  @override
  Future<PreviewSession> createPreview() async {
    final map = (await _invoke<Map<Object?, Object?>>('preview.create'))!;
    final session = _ChannelPreviewSession(this, map['sessionId'] as int, (map['textureId'] as num).toInt());
    _previews[session.id] = session;
    return session;
  }

  @override
  Future<ExportJob> export(RenderPlan plan, ExportSettings settings) async {
    final id = (await _invoke<int>('export.start', {'plan': jsonEncode(plan.toJson()), 'settings': settings.toMap()}))!;
    final job = _ChannelExportJob(this, id, 'export.cancel');
    _exports[id] = job;
    return job;
  }

  @override
  Future<({String uri, String name})?> importFile({
    required String directory,
    List<String> extensions = const [],
  }) async {
    final map = await _invoke<Map<Object?, Object?>>('importFile', {'directory': directory, 'extensions': extensions});
    if (map == null) return null;
    return (uri: map['uri'] as String, name: map['name'] as String);
  }

  @override
  Future<bool> hdrExportSupported() async => (await _invoke<bool>('hdrExportSupported')) ?? false;

  final Map<int, _ChannelAnalysisJob<Object?>> _analyses = {};

  Future<AnalysisJob<T>> _analysis<T>(String method, Map<String, Object?> args, T Function(Object? raw) parse) async {
    final id = (await _invoke<int>(method, args))!;
    final job = _ChannelAnalysisJob<T>(this, id, parse);
    _analyses[id] = job;
    return job;
  }

  @override
  Future<AnalysisJob<List<int>>> detectScenes(
    String uri, {
    required int startUs,
    required int endUs,
    double sensitivity = 0.5,
  }) => _analysis('analysis.scenes', {
    'uri': uri,
    'startUs': startUs,
    'endUs': endUs,
    'sensitivity': sensitivity,
  }, (raw) => [for (final t in raw as List) (t as num).toInt()]);

  @override
  Future<AnalysisJob<List<FramePoint>>> detectFaces(
    String uri, {
    required int startUs,
    required int endUs,
    double fps = 4,
  }) => _analysis('analysis.faces', {
    'uri': uri,
    'startUs': startUs,
    'endUs': endUs,
    'fps': fps,
  }, (raw) => [for (final m in raw as List) FramePoint.fromMap(m as Map)]);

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
  }) => _analysis('analysis.track', {
    'uri': uri,
    'startUs': startUs,
    'endUs': endUs,
    'x': x,
    'y': y,
    'w': w,
    'h': h,
    'fps': fps,
  }, (raw) => [for (final m in raw as List) FramePoint.fromMap(m as Map)]);

  @override
  Future<AnalysisJob<String>> buildMatte(String uri, {required int startUs, required int endUs, double fps = 15}) =>
      _analysis('analysis.matte', {
        'uri': uri,
        'startUs': startUs,
        'endUs': endUs,
        'fps': fps,
      }, (raw) => raw! as String);

  @override
  Future<AnalysisJob<Transcript>> transcribe(
    String uri, {
    required int startUs,
    required int endUs,
    String? language,
  }) => _analysis('analysis.captions', {'uri': uri, 'startUs': startUs, 'endUs': endUs, 'language': language}, (raw) {
    final m = raw! as Map;
    return Transcript([
      for (final s in m['segments'] as List) CaptionSegment.fromMap(s as Map),
    ], onDevice: m['onDevice'] as bool? ?? true);
  });

  @override
  Future<bool> requestMicrophone() async => (await _invoke<bool>('permissions.microphone')) ?? false;

  @override
  Future<List<SpeechVoice>> speechVoices() async {
    final list = await _invoke<List<Object?>>('tts.voices');
    return [for (final v in list ?? const []) SpeechVoice.fromMap(v! as Map)];
  }

  @override
  Future<({String uri, int durationUs})> synthesizeSpeech(
    String text, {
    String? voice,
    String? language,
    double rate = 1,
    double pitch = 1,
  }) async {
    final m = (await _invoke<Map<Object?, Object?>>('tts.speak', {
      'text': text,
      'voice': voice,
      'language': language,
      'rate': rate,
      'pitch': pitch,
    }))!;
    return (uri: m['uri']! as String, durationUs: (m['durationUs']! as num).toInt());
  }

  @override
  Future<Uint8List?> waveform(String uri, {int peaksPerSecond = 50}) =>
      _invoke<Uint8List>('waveform', {'uri': uri, 'peaksPerSecond': peaksPerSecond});

  @override
  Future<void> startRecording() => _invoke<void>('voice.start');

  @override
  Future<double> recordingLevel() async => (await _invoke<double>('voice.level')) ?? 0;

  @override
  Future<({String uri, int durationUs})?> stopRecording() async {
    final map = await _invoke<Map<Object?, Object?>>('voice.stop');
    if (map == null) return null;
    return (uri: map['uri'] as String, durationUs: (map['durationUs'] as num).toInt());
  }

  @override
  Future<void> cancelRecording() => _invoke<void>('voice.cancel');

  @override
  Future<({String uri, int width, int height})> extractFrame(String uri, int timeUs, {int maxSide = 1920}) async {
    final map = (await _invoke<Map<Object?, Object?>>('extractFrame', {
      'uri': uri,
      'timeUs': timeUs,
      'maxSide': maxSide,
    }))!;
    return (uri: map['uri'] as String, width: (map['width'] as num).toInt(), height: (map['height'] as num).toInt());
  }

  @override
  Future<ExportJob> reverse(
    String uri, {
    required int startUs,
    required int endUs,
    int frameRate = 30,
    int maxShortSide = 1080,
  }) async {
    final id = (await _invoke<int>('reverse.start', {
      'uri': uri,
      'startUs': startUs,
      'endUs': endUs,
      'frameRate': frameRate,
      'maxShortSide': maxShortSide,
    }))!;
    final job = _ChannelExportJob(this, id, 'reverse.cancel');
    _exports[id] = job;
    return job;
  }

  @override
  Future<ExportJob> makeProxy(String uri, {int shortSide = 540}) async {
    final id = (await _invoke<int>('proxy.start', {'uri': uri, 'shortSide': shortSide}))!;
    final job = _ChannelExportJob(this, id, 'proxy.cancel');
    _exports[id] = job;
    return job;
  }

  @override
  Future<String> saveToGallery(String path, {required String displayName}) async =>
      (await _invoke<String>('saveToGallery', {'path': path, 'displayName': displayName}))!;

  @override
  Future<int> copyToFile(String uri, String path) async =>
      (await _invoke<int>('copyToFile', {'uri': uri, 'path': path})) ?? 0;

  @override
  Future<String> saveToDownloads(String path, {required String displayName, required String mimeType}) async =>
      (await _invoke<String>('saveToDownloads', {'path': path, 'displayName': displayName, 'mimeType': mimeType}))!;

  @override
  Future<void> shareFile(String path, {required String mimeType, String? title}) =>
      _invoke<void>('shareFile', {'path': path, 'mimeType': mimeType, 'title': title});

  /// Reports the phone's memory and storage for the model screens; the
  /// generation runtime for Android is not built in yet.
  @override
  Future<GenerationSupport> generationSupport({String? runtimeDirectory, String? storageDirectory}) async {
    final memory = await systemMemory();
    return GenerationSupport.unavailable(
      'Video generation on phones is coming in a later update',
      ramBytes: memory.total,
      freeRamBytes: memory.free,
      freeDiskBytes: storageDirectory == null ? null : await freeDiskBytes(storageDirectory),
    );
  }

  @override
  Future<VideoGenerationJob> generateVideo(VideoGenerationRequest request) async =>
      throw const VideoEngineException('Video generation on phones is coming in a later update');

  Future<void> close() => _subscription.cancel();
}

class _ChannelPreviewSession implements PreviewSession {
  @override
  Widget? view() => null;

  _ChannelPreviewSession(this._engine, this.id, this.textureId);

  final MethodChannelVideoEngine _engine;
  final int id;

  @override
  final int textureId;

  final ValueNotifier<PreviewState> _state = ValueNotifier(const PreviewState());
  final Stopwatch _sinceUpdate = Stopwatch();
  bool _disposed = false;

  @override
  ValueListenable<PreviewState> get state => _state;

  @override
  int get estimatedPositionUs {
    final s = _state.value;
    if (!s.isPlaying) return s.positionUs;
    final p = s.positionUs + _sinceUpdate.elapsedMicroseconds;
    return p > s.durationUs ? s.durationUs : p;
  }

  void _onEvent(Map<dynamic, dynamic> e) {
    _sinceUpdate
      ..reset()
      ..start();
    _state.value = PreviewState(
      positionUs: (e['positionUs'] as num).toInt(),
      durationUs: (e['durationUs'] as num).toInt(),
      isPlaying: e['isPlaying'] as bool,
      isBuffering: e['isBuffering'] as bool,
      isReady: e['isReady'] as bool,
      width: (e['width'] as num?)?.toInt() ?? 0,
      height: (e['height'] as num?)?.toInt() ?? 0,
      error: e['error'] as String?,
    );
  }

  Future<void> _call(String method, [Map<String, Object?> args = const {}]) async {
    if (_disposed) return;
    await _engine._invoke<void>(method, {'sessionId': id, ...args});
  }

  @override
  Future<void> setPlan(RenderPlan plan, {int? positionUs}) =>
      _call('preview.setPlan', {'plan': jsonEncode(plan.toJson()), 'positionUs': ?positionUs});

  @override
  Future<void> updateLive(RenderPlan plan) => _call('preview.updateLive', {'plan': jsonEncode(plan.toJson())});

  @override
  Future<void> play() => _call('preview.play');

  @override
  Future<void> pause() => _call('preview.pause');

  @override
  Future<void> seekTo(int positionUs) {
    // Reflect the seek immediately so the playhead does not jump back.
    final s = _state.value;
    _state.value = PreviewState(
      positionUs: positionUs,
      durationUs: s.durationUs,
      isPlaying: s.isPlaying,
      isBuffering: s.isBuffering,
      isReady: s.isReady,
      width: s.width,
      height: s.height,
      error: s.error,
    );
    _sinceUpdate
      ..reset()
      ..start();
    return _call('preview.seek', {'positionUs': positionUs});
  }

  @override
  Future<void> setScrubbing(bool enabled) => _call('preview.setScrubbing', {'enabled': enabled});

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    await _call('preview.dispose');
    _disposed = true;
    _engine._previews.remove(id);
    _state.dispose();
  }
}

class _ChannelAnalysisJob<T> implements AnalysisJob<T> {
  _ChannelAnalysisJob(this._engine, this.id, this._parse);

  final MethodChannelVideoEngine _engine;
  final int id;
  final T Function(Object? raw) _parse;
  final ValueNotifier<double> _progress = ValueNotifier(0);
  final Completer<T> _result = Completer();

  @override
  ValueListenable<double> get progress => _progress;

  @override
  Future<T> get result => _result.future;

  void _onEvent(Map<dynamic, dynamic> e) {
    final p = (e['progress'] as num?)?.toDouble();
    if (p != null) _progress.value = p;
    if (_result.isCompleted) return;
    switch (e['state']) {
      case 'completed':
        _engine._analyses.remove(id);
        try {
          _result.complete(_parse(e['result']));
        } on Object catch (error) {
          _result.completeError(VideoEngineException('Unexpected analysis result: $error'));
        }
      case 'failed':
        _engine._analyses.remove(id);
        _result.completeError(VideoEngineException(e['error'] as String? ?? 'Analysis failed'));
      case 'cancelled':
        _engine._analyses.remove(id);
        _result.completeError(const AnalysisCancelled());
    }
  }

  @override
  Future<void> cancel() => _engine._invoke<void>('analysis.cancel', {'jobId': id});
}

class _ChannelExportJob implements ExportJob {
  _ChannelExportJob(this._engine, this.id, this._cancelMethod);

  final MethodChannelVideoEngine _engine;
  final int id;
  final String _cancelMethod;
  final ValueNotifier<ExportStatus> _status = ValueNotifier(const ExportStatus(state: ExportState.running));
  final Completer<ExportStatus> _done = Completer();

  @override
  ValueListenable<ExportStatus> get status => _status;

  @override
  Future<ExportStatus> get done => _done.future;

  void _onEvent(Map<dynamic, dynamic> e) {
    final state = ExportState.values.byName(e['state'] as String);
    final status = ExportStatus(
      state: state,
      progress: (e['progress'] as num?)?.toDouble() ?? _status.value.progress,
      path: e['path'] as String?,
      sizeBytes: (e['sizeBytes'] as num?)?.toInt() ?? 0,
      elapsedMs: (e['elapsedMs'] as num?)?.toInt() ?? 0,
      error: e['error'] as String?,
    );
    _status.value = status;
    if (status.isDone && !_done.isCompleted) {
      _engine._exports.remove(id);
      _done.complete(status);
    }
  }

  @override
  Future<void> cancel() => _engine._invoke<void>(_cancelMethod, {'jobId': id});
}
