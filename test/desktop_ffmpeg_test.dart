@TestOn('windows || mac-os || linux')
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/src/desktop/ffmpeg.dart';
import 'package:just_video_engine/src/desktop/media_reader.dart';
import 'package:just_video_engine/src/desktop/media_worker.dart';
import 'package:just_video_engine/src/desktop/media_writer.dart';

void main() {
  final ffmpeg = FFmpeg.instanceOrNull;
  final skip = ffmpeg == null ? 'FFmpeg not found: ${FFmpeg.loadError}' : null;

  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('jve_ff'));
  tearDown(() => dir.deleteSync(recursive: true));

  (int, int, int) colourOf(int frame) => ((frame * 4) % 256, 128, 255 - (frame * 4) % 256);

  String writeClip({int frames = 60, int w = 320, int h = 240}) {
    final path = '${dir.path}${Platform.pathSeparator}clip.mp4';
    final writer = MediaWriter.create(path, width: w, height: h, frameRate: 30, videoBitrate: 2000000);
    for (var i = 0; i < frames; i++) {
      final (r, g, b) = colourOf(i);
      final rgba = Uint8List(w * h * 4);
      for (var p = 0; p < w * h; p++) {
        rgba[p * 4] = r;
        rgba[p * 4 + 1] = g;
        rgba[p * 4 + 2] = b;
        rgba[p * 4 + 3] = 255;
      }
      writer.addVideo(rgba, i);
      // 1/30 s of a 440 Hz tone at half scale.
      final samples = Float32List(1600 * 2);
      for (var s = 0; s < 1600; s++) {
        final v = 0.5 * math.sin(2 * math.pi * 440 * (i * 1600 + s) / 48000);
        samples[s * 2] = v;
        samples[s * 2 + 1] = v;
      }
      writer.addAudio(samples);
    }
    writer.finish();
    return path;
  }

  test('reports its version and layout', () {
    final v = ffmpeg!.avcodecVersion() >> 16;
    // ignore: avoid_print
    print('FFmpeg avcodec $v from ${ffmpeg.directory}');
    expect(v, inInclusiveRange(60, 62));
    expect(ffmpeg.layout.streamCodecpar, 16);
    expect(AudioFrameLayout.instance.chLayout, greaterThan(144));
  }, skip: skip);

  test('round-trips video and audio through MP4', () {
    final path = writeClip();
    expect(File(path).lengthSync(), greaterThan(1000));

    final reader = MediaReader.open(path, audio: true);
    try {
      final info = reader.info;
      expect(info.hasVideo, isTrue);
      expect(info.hasAudio, isTrue);
      expect(info.width, 320);
      expect(info.height, 240);
      expect(info.frameRate, closeTo(30, 0.1));
      expect(info.durationUs, closeTo(2000000, 100000));
      expect(info.rotation, 0);

      for (final frame in [0, 31, 59, 12]) {
        final f = reader.frameAt(frame * 1000000 ~/ 30 + 5000)!;
        expect(f.ptsUs, closeTo(frame * 1000000 / 30, 2000), reason: 'frame $frame');
        final centre = (f.height ~/ 2 * f.width + f.width ~/ 2) * 4;
        final (r, g, b) = colourOf(frame);
        expect(f.pixels[centre], closeTo(r, 12), reason: 'red of frame $frame');
        expect(f.pixels[centre + 1], closeTo(g, 12));
        expect(f.pixels[centre + 2], closeTo(b, 12));
      }
      final small = reader.frameAt(500000, maxWidth: 160, maxHeight: 160)!;
      expect((small.width, small.height), (160, 120));

      // One second in: a 0.5 sine has an RMS of ~0.354.
      final samples = reader.readSamples(48000, 4800);
      var sum = 0.0;
      for (var i = 0; i < samples.length; i += 2) {
        sum += samples[i] * samples[i];
      }
      expect(math.sqrt(sum / 4800), closeTo(0.354, 0.03));
      // Sequential reads continue seamlessly.
      final next = reader.readSamples(52800, 480);
      expect(next.any((v) => v != 0), isTrue);
    } finally {
      reader.close();
    }
  }, skip: skip);

  test('an audio reader skips the video stream and still reads sound', () {
    final path = writeClip();
    final reader = MediaReader.open(path, video: false, audio: true);
    try {
      expect(reader.info.hasVideo, isTrue);
      expect(reader.frameAt(0), isNull);
      final samples = reader.readSamples(48000, 4800);
      var sum = 0.0;
      for (var i = 0; i < samples.length; i += 2) {
        sum += samples[i] * samples[i];
      }
      expect(math.sqrt(sum / 4800), closeTo(0.354, 0.03));
    } finally {
      reader.close();
    }
  }, skip: skip);

  // 150 frames at 30 fps; the writer puts a keyframe at least every 2 s
  // (60 frames), and its encoder may add more at cuts.
  int frameOf(RgbaFrame f) => (f.ptsUs * 30 / 1000000).round();
  int timeOf(int frame) => frame * 1000000 ~/ 30 + 5000;

  test('thumbnails use the keyframe at or before a time', () {
    final path = writeClip(frames: 150);
    final reader = MediaReader.open(path, threads: 1, keyframesOnly: true);
    try {
      expect(frameOf(reader.keyframeAt(timeOf(5))!), 0);
      for (final frame in [100, 30, 130, 60, 149]) {
        final f = reader.keyframeAt(timeOf(frame), maxWidth: 160, maxHeight: 160)!;
        final key = frameOf(f);
        expect(key, inInclusiveRange(frame - 60, frame), reason: 'frame $frame');
        expect((f.width, f.height), (160, 120));
        final centre = (f.height ~/ 2 * f.width + f.width ~/ 2) * 4;
        expect(f.pixels[centre], closeTo(colourOf(key).$1, 12), reason: 'picture of frame $key');
        // It is a keyframe: asking for its own time gives it back.
        expect(frameOf(reader.keyframeAt(timeOf(key))!), key);
      }
    } finally {
      reader.close();
    }
  }, skip: skip);

  test('paused frames are exact after any jump', () {
    final path = writeClip(frames: 150);
    final reader = MediaReader.open(path);
    try {
      // Within a GOP, across GOPs, back, and on into the last GOP.
      for (final frame in [10, 25, 70, 50, 119, 121, 149, 3]) {
        final f = reader.frameAt(timeOf(frame))!;
        expect(frameOf(f), frame);
        final centre = (f.height ~/ 2 * f.width + f.width ~/ 2) * 4;
        expect(f.pixels[centre], closeTo(colourOf(frame).$1, 12), reason: 'frame $frame');
      }
    } finally {
      reader.close();
    }
  }, skip: skip);

  test('playing never shows a frame older than the one due', () {
    final path = writeClip(frames: 150);
    final reader = MediaReader.open(path);
    try {
      var last = -1;
      // Steady playback, then a stall that jumps 2.5 s ahead.
      for (final frame in [0, 1, 2, 3, 4, 5, 80, 81, 82, 90, 100]) {
        final f = reader.frameAt(timeOf(frame), playing: true)!;
        expect(frameOf(f), greaterThanOrEqualTo(frame), reason: 'frame $frame');
        expect(frameOf(f), greaterThanOrEqualTo(last), reason: 'playback goes forward');
        last = frameOf(f);
      }
      // Paused again: exact.
      expect(frameOf(reader.frameAt(timeOf(40))!), 40);
    } finally {
      reader.close();
    }
  }, skip: skip);

  test('opens without probing rotation and knows when a frame is near', () {
    final path = writeClip(frames: 150);
    final reader = MediaReader.open(path, probeRotation: false);
    try {
      expect(reader.isNear(timeOf(10)), isFalse, reason: 'nothing decoded yet');
      expect(frameOf(reader.frameAt(timeOf(10))!), 10);
      expect(reader.isNear(timeOf(14)), isTrue);
      expect(reader.isNear(timeOf(9)), isFalse, reason: 'behind needs a seek');
      expect(reader.isNear(timeOf(100)), isFalse, reason: 'far ahead');
    } finally {
      reader.close();
    }
  }, skip: skip);

  test('a drag shows keyframes for jumps and exact frames for small steps', () async {
    final path = writeClip(frames: 150);
    final worker = await MediaWorker.spawn();
    try {
      Future<int> frame(int f, {bool scrubbing = false}) async {
        final got = (await worker.frames([
          (
            key: 'c',
            path: path,
            sourceUs: timeOf(f),
            maxWidth: 160,
            maxHeight: 160,
            playing: false,
            scrubbing: scrubbing,
          ),
        ])).single!;
        return (got.ptsUs * 30 / 1000000).round();
      }

      final jump = await frame(100, scrubbing: true);
      expect(jump, inInclusiveRange(40, 100), reason: 'a keyframe at or before the time');
      final keyed = await frame(jump, scrubbing: true);
      expect(keyed, jump, reason: 'it was a keyframe');
      expect(await frame(110), 110, reason: 'the drag ended: exact');
      expect(await frame(113, scrubbing: true), 113, reason: 'a small step stays exact');
    } finally {
      await worker.release(''); // closes its files before the folder goes
      worker.dispose();
    }
  }, skip: skip);

  test('an MP3 with cover art is sound, not video', () {
    const path = 'test/fixtures/tone_with_cover.mp3'; // 1 s of 440 Hz, 16×16 cover
    expect(String.fromCharCodes(File(path).readAsBytesSync().take(64)), contains('APIC'), reason: 'has a cover');
    final reader = MediaReader.open(path, audio: true);
    try {
      expect(reader.info.hasVideo, isFalse);
      expect(reader.info.hasAudio, isTrue);
      expect(reader.info.durationUs, closeTo(1000000, 100000));
      final samples = reader.readSamples(12000, 4800);
      expect(samples.any((v) => v.abs() > 0.1), isTrue);
    } finally {
      reader.close();
    }
  }, skip: skip);

  test('reads display rotation', () {
    const sample = String.fromEnvironment('JVE_ROTATED_SAMPLE');
    final path = sample.isNotEmpty ? sample : Platform.environment['JVE_ROTATED_SAMPLE'];
    if (path == null || !File(path).existsSync()) {
      markTestSkipped('Set JVE_ROTATED_SAMPLE to a portrait phone video');
      return;
    }
    final reader = MediaReader.open(path);
    try {
      expect(reader.info.rotation, 90);
      expect((reader.info.width, reader.info.height), (1920, 1080));
    } finally {
      reader.close();
    }
  }, skip: skip);
}
