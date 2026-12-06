import 'clip.dart';

enum TrackKind {
  /// Holds visual clips (video, images, solids). Later video tracks draw on
  /// top of earlier ones.
  video,

  /// Holds audio-only clips.
  audio;

  static TrackKind fromName(Object? name) =>
      TrackKind.values.firstWhere((k) => k.name == name, orElse: () => video);
}

/// A row of non-overlapping clips, kept sorted by start time.
class Track {
  Track({
    required this.id,
    required this.kind,
    List<Clip> clips = const [],
    this.name = '',
    this.muted = false,
    this.hidden = false,
    this.locked = false,
    this.magnetic = false,
    this.volume = 1,
  }) : clips = List.unmodifiable(
         [...clips]..sort((a, b) => a.startUs.compareTo(b.startUs)),
       );

  final String id;
  final TrackKind kind;
  final List<Clip> clips;
  final String name;
  final bool muted;
  final bool hidden;
  final bool locked;

  /// Magnetic tracks keep their clips packed end to end from time zero, like
  /// the main track in mobile editors: removing or shortening a clip closes
  /// the gap, and moving a clip reorders it.
  final bool magnetic;
  final double volume;

  int get endUs => clips.isEmpty ? 0 : clips.last.endUs;
  bool get isEmpty => clips.isEmpty;

  Clip? clipAt(int timeUs) {
    for (final clip in clips) {
      if (clip.containsTime(timeUs)) return clip;
      if (clip.startUs > timeUs) break;
    }
    return null;
  }

  int indexOfClip(String clipId) => clips.indexWhere((c) => c.id == clipId);

  /// Whether `[startUs, endUs)` is free, optionally ignoring one clip.
  bool isFree(int startUs, int endUs, {String? ignoreClipId}) {
    for (final clip in clips) {
      if (clip.id == ignoreClipId) continue;
      if (clip.startUs < endUs && startUs < clip.endUs) return false;
    }
    return true;
  }

  Track copyWith({
    List<Clip>? clips,
    String? name,
    bool? muted,
    bool? hidden,
    bool? locked,
    bool? magnetic,
    double? volume,
  }) => Track(
    id: id,
    kind: kind,
    clips: clips ?? this.clips,
    name: name ?? this.name,
    muted: muted ?? this.muted,
    hidden: hidden ?? this.hidden,
    locked: locked ?? this.locked,
    magnetic: magnetic ?? this.magnetic,
    volume: volume ?? this.volume,
  );

  /// Packs clips end to end from zero, preserving their order.
  Track packed() {
    final packedClips = packClips(clips);
    for (var i = 0; i < clips.length; i++) {
      if (!identical(packedClips[i], clips[i])) {
        return copyWith(clips: packedClips);
      }
    }
    return this;
  }

  /// Lays [ordered] clips end to end from zero, keeping their list order.
  ///
  /// A clip with a [Clip.transitionIn] starts that much before the previous
  /// clip ends. Transitions are clamped to half of either neighbour so at most
  /// two clips ever overlap, and dropped from the first clip.
  static List<Clip> packClips(List<Clip> ordered) {
    final out = <Clip>[];
    var cursor = 0;
    for (var i = 0; i < ordered.length; i++) {
      var clip = ordered[i];
      var overlap = 0;
      final t = clip.transitionIn;
      if (t != null) {
        if (i == 0) {
          clip = clip.copyWith(transitionIn: null);
        } else {
          final prev = out.last;
          final limit = [
            t.durationUs,
            prev.durationUs ~/ 2,
            clip.durationUs ~/ 2,
          ].reduce((a, b) => a < b ? a : b);
          if (limit < 1000) {
            clip = clip.copyWith(transitionIn: null);
          } else {
            overlap = limit;
            if (limit != t.durationUs) {
              clip = clip.copyWith(transitionIn: t.copyWith(durationUs: limit));
            }
          }
        }
      }
      final start = cursor - overlap;
      if (clip.startUs != start) clip = clip.copyWith(startUs: start);
      out.add(clip);
      cursor = start + clip.durationUs;
    }
    return out;
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'kind': kind.name,
    if (name.isNotEmpty) 'name': name,
    if (muted) 'muted': true,
    if (hidden) 'hidden': true,
    if (locked) 'locked': true,
    if (magnetic) 'magnetic': true,
    if (volume != 1) 'volume': volume,
    'clips': [for (final c in clips) c.toJson()],
  };

  static Track fromJson(Map<String, dynamic> json) => Track(
    id: json['id'] as String,
    kind: TrackKind.fromName(json['kind']),
    name: json['name'] as String? ?? '',
    muted: json['muted'] as bool? ?? false,
    hidden: json['hidden'] as bool? ?? false,
    locked: json['locked'] as bool? ?? false,
    magnetic: json['magnetic'] as bool? ?? false,
    volume: (json['volume'] as num?)?.toDouble() ?? 1,
    clips: [
      for (final c in (json['clips'] as List? ?? const []))
        Clip.fromJson((c as Map).cast<String, dynamic>()),
    ],
  );
}
