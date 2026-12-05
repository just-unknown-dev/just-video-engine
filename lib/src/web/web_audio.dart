import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:just_video_core/just_video_core.dart';
import 'package:web/web.dart' as web;

import '../compositor/audio_mix.dart';
import '../compositor/flutter_preview.dart';
import '../media/mp4.dart';
import 'js.dart';
import 'web_files.dart';

/// Sound of a file decoded at [AudioMixer.sampleRate], one array per channel.
class DecodedAudio {
  DecodedAudio(this.left, this.right);

  final Float32List left;
  final Float32List right;

  int get length => left.length;

  int get durationUs => length * 1000000 ~/ AudioMixer.sampleRate;

  int get bytes => identical(left, right) ? left.lengthInBytes : left.lengthInBytes * 2;

  /// [count] interleaved stereo frames from [start]; silence outside.
  Float32List read(int start, int count) {
    final out = Float32List(count * 2);
    final from = math.max(0, -start);
    final to = math.min(count, length - start);
    for (var i = from; i < to; i++) {
      out[i * 2] = left[start + i];
      out[i * 2 + 1] = right[start + i];
    }
    return out;
  }

  /// Peak levels (0..255), [perSecond] per second.
  Uint8List peaks(int perSecond) {
    final per = math.max(1, AudioMixer.sampleRate ~/ perSecond);
    final out = Uint8List((length / per).ceil());
    for (var i = 0; i < out.length; i++) {
      var peak = 0.0;
      final end = math.min(length, (i + 1) * per);
      for (var k = i * per; k < end; k++) {
        final l = left[k].abs();
        final r = right[k].abs();
        if (l > peak) peak = l;
        if (r > peak) peak = r;
      }
      out[i] = (math.min(1.0, peak) * 255).round();
    }
    return out;
  }
}

/// Decodes and keeps the sound of media files for mixing (previews,
/// exports, waveforms), least recently used dropped beyond a budget.
class WebAudioStore {
  static const _budgetBytes = 768 << 20;

  final Map<String, Future<DecodedAudio?>> _loads = {};
  final Map<String, DecodedAudio?> _ready = {};

  /// The decoded sound of [uri], if already decoded (null when it has none).
  DecodedAudio? ready(String uri) {
    final a = _ready.remove(uri);
    if (a != null || _ready.containsKey(uri)) _ready[uri] = a;
    return a;
  }

  bool isDecoded(String uri) => _ready.containsKey(uri);

  Future<DecodedAudio?> decode(String uri) {
    if (_ready.containsKey(uri)) return Future.value(ready(uri));
    return _loads[uri] ??= () async {
      DecodedAudio? audio;
      try {
        audio = await _decode(uri);
      } on Object catch (e) {
        debugPrint('No sound from $uri: $e');
      }
      _loads.remove(uri);
      _ready[uri] = audio;
      _trim();
      return audio;
    }();
  }

  void _trim() {
    var total = _ready.values.fold<int>(0, (s, a) => s + (a?.bytes ?? 0));
    while (total > _budgetBytes && _ready.length > 1) {
      final first = _ready.keys.first;
      total -= _ready.remove(first)?.bytes ?? 0;
    }
  }

  void forget(String uri) => _ready.remove(uri);

  /// Decodes everything [plan] plays.
  Future<void> prepare(RenderPlan plan) =>
      Future.wait({for (final s in AudioMixer.audibleSegments(plan)) ?s.uri}.map(decode));

  /// Reads for the mixer: silence for sound not decoded (yet).
  Float32List samples(RenderSegment s, int start, int count) {
    final uri = s.uri;
    final audio = uri == null ? null : _ready[uri];
    if (audio == null) {
      if (uri != null && !_ready.containsKey(uri)) unawaited(decode(uri));
      return Float32List(count * 2);
    }
    return audio.read(start, count);
  }

  static Future<DecodedAudio?> _decode(String uri) async {
    final blob = await WebFiles.blob(uri);
    final reader = BlobReader(blob);
    var skip = 0;
    web.Blob source = blob;
    // MP4 with AAC: just the sound, as ADTS, so the video is never loaded
    // whole; the edit list's priming is skipped after decoding.
    if (await reader.isMp4()) {
      final tracks = await Mp4Reader.read(reader.read, reader.length);
      final track = tracks?.where((t) => t.handler == 'soun').firstOrNull;
      if (tracks != null && track == null) return null;
      if (track != null) {
        final adts = await _adts(reader, track);
        if (adts != null) {
          source = adts;
          skip = (track.editStart * AudioMixer.sampleRate / math.max(1, track.timescale)).round();
        }
      }
    }
    final bytes = await source.arrayBuffer().toDart;
    final context = web.OfflineAudioContext(2.toJS, 1, AudioMixer.sampleRate);
    final buffer = await context.decodeAudioData(bytes).toDart;
    final mono = buffer.numberOfChannels < 2;
    var left = buffer.getChannelData(0).toDart;
    var right = mono ? left : buffer.getChannelData(1).toDart;
    if (skip > 0 && skip < left.length) {
      left = Float32List.sublistView(left, skip);
      right = mono ? left : Float32List.sublistView(right, skip);
    }
    return DecodedAudio(left, right);
  }

  /// The AAC samples of [track] as an ADTS stream, or null for other codecs.
  static Future<web.Blob?> _adts(BlobReader file, Mp4Track track) async {
    final asc = track.config;
    if (track.codec != 'mp4a' || asc == null || asc.length < 2) return null;
    final objectType = asc[0] >> 3;
    final rate = (asc[0] & 7) << 1 | asc[1] >> 7;
    final channels = asc[1] >> 3 & 15;
    if (objectType < 1 || objectType > 4 || rate > 12 || channels == 0) return null;
    final out = BytesBuilder(copy: false);
    for (final s in track.samples) {
      final length = s.size + 7;
      out
        ..add(
          Uint8List.fromList([
            0xFF,
            0xF1,
            (objectType - 1) << 6 | rate << 2 | channels >> 2,
            (channels & 3) << 6 | length >> 11,
            length >> 3 & 0xFF,
            (length & 7) << 5 | 0x1F,
            0xFC,
          ]),
        )
        ..add(Uint8List.fromList(await file.read(s.offset, s.size)));
    }
    return bytesBlob(out.takeBytes(), 'audio/aac');
  }
}

/// Plays a preview's mix through Web Audio, scheduled a little ahead.
class WebPreviewAudio implements PreviewAudio {
  WebPreviewAudio(this._store);

  final WebAudioStore _store;
  static const _chunk = 4800;
  static const _ahead = 0.35;

  web.AudioContext? _context;
  AudioMixer _mixer = AudioMixer();
  RenderPlan? _plan;
  Timer? _timer;
  final List<web.AudioBufferSourceNode> _nodes = [];
  bool _running = false;
  int _startUs = 0;
  double _startTime = 0;
  double _scheduledUntil = 0;
  int _nextSample = 0;

  web.AudioContext _audio() => _context ??= web.AudioContext(
    web.AudioContextOptions(sampleRate: AudioMixer.sampleRate, latencyHint: 'interactive'.toJS),
  );

  @override
  Future<void> start(RenderPlan plan, int positionUs) async {
    await stop();
    final context = _audio();
    if (context.state != 'running') {
      try {
        await context.resume().toDart.timeout(const Duration(milliseconds: 500));
      } on Object {
        // Not allowed yet (no user gesture): the video runs on its own clock.
      }
    }
    if (context.state != 'running') throw StateError('Audio is blocked until the page is used');
    // Sound still decoding joins in when ready (the plan is decoded ahead
    // as it changes, so this is short).
    await _store.prepare(plan).timeout(const Duration(seconds: 3), onTimeout: () => const []);
    _plan = plan;
    _mixer = AudioMixer();
    _startUs = positionUs;
    _nextSample = (positionUs * AudioMixer.sampleRate / 1000000).round();
    _startTime = context.currentTime + 0.08;
    _scheduledUntil = _startTime;
    _running = true;
    _schedule();
    _timer = Timer.periodic(const Duration(milliseconds: 40), (_) => _schedule());
  }

  void _schedule() {
    final context = _context;
    final plan = _plan;
    if (!_running || context == null || plan == null) return;
    while (_scheduledUntil < context.currentTime + _ahead) {
      final mix = _mixer.mix(plan, _nextSample, _chunk, _store.samples);
      final buffer = context.createBuffer(2, _chunk, AudioMixer.sampleRate);
      final left = Float32List(_chunk);
      final right = Float32List(_chunk);
      for (var i = 0; i < _chunk; i++) {
        left[i] = mix[i * 2];
        right[i] = mix[i * 2 + 1];
      }
      buffer
        ..copyToChannel(left.toJS, 0)
        ..copyToChannel(right.toJS, 1);
      final node = context.createBufferSource()..buffer = buffer;
      node.connect(context.destination);
      final when = math.max(_scheduledUntil, context.currentTime);
      node.start(when);
      _nodes.add(node);
      node.onended = ((web.Event _) => _nodes.remove(node)).toJS;
      _scheduledUntil = when + _chunk / AudioMixer.sampleRate;
      _nextSample += _chunk;
    }
  }

  double _latency(web.AudioContext context) {
    final output = context.getProperty<JSNumber?>('outputLatency'.toJS)?.toDartDouble ?? 0;
    return context.baseLatency + output;
  }

  @override
  int? get positionUs {
    final context = _context;
    if (!_running || context == null) return null;
    final heard = context.currentTime - _latency(context) - _startTime;
    return _startUs + (math.max(0, heard) * 1e6).round();
  }

  @override
  Future<void> stop() async {
    _running = false;
    _timer?.cancel();
    _timer = null;
    for (final n in _nodes) {
      try {
        n.stop();
      } on Object {
        // Never started.
      }
    }
    _nodes.clear();
  }

  @override
  void dispose() {
    unawaited(stop());
    final context = _context;
    _context = null;
    if (context != null) unawaited(context.close().toDart);
  }
}
