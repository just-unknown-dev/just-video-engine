import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:just_video_core/just_video_core.dart';
import 'package:web/web.dart' as web;

import '../analysis.dart';
import '../compositor/audio_mix.dart';
import '../compositor/compositor.dart';
import '../compositor/flutter_preview.dart';
import '../compositor/vision.dart';
import '../media/mp4.dart';
import '../unsupported_engine.dart';
import '../video_engine.dart';
import 'js.dart';
import 'web_audio.dart';
import 'web_export.dart';
import 'web_files.dart';
import 'web_sources.dart';
import 'web_video.dart';

/// The browser: media in the origin private file system, frames from media
/// elements and WebCodecs decoders, the Flutter compositor (GPU shader) for
/// previews and exports, WebCodecs encoders and a Dart MP4 muxer for files,
/// Web Audio for sound.
///
/// Background removal and text-to-speech files have no browser API and fail
/// with a clear message; face tracking and captions work where the browser
/// offers on-device face detection and speech recognition.
class WebVideoEngine extends UnsupportedVideoEngine {
  WebVideoEngine();

  final WebAudioStore _audio = WebAudioStore();
  final Map<String, Future<MediaProbe>> _probes = {};
  Future<FrameCompositor>? _compositor;

  Future<FrameCompositor> get compositor => _compositor ??= FrameCompositor.load();

  @override
  String get name => canEncodeVideo ? 'WebCodecs (browser)' : 'Browser (no WebCodecs)';

  @override
  bool get canPreview => true;

  @override
  bool get canExport => canEncodeVideo;

  Future<MediaProbe> _info(String uri) => _probes[uri] ??= _probe(uri).catchError((Object e) {
    _probes.remove(uri);
    throw e;
  });

  static int _hash(String s) {
    var h = 0x811C9DC5;
    for (final c in s.codeUnits) {
      h = ((h ^ c) * 0x01000193) & 0xFFFFFFFF;
    }
    return h;
  }

  static String _tag(String uri) => _hash(uri).toRadixString(16).padLeft(8, '0');

  // ---------------------------------------------------------------------------
  // Media
  // ---------------------------------------------------------------------------

  @override
  Future<List<String>> pickMedia(MediaPickRequest request) async {
    final accept = [
      if (request.video) 'video/*,.mov,.mkv',
      if (request.image) 'image/*',
      if (request.audio) 'audio/*',
    ].join(',');
    final files = await WebFiles.pick(accept: accept, multiple: request.multiple);
    return [for (final f in files) await WebFiles.save('jve_media', f.name, f)];
  }

  @override
  Future<({String uri, String name})?> importFile({
    required String directory,
    List<String> extensions = const [],
  }) async {
    final files = await WebFiles.pick(accept: extensions.map((e) => '.$e').join(','));
    if (files.isEmpty) return null;
    final file = files.first;
    final name = file.name;
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    if (extensions.isNotEmpty && !extensions.map((e) => e.toLowerCase()).contains(ext)) {
      throw VideoEngineException('Expected a .${extensions.join(' / .')} file');
    }
    final uri = await WebFiles.save(directory, name, file);
    return (uri: uri, name: name.contains('.') ? name.substring(0, name.lastIndexOf('.')) : name);
  }

  @override
  Future<MediaProbe> probe(String uri) async {
    try {
      return await _info(uri);
    } on VideoEngineException {
      rethrow;
    } on Object catch (e) {
      throw VideoEngineException('Cannot read ${WebFiles.nameOf(uri)}: $e');
    }
  }

  Future<MediaProbe> _probe(String uri) async {
    final blob = await WebFiles.blob(uri);
    final name = WebFiles.nameOf(uri);
    final mime = blob.type.isNotEmpty ? blob.type : WebFiles.mimeOf(name);
    final size = blob.size;
    if (mime?.startsWith('image/') ?? false) {
      final bitmap = await web.window.createImageBitmap(blob).toDart;
      final probe = MediaProbe(
        kind: MediaKind.image,
        name: name,
        mimeType: mime,
        sizeBytes: size,
        width: bitmap.width,
        height: bitmap.height,
      );
      bitmap.close();
      return probe;
    }
    // MP4 and MOV: everything from the container.
    final reader = BlobReader(blob);
    if (await reader.isMp4()) {
      final tracks = await Mp4Reader.read(reader.read, reader.length);
      final v = tracks?.where((t) => t.handler == 'vide' && t.samples.isNotEmpty).firstOrNull;
      final a = tracks?.where((t) => t.handler == 'soun' && t.samples.isNotEmpty).firstOrNull;
      if (v != null) {
        final start = v.timescale == 0 ? 0 : v.editStart * 1000000 ~/ v.timescale;
        return MediaProbe(
          kind: MediaKind.video,
          name: name,
          mimeType: mime ?? 'video/mp4',
          sizeBytes: size,
          durationUs: math.max(0, v.durationUs - start),
          width: v.width,
          height: v.height,
          rotation: v.rotation,
          frameRate: double.parse(v.frameRate.toStringAsFixed(3)),
          hasAudio: a != null,
          hasVideo: true,
        );
      }
      if (a != null) {
        return MediaProbe(
          kind: MediaKind.audio,
          name: name,
          mimeType: mime ?? 'audio/mp4',
          sizeBytes: size,
          durationUs: a.durationUs,
          hasAudio: true,
        );
      }
    }
    // Anything else: what the browser makes of it.
    if (!(mime?.startsWith('audio/') ?? false)) {
      web.HTMLVideoElement? video;
      try {
        video = await openVideoElement(uri);
        if (video.videoWidth > 0) {
          var duration = video.duration;
          if (!duration.isFinite) duration = ((await _audio.decode(uri))?.durationUs ?? 0) / 1e6;
          return MediaProbe(
            kind: MediaKind.video,
            name: name,
            mimeType: mime,
            sizeBytes: size,
            durationUs: (duration * 1e6).round(),
            width: video.videoWidth,
            height: video.videoHeight,
            frameRate: 30,
            hasAudio: true,
            hasVideo: true,
          );
        }
      } on Object {
        // Maybe sound only.
      } finally {
        if (video != null) releaseVideoElement(video);
      }
    }
    final sound = await _audio.decode(uri);
    if (sound == null) throw const VideoEngineException('This browser cannot play that file');
    return MediaProbe(
      kind: MediaKind.audio,
      name: name,
      mimeType: mime,
      sizeBytes: size,
      durationUs: sound.durationUs,
      hasAudio: true,
    );
  }

  final Map<String, Future<_Thumbnailer?>> _thumbnailers = {};

  @override
  Future<Uint8List?> thumbnail(String uri, int timeUs, {int maxSize = 160}) async {
    try {
      final info = await _info(uri);
      if (info.kind == MediaKind.audio) return null;
      if (info.kind == MediaKind.image) {
        final bitmap = await web.window.createImageBitmap(await WebFiles.blob(uri)).toDart;
        try {
          return await _jpeg((source: bitmap, width: bitmap.width, height: bitmap.height, rotation: 0), maxSize);
        } finally {
          bitmap.close();
        }
      }
      final t = _thumbnailers.remove(uri) ?? _Thumbnailer.open(uri, info);
      _thumbnailers[uri] = t;
      while (_thumbnailers.length > 3) {
        unawaited(_thumbnailers.remove(_thumbnailers.keys.first)!.then((x) => x?.close()));
      }
      return await (await t)?.at(timeUs, maxSize);
    } on Object catch (e) {
      debugPrint('No thumbnail of $uri at $timeUs: $e');
      return null;
    }
  }

  static Future<Uint8List> _jpeg(WebFrame frame, int maxSide) async {
    final (w, h) = uprightSize(frame, maxSide);
    final c = canvas2d(w, h);
    drawUpright(c.context, frame, w, h);
    final blob = await encodeCanvas(c.canvas, 'image/jpeg', quality: 0.8);
    return (await blob.arrayBuffer().toDart).toDart.asUint8List();
  }

  @override
  Future<Uint8List?> waveform(String uri, {int peaksPerSecond = 50}) async {
    final info = await _info(uri).then<MediaProbe?>((i) => i, onError: (_) => null);
    if (info == null || !info.hasAudio) return null;
    return (await _audio.decode(uri))?.peaks(peaksPerSecond);
  }

  @override
  Future<({String uri, int width, int height})> extractFrame(String uri, int timeUs, {int maxSide = 1920}) async {
    final info = await probe(uri);
    final reader = await WebFrameReader.open(
      uri,
      rotation: info.rotation,
      codedWidth: info.width,
      codedHeight: info.height,
    );
    try {
      final frame = await reader.frameAt(timeUs);
      if (frame == null) throw const VideoEngineException('No frame there');
      final (w, h) = uprightSize(frame, maxSide);
      final c = canvas2d(w, h);
      drawUpright(c.context, frame, w, h);
      final png = await encodeCanvas(c.canvas, 'image/png');
      final saved = await WebFiles.save('jve_media', 'frame_${_tag(uri)}_$timeUs.png', png, replace: true);
      return (uri: saved, width: w, height: h);
    } finally {
      reader.close();
    }
  }

  // ---------------------------------------------------------------------------
  // Preview and export
  // ---------------------------------------------------------------------------

  @override
  Future<PreviewSession> createPreview() async => FlutterPreviewSession(
    WebSourceLoader(_info, onPlan: (plan) => unawaited(_audio.prepare(plan))),
    await compositor,
    audio: WebPreviewAudio(_audio),
  );

  @override
  Future<ExportJob> export(RenderPlan plan, ExportSettings settings) async {
    if (!canEncodeVideo && settings.format == ExportFormat.mp4) {
      throw const VideoEngineException('This browser cannot encode video; try Chrome, Edge or Safari 16.4+');
    }
    final job = WebExportJob(await compositor, WebSourceLoader(_info, exact: true), _audio, plan, settings);
    job.start();
    return job;
  }

  /// Re-encodes frames of [uri] at [times] (upright, short side at most
  /// [maxShortSide]) with [sound] into `folder/name`.
  Future<String?> _render(
    WebTaskJob job,
    String uri, {
    required List<int> times,
    required double fps,
    required int maxShortSide,
    required int bitrate,
    required double keyIntervalS,
    required Float32List? Function(int index, int perFrame)? sound,
    required String folder,
    required String name,
  }) async {
    final info = await probe(uri);
    final reader = await WebFrameReader.open(
      uri,
      rotation: info.rotation,
      codedWidth: info.width,
      codedHeight: info.height,
    );
    WebMp4Writer? writer;
    try {
      final turned = info.rotation % 180 != 0;
      final dw = turned ? info.height : info.width;
      final dh = turned ? info.width : info.height;
      final k = math.min(1.0, maxShortSide / math.max(1, math.min(dw, dh)));
      final ow = math.max(2, (dw * k / 2).round() * 2);
      final oh = math.max(2, (dh * k / 2).round() * 2);
      writer = await WebMp4Writer.open(
        width: ow,
        height: oh,
        frameRate: fps,
        bitrate: bitrate,
        audio: sound != null,
        keyIntervalS: keyIntervalS,
      );
      final c = canvas2d(ow, oh);
      final perFrame = (AudioMixer.sampleRate / fps).round();
      for (var i = 0; i < times.length; i++) {
        if (job.cancelled) {
          writer.abort();
          return null;
        }
        final frame = await reader.frameAt(times[i]);
        if (frame != null) drawUpright(c.context, frame, ow, oh);
        await writer.addImage(c.canvas, i);
        final samples = sound?.call(i, perFrame);
        if (samples != null) await writer.addAudio(samples);
        if (i % 5 == 0) job.progress(0.95 * i / times.length);
      }
      final bytes = await writer.finish();
      return await WebFiles.save(folder, name, bytesBlob(bytes, 'video/mp4'), replace: true);
    } catch (_) {
      writer?.abort();
      rethrow;
    } finally {
      reader.close();
    }
  }

  @override
  Future<ExportJob> reverse(
    String uri, {
    required int startUs,
    required int endUs,
    int frameRate = 30,
    int maxShortSide = 1080,
  }) async {
    final info = await probe(uri);
    final step = 1000000 ~/ frameRate;
    final frames = math.max(1, (endUs - startUs) ~/ step);
    final sound = info.hasAudio ? await _audio.decode(uri) : null;
    final first = (startUs * AudioMixer.sampleRate / 1000000).round();
    final count = ((endUs - startUs) * AudioMixer.sampleRate / 1000000).round();
    final name = 'reversed_${_tag(uri)}_${startUs}_$endUs.mp4';
    return WebTaskJob(
      (job) => _render(
        job,
        uri,
        times: [for (var i = 0; i < frames; i++) math.max(startUs, endUs - step ~/ 2 - i * step)],
        fps: frameRate.toDouble(),
        maxShortSide: maxShortSide,
        bitrate: 8000000,
        keyIntervalS: 1,
        // Sound played backwards, block by block from the end.
        sound: sound == null
            ? null
            : (i, perFrame) {
                final n = i == frames - 1 ? math.max(0, count - i * perFrame) : perFrame;
                final block = sound.read(first + count - i * perFrame - n, n);
                final out = Float32List(n * 2);
                for (var k = 0; k < n; k++) {
                  out[k * 2] = block[(n - 1 - k) * 2];
                  out[k * 2 + 1] = block[(n - 1 - k) * 2 + 1];
                }
                return out;
              },
        folder: 'jve_media',
        name: name,
      ),
    );
  }

  @override
  Future<ExportJob> makeProxy(String uri, {int shortSide = 540}) async {
    final name = 'proxy_${_tag(uri)}_$shortSide.mp4';
    final existing = 'opfs:jve_proxies/$name';
    if (await WebFiles.exists(existing)) return WebTaskJob((_) async => existing);
    final info = await probe(uri);
    final fps = info.frameRate > 0 ? info.frameRate : 30.0;
    final frames = math.max(1, (info.durationUs * fps / 1000000).round());
    final sound = info.hasAudio ? await _audio.decode(uri) : null;
    return WebTaskJob(
      (job) => _render(
        job,
        uri,
        times: [for (var i = 0; i < frames; i++) (i * 1000000 / fps).round()],
        fps: fps,
        maxShortSide: shortSide,
        bitrate: 2500000,
        keyIntervalS: 0.5,
        sound: sound == null ? null : (i, perFrame) => sound.read(i * perFrame, perFrame),
        folder: 'jve_proxies',
        name: name,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Files
  // ---------------------------------------------------------------------------

  static String _extension(String uri) {
    final name = WebFiles.nameOf(uri);
    return name.contains('.') ? name.split('.').last : 'mp4';
  }

  /// Hands an export to the browser's downloads.
  @override
  Future<String> saveToGallery(String path, {required String displayName}) async {
    WebFiles.download(await WebFiles.blob(path), '$displayName.${_extension(path)}');
    return path;
  }

  @override
  Future<String> saveToDownloads(String path, {required String displayName, required String mimeType}) async {
    WebFiles.download(await WebFiles.blob(path), displayName);
    return path;
  }

  /// The system share sheet where the browser has one (Web Share with
  /// files); a download otherwise.
  @override
  Future<void> shareFile(String path, {required String mimeType, String? title}) async {
    final blob = await WebFiles.blob(path);
    final name = WebFiles.nameOf(path);
    final navigator = web.window.navigator;
    if (navigator.has('canShare')) {
      final file = web.File(<JSAny>[blob].toJS, name, web.FilePropertyBag(type: mimeType));
      final data = web.ShareData(files: <web.File>[file].toJS, title: title ?? name);
      if (navigator.canShare(data)) {
        try {
          await navigator.share(data).toDart;
        } on Object {
          // Dismissed.
        }
        return;
      }
    }
    WebFiles.download(blob, name);
  }

  /// [path] is an `opfs:` URI or `folder/name` in the origin's storage.
  @override
  Future<int> copyToFile(String uri, String path) async {
    final blob = await WebFiles.blob(uri);
    final target = path.startsWith('opfs:') ? Uri.decodeComponent(path.substring(5)) : path;
    final i = target.lastIndexOf('/');
    await WebFiles.save(i < 0 ? '' : target.substring(0, i), target.substring(i + 1), blob, replace: true);
    return blob.size;
  }

  // ---------------------------------------------------------------------------
  // Analysis
  // ---------------------------------------------------------------------------

  /// Upright luma frames of [uri] sampled [fps] times a second.
  Stream<LumaFrame> _lumaFrames(
    WebAnalysisJob<Object?> job,
    String uri,
    int startUs,
    int endUs,
    double fps,
    int maxSide,
  ) async* {
    final info = await probe(uri);
    final reader = await WebFrameReader.open(
      uri,
      rotation: info.rotation,
      codedWidth: info.width,
      codedHeight: info.height,
    );
    try {
      final step = 1000000 / fps;
      final total = math.max(1, ((endUs - startUs) / step).ceil());
      for (var i = 0; i < total; i++) {
        job.check();
        final t = startUs + (i * step).round();
        final frame = await reader.frameAt(t);
        if (frame == null) continue;
        final rgba = uprightRgba(frame, maxSide);
        yield LumaFrame.fromRgba(rgba.pixels, rgba.width, rgba.height, t);
        job.progress.value = (i + 1) / total;
      }
    } finally {
      reader.close();
    }
  }

  @override
  Future<AnalysisJob<List<int>>> detectScenes(
    String uri, {
    required int startUs,
    required int endUs,
    double sensitivity = 0.5,
  }) async => WebAnalysisJob((job) async {
    final detector = SceneDetector(sensitivity);
    await for (final f in _lumaFrames(job, uri, startUs, endUs, 10, 160)) {
      detector.add(f);
    }
    return detector.cuts;
  });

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
  }) async => WebAnalysisJob((job) async {
    RegionTracker? tracker;
    final out = <FramePoint>[];
    await for (final f in _lumaFrames(job, uri, startUs, endUs, fps, 320)) {
      if (tracker == null) {
        tracker = RegionTracker(f, x, y, w, h);
        out.add(FramePoint(timeUs: f.timeUs, x: x, y: y, w: w, h: h));
      } else {
        final (cx, cy, confidence) = tracker.track(f);
        out.add(FramePoint(timeUs: f.timeUs, x: cx, y: cy, w: w, h: h, confidence: confidence));
      }
    }
    return out;
  });

  /// With the Shape Detection API's on-device `FaceDetector`.
  @override
  Future<AnalysisJob<List<FramePoint>>> detectFaces(
    String uri, {
    required int startUs,
    required int endUs,
    double fps = 4,
  }) async {
    if (!hasGlobal('FaceDetector')) {
      throw const VideoEngineException(
        'Face tracking needs on-device face detection, which this browser lacks (try Chrome on Android or macOS)',
      );
    }
    final info = await probe(uri);
    return WebAnalysisJob((job) async {
      final detector = globalContext
          .getProperty<JSFunction>('FaceDetector'.toJS)
          .callAsConstructor<JSObject>(jsObject({'fastMode': true.toJS, 'maxDetectedFaces': 4.toJS}));
      final reader = await WebFrameReader.open(
        uri,
        rotation: info.rotation,
        codedWidth: info.width,
        codedHeight: info.height,
      );
      final out = <FramePoint>[];
      try {
        final step = 1000000 / fps;
        final total = math.max(1, ((endUs - startUs) / step).ceil());
        for (var i = 0; i < total; i++) {
          job.check();
          final t = startUs + (i * step).round();
          final frame = await reader.frameAt(t);
          if (frame == null) continue;
          final (w, h) = uprightSize(frame, 640);
          final c = canvas2d(w, h);
          drawUpright(c.context, frame, w, h);
          final JSArray<JSObject> faces;
          try {
            faces = await detector.callMethod<JSPromise<JSArray<JSObject>>>('detect'.toJS, c.canvas).toDart;
          } on Object catch (e) {
            throw VideoEngineException('Face detection is not available here: $e');
          }
          JSObject? best;
          var bestArea = 0.0;
          for (final face in faces.toDart) {
            final box = face.getProperty<JSObject>('boundingBox'.toJS);
            final area = _num(box, 'width') * _num(box, 'height');
            if (area > bestArea) {
              bestArea = area;
              best = box;
            }
          }
          if (best != null) {
            out.add(
              FramePoint(
                timeUs: t,
                x: (_num(best, 'x') + _num(best, 'width') / 2) / w,
                y: (_num(best, 'y') + _num(best, 'height') / 2) / h,
                w: _num(best, 'width') / w,
                h: _num(best, 'height') / h,
              ),
            );
          }
          job.progress.value = (i + 1) / total;
        }
      } finally {
        reader.close();
      }
      return out;
    });
  }

  static double _num(JSObject o, String name) => o.getProperty<JSNumber>(name.toJS).toDartDouble;

  /// With the Web Speech API, only where the browser recognises speech on
  /// the device (Chrome's `processLocally`); the sound is played into the
  /// recogniser in real time, silently.
  @override
  Future<AnalysisJob<Transcript>> transcribe(
    String uri, {
    required int startUs,
    required int endUs,
    String? language,
  }) async {
    final recognition =
        globalContext.getProperty<JSFunction?>('SpeechRecognition'.toJS) ??
        globalContext.getProperty<JSFunction?>('webkitSpeechRecognition'.toJS);
    if (recognition == null || !recognition.has('available')) {
      throw const VideoEngineException(
        'Auto captions need on-device speech recognition, which this browser lacks (try a recent Chrome)',
      );
    }
    final lang = language ?? web.window.navigator.language;
    final options = jsObject({
      'langs': <JSString>[lang.toJS].toJS,
      'processLocally': true.toJS,
    });
    final status = (await recognition.callMethod<JSPromise<JSString>>('available'.toJS, options).toDart).toDart;
    if (status == 'downloadable' || status == 'downloading') {
      final installed = await recognition.callMethod<JSPromise<JSBoolean>>('install'.toJS, options).toDart;
      if (!installed.toDart) throw VideoEngineException('The speech model for $lang could not be installed');
    } else if (status != 'available') {
      throw VideoEngineException('On-device speech recognition for $lang is not available in this browser');
    }
    final sound = await _audio.decode(uri);
    if (sound == null) throw const VideoEngineException('That clip has no sound');
    return WebAnalysisJob((job) => _recognize(job, recognition, lang, sound, startUs, endUs));
  }

  Future<Transcript> _recognize(
    WebAnalysisJob<Transcript> job,
    JSFunction recognition,
    String lang,
    DecodedAudio sound,
    int startUs,
    int endUs,
  ) async {
    final context = web.AudioContext(web.AudioContextOptions(sampleRate: AudioMixer.sampleRate));
    final first = (startUs * AudioMixer.sampleRate / 1000000).round().clamp(0, sound.length);
    final count = math.max(
      1,
      ((endUs - startUs) * AudioMixer.sampleRate / 1000000).round().clamp(0, sound.length - first),
    );
    final buffer = context.createBuffer(2, count, AudioMixer.sampleRate)
      ..copyToChannel(Float32List.sublistView(sound.left, first, first + count).toJS, 0)
      ..copyToChannel(Float32List.sublistView(sound.right, first, first + count).toJS, 1);
    final source = context.createBufferSource()..buffer = buffer;
    final destination = context.createMediaStreamDestination();
    source.connect(destination);
    final track = destination.stream.getAudioTracks().toDart.first;
    final rec = recognition.callAsConstructor<JSObject>();
    rec
      ..setProperty('lang'.toJS, lang.toJS)
      ..setProperty('continuous'.toJS, true.toJS)
      ..setProperty('interimResults'.toJS, true.toJS)
      ..setProperty('processLocally'.toJS, true.toJS);
    final segments = <CaptionSegment>[];
    final firstHeard = <int, double>{};
    final finished = <int>{};
    final done = Completer<void>();
    var t0 = 0.0;
    double now() => context.currentTime - t0;
    rec.setProperty(
      'onresult'.toJS,
      ((JSObject event) {
        final results = event.getProperty<JSObject>('results'.toJS);
        final n = results.getProperty<JSNumber>('length'.toJS).toDartInt;
        final from = event.getProperty<JSNumber>('resultIndex'.toJS).toDartInt;
        final t = now();
        for (var i = from; i < n; i++) {
          final r = results.callMethod<JSObject>('item'.toJS, i.toJS);
          firstHeard[i] ??= math.max(0, t - 0.6);
          if (!r.getProperty<JSBoolean>('isFinal'.toJS).toDart || !finished.add(i)) continue;
          final text = r
              .callMethod<JSObject>('item'.toJS, 0.toJS)
              .getProperty<JSString>('transcript'.toJS)
              .toDart
              .trim();
          if (text.isEmpty) continue;
          // Results come a little after the words: the phrase began before
          // its first partial result and ended before the final one.
          final a = (firstHeard[i]! * 1e6).round();
          final b = math.max(a + 300000, ((t - 0.3) * 1e6).round());
          segments.add(CaptionSegment(startUs: startUs + a, endUs: math.min(endUs, startUs + b), text: text));
        }
      }).toJS,
    );
    rec.setProperty(
      'onerror'.toJS,
      ((JSObject event) {
        final error = event.getProperty<JSString?>('error'.toJS)?.toDart ?? 'error';
        if (error != 'no-speech' && error != 'aborted' && !done.isCompleted) {
          done.completeError(VideoEngineException('Speech recognition failed: $error'));
        }
      }).toJS,
    );
    rec.setProperty(
      'onend'.toJS,
      ((JSObject _) {
        if (!done.isCompleted) done.complete();
      }).toJS,
    );
    final ticker = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (job.cancelled) {
        rec.callMethod<JSAny?>('abort'.toJS);
        if (!done.isCompleted) done.complete();
        return;
      }
      job.progress.value = (now() / (count / AudioMixer.sampleRate)).clamp(0.0, 0.99);
    });
    source.onended = ((web.Event _) {
      // Let the last phrase come through.
      Timer(const Duration(milliseconds: 1500), () => rec.callMethod<JSAny?>('stop'.toJS));
    }).toJS;
    try {
      rec.callMethod<JSAny?>('start'.toJS, track);
      t0 = context.currentTime;
      source.start();
      await done.future;
    } finally {
      ticker.cancel();
      try {
        source.stop();
      } on Object {
        // Ended.
      }
      unawaited(context.close().toDart);
    }
    job.check();
    segments.sort((a, b) => a.startUs.compareTo(b.startUs));
    return Transcript(segments, onDevice: true);
  }

  // ---------------------------------------------------------------------------
  // Voice-over
  // ---------------------------------------------------------------------------

  web.MediaStream? _mic;
  web.MediaRecorder? _recorder;
  web.AudioContext? _meterContext;
  web.AnalyserNode? _meter;
  final List<web.Blob> _chunks = [];
  final Stopwatch _recordClock = Stopwatch();
  double _level = 0;

  @override
  Future<bool> requestMicrophone() async {
    try {
      final stream = await web.window.navigator.mediaDevices
          .getUserMedia(web.MediaStreamConstraints(audio: true.toJS))
          .toDart;
      for (final t in stream.getTracks().toDart) {
        t.stop();
      }
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<void> startRecording() async {
    await cancelRecording();
    final web.MediaStream stream;
    try {
      stream = await web.window.navigator.mediaDevices
          .getUserMedia(web.MediaStreamConstraints(audio: true.toJS))
          .toDart;
    } on Object catch (e) {
      throw VideoEngineException('Cannot use the microphone: $e');
    }
    final mime = const [
      'audio/webm;codecs=opus',
      'audio/mp4',
      'audio/ogg;codecs=opus',
      'audio/webm',
    ].where((t) => web.MediaRecorder.isTypeSupported(t)).firstOrNull;
    final recorder = web.MediaRecorder(
      stream,
      mime == null ? web.MediaRecorderOptions() : web.MediaRecorderOptions(mimeType: mime),
    );
    _chunks.clear();
    recorder.ondataavailable = ((web.BlobEvent e) {
      if (e.data.size > 0) _chunks.add(e.data);
    }).toJS;
    recorder.start(250);
    final meterContext = web.AudioContext();
    final meter = meterContext.createAnalyser()..fftSize = 1024;
    meterContext.createMediaStreamSource(stream).connect(meter);
    _mic = stream;
    _recorder = recorder;
    _meterContext = meterContext;
    _meter = meter;
    _level = 0;
    _recordClock
      ..reset()
      ..start();
  }

  @override
  Future<double> recordingLevel() async {
    final meter = _meter;
    if (meter == null) return 0;
    final data = JSFloat32Array.withLength(meter.fftSize);
    meter.getFloatTimeDomainData(data);
    var peak = 0.0;
    for (final v in data.toDart) {
      if (v.abs() > peak) peak = v.abs();
    }
    _level = math.max(_level * 0.8, math.min(1.0, peak));
    return _level;
  }

  Future<web.Blob?> _stopRecorder() async {
    final recorder = _recorder;
    _recorder = null;
    _recordClock.stop();
    if (recorder == null) return null;
    if (recorder.state != 'inactive') {
      final stopped = nextEvent(recorder, 'stop', timeout: const Duration(seconds: 5));
      recorder.stop();
      try {
        await stopped;
      } on Object {
        // Use what arrived.
      }
    }
    for (final t in _mic?.getTracks().toDart ?? const <web.MediaStreamTrack>[]) {
      t.stop();
    }
    _mic = null;
    final meterContext = _meterContext;
    _meterContext = null;
    _meter = null;
    if (meterContext != null) unawaited(meterContext.close().toDart);
    final blob = web.Blob(<JSAny>[..._chunks].toJS, web.BlobPropertyBag(type: recorder.mimeType));
    _chunks.clear();
    return blob;
  }

  @override
  Future<({String uri, int durationUs})?> stopRecording() async {
    final elapsed = _recordClock.elapsedMicroseconds;
    final blob = await _stopRecorder();
    if (blob == null || elapsed < 200000 || blob.size == 0) return null;
    final type = blob.type;
    final ext = type.contains('mp4')
        ? 'm4a'
        : type.contains('ogg')
        ? 'ogg'
        : 'webm';
    final uri = await WebFiles.save('jve_voice', 'voice_${DateTime.now().millisecondsSinceEpoch}.$ext', blob);
    final decoded = await _audio.decode(uri);
    return (uri: uri, durationUs: decoded?.durationUs ?? elapsed);
  }

  @override
  Future<void> cancelRecording() async {
    await _stopRecorder();
  }

  @override
  Future<List<SpeechVoice>> speechVoices() async => const [];

  @override
  Future<({String uri, int durationUs})> synthesizeSpeech(
    String text, {
    String? voice,
    String? language,
    double rate = 1,
    double pitch = 1,
  }) async => throw const VideoEngineException('Browsers can speak text aloud but not into a file; use the app');
}

/// An analysis on the page's thread (its awaits keep the page responsive).
class WebAnalysisJob<T> implements AnalysisJob<T> {
  WebAnalysisJob(Future<T> Function(WebAnalysisJob<T> job) body) {
    body(this).then(
      (r) {
        if (!_result.isCompleted) _result.complete(r);
      },
      onError: (Object e) {
        if (_result.isCompleted) return;
        _result.completeError(e is VideoEngineException || e is AnalysisCancelled ? e : VideoEngineException('$e'));
      },
    );
  }

  @override
  final ValueNotifier<double> progress = ValueNotifier(0);
  final Completer<T> _result = Completer();
  bool cancelled = false;

  /// Throws [AnalysisCancelled] once cancelled.
  void check() {
    if (cancelled) throw const AnalysisCancelled();
  }

  @override
  Future<T> get result => _result.future;

  @override
  Future<void> cancel() async {
    cancelled = true;
    if (!_result.isCompleted) _result.completeError(const AnalysisCancelled());
  }
}

/// Timeline thumbnails of one video through its own element.
class _Thumbnailer {
  _Thumbnailer(this._video, this._rotation);

  final web.HTMLVideoElement _video;
  final int _rotation;
  Future<void> _queue = Future.value();

  static Future<_Thumbnailer?> open(String uri, MediaProbe info) async {
    final video = await openVideoElement(uri);
    return _Thumbnailer(video, elementRotation(video, info.rotation, info.width, info.height));
  }

  Future<Uint8List?> at(int us, int maxSize) {
    final result = _queue.then((_) async {
      await seekElement(_video, us);
      if (_video.videoWidth == 0) return null;
      return WebVideoEngine._jpeg((
        source: _video,
        width: _video.videoWidth,
        height: _video.videoHeight,
        rotation: _rotation,
      ), maxSize);
    });
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  void close() => releaseVideoElement(_video);
}
