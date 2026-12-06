import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';

import 'fixtures.dart';

void main() {
  group('FrameRate', () {
    test('snaps to frame boundaries', () {
      const rate = FrameRate.fps30;
      expect(rate.frameDurationUs, 33333);
      expect(rate.snap(50000), 66667);
      expect(rate.frameAt(1 * s), 30);
      expect(FrameRate.ntsc30.fps, closeTo(29.97, 0.001));
    });

    test('round-trips through json', () {
      expect(FrameRate.fromJson(FrameRate.ntsc30.toJson()), FrameRate.ntsc30);
      expect(FrameRate.fromJson(FrameRate.fps60.toJson()), FrameRate.fps60);
    });
  });

  test('formatClock and formatTimecode', () {
    expect(formatClock(75 * s), '01:15');
    expect(formatClock(3725 * s + 400000, tenths: true), '1:02:05.4');
    expect(formatTimecode(61 * s + 500000, FrameRate.fps30), '00:01:01:15');
  });

  group('AnimatedValue', () {
    const curve = AnimatedValue(0, [
      Keyframe(0, 0),
      Keyframe(1000, 10, easing: Easing.hold),
      Keyframe(2000, 20),
    ]);

    test('interpolates between keyframes', () {
      expect(curve.at(-5), 0);
      expect(curve.at(500), 5);
      expect(curve.at(1500), 10, reason: 'hold easing');
      expect(curve.at(5000), 20);
      expect(const AnimatedValue(3).at(99), 3);
    });

    test('setKeyframe replaces or inserts in order', () {
      final edited = curve.setKeyframe(1500, 15).setKeyframe(1000, 11);
      expect(edited.keyframes.map((k) => k.timeUs), [0, 1000, 1500, 2000]);
      expect(edited.keyframes[1].value, 11);
      expect(edited.keyframes[1].easing, Easing.hold, reason: 'easing kept');
    });

    test('removing the last keyframe keeps the value', () {
      const single = AnimatedValue(0, [Keyframe(100, 7)]);
      expect(single.removeKeyframeNear(100), const AnimatedValue(7));
    });

    test('round-trips through json', () {
      expect(AnimatedValue.fromJson(curve.toJson()), curve);
      expect(AnimatedValue.fromJson(2.5), const AnimatedValue(2.5));
    });
  });

  group('SnapTargets', () {
    test('finds the nearest edge within the threshold', () {
      final (:project, ids: _) = mainTrackProject();
      final targets = SnapTargets.of(project, playheadUs: 7 * s);
      expect(targets.snap(4 * s + 100000, 200000), 4 * s);
      expect(targets.snap(5 * s, 200000), isNull);
      expect(targets.snap(7 * s - 50000, 200000), 7 * s);
      final span = targets.snapSpan(2 * s + 90000, 2 * s, 100000);
      expect(span.startUs, 2 * s, reason: 'tail snapped to 4s');
    });
  });

  group('EditHistory', () {
    test('undo and redo restore exact snapshots', () {
      final history = EditHistory();
      final p0 = emptyProject();
      final add = AddMedia([video('a')], atUs: 0);
      final p1 = add.apply(p0);
      history.record(p0, p1, add.label);
      final p2 = DeleteClips({add.clipIds.single}).apply(p1);
      history.record(p1, p2, 'Delete');

      expect(history.undoLabel, 'Delete');
      expect(history.undo(), same(p1));
      expect(history.undo(), same(p0));
      expect(history.undo(), isNull);
      expect(history.redo(), same(p1));
      expect(history.canRedo, isTrue);

      // A new edit drops the redo stack.
      history.record(p1, p0, 'Other');
      expect(history.canRedo, isFalse);
    });

    test('coalesces rapid edits with the same key', () {
      final history = EditHistory();
      final p0 = emptyProject();
      final p1 = const RenameProject('A').apply(p0);
      final p2 = const RenameProject('AB').apply(p1);
      history.record(p0, p1, 'Rename', coalesceKey: 'name', nowMs: 0);
      history.record(p1, p2, 'Rename', coalesceKey: 'name', nowMs: 100);
      expect(history.length, 1);
      expect(history.undo(), same(p0));
    });
  });

  group('ProjectCodec', () {
    test('round-trips a project', () {
      final (:project, :ids) = mainTrackProject();
      final edited = UpdateClip(
        ids[0],
        (c) => c.copyWith(
          effects: [EffectCatalog.gaussianBlur.create('e1')],
          transform: c.transform.copyWith(
            x: const AnimatedValue(0, [Keyframe(0, 0), Keyframe(s, 0.5)]),
            fit: FitMode.fill,
          ),
        ),
      ).apply(AddMarker(2 * s, label: 'beat').apply(project));
      final decoded = ProjectCodec.decodeString(
        ProjectCodec.encodeString(edited),
      );
      expect(
        ProjectCodec.encodeString(decoded),
        ProjectCodec.encodeString(edited),
      );
      expect(
        decoded.clipById(ids[0])!.transform.x.at(s ~/ 2),
        closeTo(0.25, 1e-9),
      );
      expect(decoded.markers.single.label, 'beat');
    });

    test('rejects newer formats and foreign files', () {
      expect(
        () => ProjectCodec.decode({
          'format': ProjectCodec.format,
          'version': 99,
          'project': {},
        }),
        throwsA(isA<ProjectFormatException>()),
      );
      expect(
        () => ProjectCodec.decode({'format': 'x'}),
        throwsA(isA<ProjectFormatException>()),
      );
    });
  });

  group('RenderPlan', () {
    test('compiles tracks into layers and resolves assets', () {
      final (:project, :ids) = mainTrackProject();
      var p = AddMedia([audio('m')], atUs: s).apply(project);
      p = UpdateClip(ids[1], (c) => c.copyWith(muted: true)).apply(p);
      final plan = RenderPlan.compile(p);
      expect(plan.durationUs, 31 * s);
      expect(plan.videoLayers.single.segments.length, 3);
      final b = plan.videoLayers.single.segments[1];
      expect(b.kind, SegmentKind.video);
      expect(b.includeAudio, isFalse);
      expect(b.displayWidth, 1920);
      expect(plan.audioLayers.single.segments.single.startUs, s);
    });

    test('hidden video tracks keep only their sound', () {
      final (:project, ids: _) = mainTrackProject();
      final p = UpdateTrack(
        project.mainTrack!.id,
        (t) => t.copyWith(hidden: true),
      ).apply(project);
      final plan = RenderPlan.compile(p);
      expect(plan.videoLayers, isEmpty);
      expect(
        plan.audioLayers.single.segments.every(
          (s) => s.kind == SegmentKind.audio,
        ),
        isTrue,
      );
    });

    test('track volume scales clip volume', () {
      final (:project, ids: _) = mainTrackProject();
      final p = UpdateTrack(
        project.mainTrack!.id,
        (t) => t.copyWith(volume: 0.5),
      ).apply(project);
      expect(
        RenderPlan.compile(p).videoLayers.single.segments.first.volume.value,
        0.5,
      );
    });
  });
}
