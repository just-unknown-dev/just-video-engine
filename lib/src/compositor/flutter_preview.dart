import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:just_video_core/just_video_core.dart';

import '../video_engine.dart';
import 'compositor.dart';

/// Loads what a frame needs (decoded video frames, pictures, LUTs, mattes)
/// for an engine that composites in Flutter.
abstract interface class FrameSourceLoader {
  /// Everything [plan] shows at [timeUs] on a [width]×[height] output.
  Future<CompositorSources> prepare(RenderPlan plan, int timeUs, int width, int height);

  /// Drops decoders and pictures no longer used.
  void trim(RenderPlan plan);

  void dispose();
}

/// A [FrameSourceLoader] that follows playback (media elements that play
/// along instead of seeking for every frame).
abstract interface class PlaybackAwareLoader {
  void setPlaying(bool playing);
}

/// A loader that can show quicker, approximate frames while the playhead is
/// dragged; the exact frame is loaded when the drag ends.
abstract interface class ScrubAwareLoader {
  void setScrubbing(bool scrubbing);
}

/// Plays sound for a preview; its clock leads the video while it plays.
abstract interface class PreviewAudio {
  /// Starts the mix of [plan] at [positionUs]; completes when sound starts.
  Future<void> start(RenderPlan plan, int positionUs);

  /// Position of the sound being heard, or null when not playing.
  int? get positionUs;

  Future<void> stop();

  void dispose();
}

/// A preview for engines without a native renderer: frames are composited
/// with [FrameCompositor] at preview resolution and shown by [view].
class FlutterPreviewSession implements PreviewSession {
  FlutterPreviewSession(this._loader, this._compositor, {this._audio, this.maxSide = 960});

  final FrameSourceLoader _loader;
  final FrameCompositor _compositor;
  final PreviewAudio? _audio;

  /// Longest side of preview frames.
  final int maxSide;

  final ValueNotifier<ui.Image?> frame = ValueNotifier(null);
  final ValueNotifier<PreviewState> _state = ValueNotifier(const PreviewState(isReady: false));

  RenderPlan? _plan;
  int _positionUs = 0;
  bool _playing = false;
  late final Ticker _ticker = Ticker(_onTick);
  final Stopwatch _clock = Stopwatch();
  int _clockBaseUs = 0;
  bool _rendering = false;
  int? _pendingUs;
  int _frameIndex = 0;
  bool _disposed = false;

  @override
  int? get textureId => null;

  @override
  ValueListenable<PreviewState> get state => _state;

  @override
  Widget? view() => _PreviewView(frame);

  @override
  int get estimatedPositionUs => _playing ? _playheadUs() : _positionUs;

  (int, int) _outputSize(RenderPlan plan) {
    final k = math.min(1.0, maxSide / math.max(plan.width, plan.height));
    return (math.max(2, (plan.width * k).round()), math.max(2, (plan.height * k).round()));
  }

  void _emit() {
    final plan = _plan;
    _state.value = PreviewState(
      positionUs: _positionUs,
      durationUs: plan?.durationUs ?? 0,
      isPlaying: _playing,
      isReady: plan != null,
      width: plan?.width ?? 0,
      height: plan?.height ?? 0,
    );
  }

  @override
  Future<void> setPlan(RenderPlan plan, {int? positionUs}) async {
    _plan = plan;
    if (positionUs != null) _positionUs = positionUs;
    _positionUs = _positionUs.clamp(0, plan.durationUs);
    _loader.trim(plan);
    if (_playing) {
      // Restart sound with the new mix at the current position.
      _positionUs = _playheadUs();
      await _startClock();
    }
    _emit();
    _render(_positionUs);
  }

  @override
  Future<void> updateLive(RenderPlan plan) async {
    _plan = plan;
    if (!_playing) _render(_positionUs);
  }

  @override
  Future<void> play() async {
    final plan = _plan;
    if (plan == null || _playing) return;
    if (_positionUs >= plan.durationUs - 1000) _positionUs = 0;
    _playing = true;
    if (_loader case final PlaybackAwareLoader l) l.setPlaying(true);
    await _startClock();
    if (!_ticker.isActive) _ticker.start();
    _emit();
  }

  Future<void> _startClock() async {
    await _audio?.stop();
    _clockBaseUs = _positionUs;
    final plan = _plan;
    if (plan != null && _audio != null) {
      try {
        await _audio.start(plan, _positionUs);
      } on Object catch (e) {
        debugPrint('Preview audio unavailable: $e');
      }
    }
    _clock
      ..reset()
      ..start();
  }

  int _playheadUs() => _audio?.positionUs ?? _clockBaseUs + _clock.elapsedMicroseconds;

  @override
  Future<void> pause() async {
    if (!_playing) return;
    _positionUs = _playheadUs().clamp(0, _plan?.durationUs ?? 0);
    _playing = false;
    if (_loader case final PlaybackAwareLoader l) l.setPlaying(false);
    _ticker.stop();
    _clock.stop();
    await _audio?.stop();
    _emit();
    _render(_positionUs);
  }

  @override
  Future<void> seekTo(int positionUs) async {
    _positionUs = positionUs.clamp(0, _plan?.durationUs ?? 0);
    if (_playing) await _startClock();
    _emit();
    _render(_positionUs);
  }

  @override
  Future<void> setScrubbing(bool enabled) async {
    if (_loader case final ScrubAwareLoader l) {
      l.setScrubbing(enabled);
      // The drag may have shown approximate frames: show the exact one.
      if (!enabled) _render(_positionUs);
    }
  }

  void _onTick(Duration _) {
    final plan = _plan;
    if (plan == null || !_playing) return;
    final t = _playheadUs();
    if (t >= plan.durationUs) {
      _positionUs = plan.durationUs;
      unawaited(pause());
      return;
    }
    _positionUs = t;
    if (!_rendering) _render(t);
    // Position updates for the UI a few times a second.
    if (_frameIndex % 6 == 0) _emit();
  }

  void _render(int timeUs) {
    if (_rendering) {
      _pendingUs = timeUs;
      return;
    }
    final plan = _plan;
    if (plan == null || _disposed) return;
    _rendering = true;
    // Segments end exclusively: at the very end show the last frame.
    timeUs = math.max(0, math.min(timeUs, plan.durationUs - 1));
    final (w, h) = _outputSize(plan);
    _loader
        .prepare(plan, timeUs, w, h)
        .then((sources) {
          if (_disposed) return;
          final image = _compositor.render(_plan ?? plan, timeUs, w, h, sources, frameIndex: _frameIndex++);
          final old = frame.value;
          frame.value = image;
          old?.dispose();
        })
        .catchError((Object e) {
          debugPrint('Preview frame failed: $e');
        })
        .whenComplete(() {
          _rendering = false;
          final pending = _pendingUs;
          _pendingUs = null;
          if (pending != null && !_playing) _render(pending);
        });
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
    _ticker.dispose();
    await _audio?.stop();
    _audio?.dispose();
    _loader.dispose();
    frame.value?.dispose();
    frame.value = null;
  }
}

class _PreviewView extends StatelessWidget {
  const _PreviewView(this.frame);

  final ValueListenable<ui.Image?> frame;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<ui.Image?>(
    valueListenable: frame,
    builder: (context, image, _) => image == null
        ? const SizedBox.expand()
        : RawImage(image: image, fit: BoxFit.contain, filterQuality: FilterQuality.medium),
  );
}
