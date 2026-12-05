@TestOn('windows || mac-os || linux')
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/src/desktop/ffmpeg.dart';
import 'package:just_video_engine/src/desktop/media_reader.dart';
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
