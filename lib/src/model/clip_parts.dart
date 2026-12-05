/// Inset crop of the source frame, as fractions of its width/height.
class CropRect {
  const CropRect({
    this.left = 0,
    this.top = 0,
    this.right = 0,
    this.bottom = 0,
  });

  static const none = CropRect();

  final double left;
  final double top;
  final double right;
  final double bottom;

  bool get isNone => left == 0 && top == 0 && right == 0 && bottom == 0;

  /// Visible fraction of the width / height.
  double get widthFactor => (1 - left - right).clamp(0.05, 1.0);
  double get heightFactor => (1 - top - bottom).clamp(0.05, 1.0);

  CropRect copyWith({
    double? left,
    double? top,
    double? right,
    double? bottom,
  }) => CropRect(
    left: left ?? this.left,
    top: top ?? this.top,
    right: right ?? this.right,
    bottom: bottom ?? this.bottom,
  );

  List<double> toJson() => [left, top, right, bottom];

  static CropRect fromJson(Object? json) {
    if (json is! List || json.length != 4) return none;
    final v = [for (final e in json) (e as num).toDouble()];
    return CropRect(left: v[0], top: v[1], right: v[2], bottom: v[3]);
  }

  @override
  bool operator ==(Object other) =>
      other is CropRect &&
      other.left == left &&
      other.top == top &&
      other.right == right &&
      other.bottom == bottom;

  @override
  int get hashCode => Object.hash(left, top, right, bottom);
}

/// Where a reversed clip came from, so reversing again restores it.
class ReversedFrom {
  const ReversedFrom(this.assetId, this.sourceStartUs);

  final String assetId;
  final int sourceStartUs;

  Map<String, Object?> toJson() => {
    'assetId': assetId,
    'sourceStartUs': sourceStartUs,
  };

  static ReversedFrom? fromJson(Object? json) => json is Map
      ? ReversedFrom(
          json['assetId'] as String,
          (json['sourceStartUs'] as num).toInt(),
        )
      : null;
}
