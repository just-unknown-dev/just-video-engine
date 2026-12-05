import '../time.dart';
import 'clip.dart';
import 'media_asset.dart';
import 'track.dart';

/// Canvas shape presets offered when creating a project.
enum AspectPreset {
  portrait9x16('9:16', 1080, 1920),
  landscape16x9('16:9', 1920, 1080),
  square1x1('1:1', 1080, 1080),
  portrait4x5('4:5', 1080, 1350),
  classic4x3('4:3', 1440, 1080),
  cinema21x9('21:9', 2520, 1080);

  const AspectPreset(this.label, this.width, this.height);

  final String label;
  final int width;
  final int height;

  double get ratio => width / height;
}

class ProjectSettings {
  const ProjectSettings({
    this.width = 1080,
    this.height = 1920,
    this.frameRate = FrameRate.fps30,
    this.backgroundColor = 0xFF000000,
  });

  factory ProjectSettings.forPreset(AspectPreset preset) =>
      ProjectSettings(width: preset.width, height: preset.height);

  final int width;
  final int height;
  final FrameRate frameRate;

  /// ARGB colour shown where no clip covers the canvas.
  final int backgroundColor;

  double get aspectRatio => width / height;

  ProjectSettings copyWith({
    int? width,
    int? height,
    FrameRate? frameRate,
    int? backgroundColor,
  }) => ProjectSettings(
    width: width ?? this.width,
    height: height ?? this.height,
    frameRate: frameRate ?? this.frameRate,
    backgroundColor: backgroundColor ?? this.backgroundColor,
  );

  Map<String, Object?> toJson() => {
    'width': width,
    'height': height,
    'frameRate': frameRate.toJson(),
    'backgroundColor': backgroundColor,
  };

  static ProjectSettings fromJson(Map<String, dynamic>? json) => json == null
      ? const ProjectSettings()
      : ProjectSettings(
          width: (json['width'] as num?)?.toInt() ?? 1080,
          height: (json['height'] as num?)?.toInt() ?? 1920,
          frameRate: FrameRate.fromJson(json['frameRate']),
          backgroundColor:
              (json['backgroundColor'] as num?)?.toInt() ?? 0xFF000000,
        );
}

class Marker {
  const Marker({
    required this.id,
    required this.timeUs,
    this.label = '',
    this.color = 0xFFFFC107,
  });

  final String id;
  final int timeUs;
  final String label;
  final int color;

  Map<String, Object?> toJson() => {
    'id': id,
    'timeUs': timeUs,
    if (label.isNotEmpty) 'label': label,
    'color': color,
  };

  static Marker fromJson(Map<String, dynamic> json) => Marker(
    id: json['id'] as String,
    timeUs: (json['timeUs'] as num).toInt(),
    label: json['label'] as String? ?? '',
    color: (json['color'] as num?)?.toInt() ?? 0xFFFFC107,
  );
}

/// Location of a clip inside a project.
typedef ClipRef = ({Track track, int trackIndex, Clip clip, int clipIndex});

/// The whole editable document. Immutable: every edit produces a new project.
///
/// [tracks] holds every track. Video tracks are drawn in list order (later on
/// top); audio tracks are mixed. The first video track is the main track.
class Project {
  Project({
    required this.id,
    required this.name,
    required this.createdAtMs,
    required this.modifiedAtMs,
    this.settings = const ProjectSettings(),
    Map<String, MediaAsset> assets = const {},
    List<Track> tracks = const [],
    List<Marker> markers = const [],
  }) : assets = Map.unmodifiable(assets),
       tracks = List.unmodifiable(tracks),
       markers = List.unmodifiable(markers);

  final String id;
  final String name;
  final int createdAtMs;
  final int modifiedAtMs;
  final ProjectSettings settings;
  final Map<String, MediaAsset> assets;
  final List<Track> tracks;
  final List<Marker> markers;

  late final int durationUs = tracks.fold(
    0,
    (end, t) => t.endUs > end ? t.endUs : end,
  );

  Iterable<Track> get videoTracks =>
      tracks.where((t) => t.kind == TrackKind.video);
  Iterable<Track> get audioTracks =>
      tracks.where((t) => t.kind == TrackKind.audio);
  Track? get mainTrack => videoTracks.firstOrNull;
  bool get isEmpty => tracks.every((t) => t.isEmpty);

  Track? trackById(String id) {
    for (final t in tracks) {
      if (t.id == id) return t;
    }
    return null;
  }

  int trackIndex(String id) => tracks.indexWhere((t) => t.id == id);

  ClipRef? findClip(String clipId) {
    for (var ti = 0; ti < tracks.length; ti++) {
      final track = tracks[ti];
      for (var ci = 0; ci < track.clips.length; ci++) {
        if (track.clips[ci].id == clipId) {
          return (
            track: track,
            trackIndex: ti,
            clip: track.clips[ci],
            clipIndex: ci,
          );
        }
      }
    }
    return null;
  }

  Clip? clipById(String clipId) => findClip(clipId)?.clip;

  MediaAsset? assetOf(Clip clip) =>
      clip.assetId == null ? null : assets[clip.assetId];

  Iterable<Clip> get allClips => tracks.expand((t) => t.clips);

  Project copyWith({
    String? name,
    int? modifiedAtMs,
    ProjectSettings? settings,
    Map<String, MediaAsset>? assets,
    List<Track>? tracks,
    List<Marker>? markers,
  }) => Project(
    id: id,
    name: name ?? this.name,
    createdAtMs: createdAtMs,
    modifiedAtMs: modifiedAtMs ?? this.modifiedAtMs,
    settings: settings ?? this.settings,
    assets: assets ?? this.assets,
    tracks: tracks ?? this.tracks,
    markers: markers ?? this.markers,
  );

  Project updateTrack(String trackId, Track Function(Track) update) => copyWith(
    tracks: [for (final t in tracks) t.id == trackId ? update(t) : t],
  );

  Project updateClip(String clipId, Clip Function(Clip) update) {
    final ref = findClip(clipId);
    if (ref == null) return this;
    final clips = List<Clip>.of(ref.track.clips);
    clips[ref.clipIndex] = update(ref.clip);
    return updateTrack(ref.track.id, (t) => t.copyWith(clips: clips));
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'createdAtMs': createdAtMs,
    'modifiedAtMs': modifiedAtMs,
    'settings': settings.toJson(),
    'assets': [for (final a in assets.values) a.toJson()],
    'tracks': [for (final t in tracks) t.toJson()],
    if (markers.isNotEmpty) 'markers': [for (final m in markers) m.toJson()],
  };

  static Project fromJson(Map<String, dynamic> json) {
    final assets = [
      for (final a in (json['assets'] as List? ?? const []))
        MediaAsset.fromJson((a as Map).cast<String, dynamic>()),
    ];
    return Project(
      id: json['id'] as String,
      name: json['name'] as String? ?? 'Untitled',
      createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
      modifiedAtMs: (json['modifiedAtMs'] as num?)?.toInt() ?? 0,
      settings: ProjectSettings.fromJson(
        (json['settings'] as Map?)?.cast<String, dynamic>(),
      ),
      assets: {for (final a in assets) a.id: a},
      tracks: [
        for (final t in (json['tracks'] as List? ?? const []))
          Track.fromJson((t as Map).cast<String, dynamic>()),
      ],
      markers: [
        for (final m in (json['markers'] as List? ?? const []))
          Marker.fromJson((m as Map).cast<String, dynamic>()),
      ],
    );
  }
}
