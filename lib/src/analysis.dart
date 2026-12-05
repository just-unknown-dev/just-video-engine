import 'package:flutter/foundation.dart';

/// A long-running on-device analysis (scene cuts, captions, mattes…).
abstract class AnalysisJob<T> {
  /// 0..1.
  ValueListenable<double> get progress;

  /// The result; throws [AnalysisCancelled] if cancelled, or a
  /// `VideoEngineException` if the analysis failed.
  Future<T> get result;

  Future<void> cancel();
}

class AnalysisCancelled implements Exception {
  const AnalysisCancelled();

  @override
  String toString() => 'Cancelled';
}

/// A recognised phrase, in source time of the analysed media.
@immutable
class CaptionSegment {
  const CaptionSegment({required this.startUs, required this.endUs, required this.text});

  final int startUs;
  final int endUs;
  final String text;

  static CaptionSegment fromMap(Map<Object?, Object?> m) => CaptionSegment(
    startUs: (m['startUs'] as num).toInt(),
    endUs: (m['endUs'] as num).toInt(),
    text: m['text'] as String,
  );
}

/// Captions of one analysis, and whether they were recognised on the device.
@immutable
class Transcript {
  const Transcript(this.segments, {required this.onDevice});

  final List<CaptionSegment> segments;
  final bool onDevice;
}

/// Where something is in a frame at [timeUs] (source time): centre and size
/// as fractions of the displayed frame (0..1, y down).
@immutable
class FramePoint {
  const FramePoint({
    required this.timeUs,
    required this.x,
    required this.y,
    this.w = 0,
    this.h = 0,
    this.confidence = 1,
  });

  final int timeUs;
  final double x;
  final double y;
  final double w;
  final double h;
  final double confidence;

  static FramePoint fromMap(Map<Object?, Object?> m) => FramePoint(
    timeUs: (m['timeUs'] as num).toInt(),
    x: (m['x'] as num).toDouble(),
    y: (m['y'] as num).toDouble(),
    w: (m['w'] as num?)?.toDouble() ?? 0,
    h: (m['h'] as num?)?.toDouble() ?? 0,
    confidence: (m['confidence'] as num?)?.toDouble() ?? 1,
  );
}

/// A text-to-speech voice installed on the device.
@immutable
class SpeechVoice {
  const SpeechVoice({required this.id, required this.locale, required this.language, required this.offline});

  final String id;
  final String locale;
  final String language;

  /// Works without a network connection.
  final bool offline;

  static SpeechVoice fromMap(Map<Object?, Object?> m) => SpeechVoice(
    id: m['id'] as String,
    locale: m['locale'] as String,
    language: m['language'] as String? ?? '',
    offline: m['offline'] as bool? ?? true,
  );
}
