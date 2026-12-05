/// Transitions between adjacent clips on the main track.
///
/// They work like mobile editors: the incoming clip overlaps the end of the
/// previous one by [Transition.durationUs], so no extra source media
/// ("handles") is needed, and the timeline gets shorter by that amount.
enum TransitionType {
  dissolve('Dissolve'),
  dipBlack('Dip to black'),
  pushLeft('Push left'),
  pushRight('Push right'),
  pushUp('Push up'),
  pushDown('Push down'),
  zoomIn('Zoom in'),
  zoomOut('Zoom out'),
  spin('Spin');

  const TransitionType(this.label);

  final String label;

  static TransitionType fromName(Object? name) => TransitionType.values
      .firstWhere((t) => t.name == name, orElse: () => TransitionType.dissolve);
}

class Transition {
  const Transition(this.type, this.durationUs);

  static const int defaultDurationUs = 500000;
  static const int minDurationUs = 100000;

  final TransitionType type;
  final int durationUs;

  Transition copyWith({TransitionType? type, int? durationUs}) =>
      Transition(type ?? this.type, durationUs ?? this.durationUs);

  Map<String, Object?> toJson() => {
    'type': type.name,
    'durationUs': durationUs,
  };

  static Transition? fromJson(Object? json) {
    if (json is! Map) return null;
    return Transition(
      TransitionType.fromName(json['type']),
      (json['durationUs'] as num?)?.toInt() ?? defaultDurationUs,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is Transition &&
      other.type == type &&
      other.durationUs == durationUs;

  @override
  int get hashCode => Object.hash(type, durationUs);
}
