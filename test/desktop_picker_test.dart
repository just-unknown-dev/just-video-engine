import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/src/desktop/desktop_engine.dart';
import 'package:just_video_engine/src/video_engine.dart';

void main() {
  test('the first file filter shows every kind asked for', () {
    final all = DesktopVideoEngine.typeGroupsFor(MediaPickRequest.all);
    expect(all.map((g) => g.label), ['All media', 'Videos', 'Pictures', 'Audio']);
    expect(all.first.extensions, containsAll(['mp4', 'png', 'mp3', 'wav']));

    final visual = DesktopVideoEngine.typeGroupsFor(MediaPickRequest.visual);
    expect(visual.first.label, 'Videos and pictures');
    expect(visual.first.extensions, containsAll(['mov', 'jpg']));
    expect(visual.first.extensions, isNot(contains('mp3')));

    final sound = DesktopVideoEngine.typeGroupsFor(MediaPickRequest.audioOnly);
    expect(sound.map((g) => g.label), ['Audio']);
  });
}
