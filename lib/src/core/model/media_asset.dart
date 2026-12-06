enum MediaKind {
  video,
  audio,
  image;

  bool get isVisual => this != MediaKind.audio;

  static MediaKind fromName(Object? name) => MediaKind.values.firstWhere(
    (k) => k.name == name,
    orElse: () => MediaKind.video,
  );
}

/// A source file referenced by clips. Clips point at assets by [id], so one
/// import can be used by any number of clips.
class MediaAsset {
  const MediaAsset({
    required this.id,
    required this.uri,
    required this.name,
    required this.kind,
    this.durationUs = 0,
    this.width = 0,
    this.height = 0,
    this.rotation = 0,
    this.frameRate = 0,
    this.hasAudio = false,
    this.hasVideo = false,
    this.sizeBytes = 0,
    this.mimeType,
    this.colorTransfer,
  });

  final String id;

  /// Platform URI (`content://…` on Android, `file://…` on desktop).
  final String uri;
  final String name;
  final MediaKind kind;

  /// Zero for still images, which can be stretched to any length.
  final int durationUs;

  /// Coded size, before [rotation] is applied.
  final int width;
  final int height;

  /// Clockwise display rotation in degrees: 0, 90, 180 or 270.
  final int rotation;
  final double frameRate;
  final bool hasAudio;
  final bool hasVideo;
  final int sizeBytes;
  final String? mimeType;

  /// `hlg` or `pq` for HDR video; null for SDR.
  final String? colorTransfer;

  bool get isHdr => colorTransfer == 'hlg' || colorTransfer == 'pq';

  /// This video as previews see it when it plays from the proxy at [uri]
  /// (a small SDR copy made for editing).
  MediaAsset withProxy(String uri) => MediaAsset(
    id: id,
    uri: uri,
    name: name,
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
  );

  bool get isStill => kind == MediaKind.image;
  int get displayWidth => rotation % 180 == 0 ? width : height;
  int get displayHeight => rotation % 180 == 0 ? height : width;
  double get aspectRatio =>
      displayHeight == 0 ? 16 / 9 : displayWidth / displayHeight;

  MediaAsset copyWith({String? uri, String? name}) => MediaAsset(
    id: id,
    uri: uri ?? this.uri,
    name: name ?? this.name,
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

  Map<String, Object?> toJson() => {
    'id': id,
    'uri': uri,
    'name': name,
    'kind': kind.name,
    'durationUs': durationUs,
    'width': width,
    'height': height,
    if (rotation != 0) 'rotation': rotation,
    if (frameRate != 0) 'frameRate': frameRate,
    'hasAudio': hasAudio,
    'hasVideo': hasVideo,
    if (sizeBytes != 0) 'sizeBytes': sizeBytes,
    if (mimeType != null) 'mimeType': mimeType,
    if (colorTransfer != null) 'colorTransfer': colorTransfer,
  };

  static MediaAsset fromJson(Map<String, dynamic> json) => MediaAsset(
    id: json['id'] as String,
    uri: json['uri'] as String,
    name: json['name'] as String? ?? '',
    kind: MediaKind.fromName(json['kind']),
    durationUs: (json['durationUs'] as num?)?.toInt() ?? 0,
    width: (json['width'] as num?)?.toInt() ?? 0,
    height: (json['height'] as num?)?.toInt() ?? 0,
    rotation: (json['rotation'] as num?)?.toInt() ?? 0,
    frameRate: (json['frameRate'] as num?)?.toDouble() ?? 0,
    hasAudio: json['hasAudio'] as bool? ?? false,
    hasVideo: json['hasVideo'] as bool? ?? false,
    sizeBytes: (json['sizeBytes'] as num?)?.toInt() ?? 0,
    mimeType: json['mimeType'] as String?,
    colorTransfer: json['colorTransfer'] as String?,
  );
}
