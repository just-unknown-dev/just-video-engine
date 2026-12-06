import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';

import 'fixtures.dart';

void main() {
  group('Source monitor edits', () {
    test(
      'insert splits the main track at the playhead and pushes the rest along',
      () {
        final (:project, :ids) = mainTrackProject();
        final edit = EditSourceRange(
          asset: video('src', seconds: 20),
          sourceStartUs: 2 * s,
          sourceEndUs: 5 * s,
          atUs: 6 * s,
          mode: SourceEditMode.insert,
        );
        final main = edit.apply(project).mainTrack!;
        // a 0-4, b split at 6 (4-6 | inserted 6-9 | 9-13), c 13-18.
        expect(spans(main), [
          (0, 4000),
          (4000, 6000),
          (6000, 9000),
          (9000, 13000),
          (13000, 18000),
        ]);
        final inserted = main.clips[2];
        expect(inserted.id, edit.clipId);
        expect(inserted.sourceStartUs, 2 * s);
        expect(inserted.durationUs, 3 * s);
        // The second half of b continues from where the first half stopped.
        expect(main.clips[3].sourceStartUs, 2 * s);
      },
    );

    test('overwrite replaces the covered span; the track keeps its length', () {
      final (:project, :ids) = mainTrackProject();
      final edit = EditSourceRange(
        asset: video('src', seconds: 20),
        sourceStartUs: 0,
        sourceEndUs: 4 * s,
        atUs: 3 * s,
        mode: SourceEditMode.overwrite,
      );
      final main = edit.apply(project).mainTrack!;
      // a 0-3, new 3-7, b's remainder 7-10, c 10-15.
      expect(spans(main), [
        (0, 3000),
        (3000, 7000),
        (7000, 10000),
        (10000, 15000),
      ]);
      expect(main.clips.last.endUs, project.mainTrack!.clips.last.endUs);
      expect(main.clips[2].sourceStartUs, 3 * s);
    });

    test('at the end of the main track the range is appended', () {
      final (:project, :ids) = mainTrackProject();
      final edit = EditSourceRange(
        asset: video('src'),
        sourceStartUs: s,
        sourceEndUs: 3 * s,
        atUs: 40 * s,
        mode: SourceEditMode.overwrite,
      );
      expect(spans(edit.apply(project).mainTrack!).last, (15000, 17000));
    });

    test('audio goes to a sound track, made when there is none', () {
      final project = emptyProject();
      final edit = EditSourceRange(
        asset: audio('song'),
        sourceStartUs: 10 * s,
        sourceEndUs: 20 * s,
        atUs: 2 * s,
        mode: SourceEditMode.insert,
      );
      final p = edit.apply(project);
      final track = p.tracks.firstWhere((t) => t.kind == TrackKind.audio);
      expect(spans(track), [(2000, 12000)]);
      expect(track.clips.single.sourceStartUs, 10 * s);
    });

    test('insert on a free track pushes later clips by the range', () {
      final base = EditSourceRange(
        asset: audio('one'),
        sourceStartUs: 0,
        sourceEndUs: 4 * s,
        atUs: 0,
        mode: SourceEditMode.overwrite,
      ).apply(emptyProject());
      final p = EditSourceRange(
        asset: audio('two'),
        sourceStartUs: 0,
        sourceEndUs: 2 * s,
        atUs: s,
        mode: SourceEditMode.insert,
      ).apply(base);
      final track = p.tracks.firstWhere((t) => t.kind == TrackKind.audio);
      expect(spans(track), [(0, 1000), (1000, 3000), (3000, 6000)]);
    });

    test('a still keeps the default still length', () {
      final edit = EditSourceRange(
        asset: image('pic'),
        sourceStartUs: 0,
        sourceEndUs: 0,
        atUs: 0,
        mode: SourceEditMode.insert,
      );
      expect(
        edit.apply(emptyProject()).mainTrack!.clips.single.durationUs,
        3 * s,
      );
    });
  });
}
