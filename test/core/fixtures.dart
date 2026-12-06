import 'package:just_video_engine/just_video_engine.dart';

const int s = usPerSecond;

MediaAsset video(String id, {int seconds = 10, bool audio = true}) =>
    MediaAsset(
      id: id,
      uri: 'content://media/$id',
      name: '$id.mp4',
      kind: MediaKind.video,
      durationUs: seconds * s,
      width: 1920,
      height: 1080,
      hasAudio: audio,
      hasVideo: true,
    );

MediaAsset image(String id) => MediaAsset(
  id: id,
  uri: 'content://media/$id',
  name: '$id.jpg',
  kind: MediaKind.image,
  width: 1000,
  height: 1000,
  hasVideo: true,
);

MediaAsset audio(String id, {int seconds = 30}) => MediaAsset(
  id: id,
  uri: 'content://media/$id',
  name: '$id.m4a',
  kind: MediaKind.audio,
  durationUs: seconds * s,
  hasAudio: true,
);

Project emptyProject() => Placement.ensureMainTrack(
  Project(id: 'p', name: 'Test', createdAtMs: 0, modifiedAtMs: 0),
);

/// Project with clips of 4s, 6s and 5s back to back on the main track.
({Project project, List<String> ids}) mainTrackProject() {
  final add = AddMedia([
    video('a', seconds: 4),
    video('b', seconds: 6),
    video('c', seconds: 5),
  ], atUs: 0);
  return (project: add.apply(emptyProject()), ids: add.clipIds);
}

List<(int, int)> spans(Track track) => [
  for (final c in track.clips) (c.startUs ~/ 1000, c.endUs ~/ 1000),
];
