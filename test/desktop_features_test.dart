@TestOn('windows || mac-os || linux')
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/src/desktop/desktop_analysis.dart';
import 'package:just_video_engine/src/desktop/desktop_speech.dart';
import 'package:just_video_engine/src/desktop/ffmpeg.dart';
import 'package:just_video_engine/src/desktop/media_worker.dart';
import 'package:just_video_engine/src/desktop/media_writer.dart';

void main() {
  final skip = FFmpeg.instanceOrNull == null ? 'FFmpeg not found' : null;
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('jve_feat'));
  tearDown(() => dir.deleteSync(recursive: true));

  String video(String name, Uint8List Function(int frame) frame, {int frames = 90, int w = 160, int h = 120}) {
    final path = '${dir.path}${Platform.pathSeparator}$name.mp4';
    final writer = MediaWriter.create(path, width: w, height: h, frameRate: 30, videoBitrate: 1500000, audio: false);
    for (var i = 0; i < frames; i++) {
      writer.addVideo(frame(i), i);
    }
    writer.finish();
    return path;
  }

  Uint8List solid(int r, int g, int b, {int w = 160, int h = 120}) {
    final out = Uint8List(w * h * 4);
    for (var p = 0; p < w * h; p++) {
      out
        ..[p * 4] = r
        ..[p * 4 + 1] = g
        ..[p * 4 + 2] = b
        ..[p * 4 + 3] = 255;
    }
    return out;
  }

  test('finds hard cuts', () {
    final path = video(
      'cuts',
      (i) => i < 30 ? solid(200, 30, 30) : (i < 60 ? solid(20, 40, 220) : solid(240, 240, 240)),
    );
    final cuts = detectScenesTask((path, 0, 3000000, 0.5), (_) {});
    expect(cuts, hasLength(2));
    expect(cuts[0], closeTo(1000000, 120000));
    expect(cuts[1], closeTo(2000000, 120000));
  }, skip: skip);

  test('follows a moving square', () {
    // A bright square moving right over a noisy background.
    final rnd = math.Random(3);
    final noise = Uint8List.fromList([for (var i = 0; i < 160 * 120; i++) 40 + rnd.nextInt(60)]);
    final path = video('track', (i) {
      final out = Uint8List(160 * 120 * 4);
      final sx = 20 + i; // one pixel per frame
      for (var y = 0; y < 120; y++) {
        for (var x = 0; x < 160; x++) {
          final inside = x >= sx && x < sx + 24 && y >= 48 && y < 72;
          final v = inside ? 230 - ((x - sx) * 3) : noise[y * 160 + x];
          final p = (y * 160 + x) * 4;
          out
            ..[p] = v
            ..[p + 1] = v
            ..[p + 2] = v
            ..[p + 3] = 255;
        }
      }
      return out;
    }, frames: 60);
    final points = trackRegionTask((path, 0, 2000000, (20 + 12) / 160, 60 / 120, 24 / 160, 24 / 120, 15.0), (_) {});
    expect(points.length, greaterThan(20));
    final last = points.last;
    // After ~1.9 s the square moved ~57 px: centre ≈ (32 + 57) / 160.
    expect(last.x, closeTo((32 + last.timeUs * 30 / 1000000) / 160, 0.05));
    expect(last.y, closeTo(0.5, 0.05));
  }, skip: skip);

  test(
    'speaks and transcribes with the system speech engine',
    () async {
      if (!Platform.isWindows) {
        markTestSkipped('Dictation is Windows-only');
        return;
      }
      final voices = await DesktopSpeech.voices();
      expect(voices, isNotEmpty);
      final wav = await DesktopSpeech.synthesize(
        'Welcome to the video editor. This is a test of automatic captions.',
        '${dir.path}${Platform.pathSeparator}tts.wav',
        voice: voices.firstWhere((v) => v.locale == 'en-US', orElse: () => voices.first).id,
      );
      expect(File(wav).lengthSync(), greaterThan(10000));
      final worker = await MediaWorker.spawn();
      try {
        final info = await worker.probe(wav);
        expect(info.durationUs, greaterThan(2000000));
        final speech = '${dir.path}${Platform.pathSeparator}speech16k.wav';
        final duration = await worker.speechWav(wav, 0, info.durationUs, speech);
        final segments = await DesktopSpeech.recognize(speech, duration, language: 'en-US');
        final text = segments.map((s) => s.text.toLowerCase()).join(' ');
        // ignore: avoid_print
        print('recognised: $text ${[for (final s in segments) (s.startUs, s.endUs)]}');
        expect(text, contains('video'));
        expect(segments.first.startUs, lessThan(1500000));
      } finally {
        worker.dispose();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
