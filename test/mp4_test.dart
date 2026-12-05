import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';
import 'package:just_video_engine/src/media/mp4.dart';

Future<List<Mp4Track>> readBack(Uint8List file) async => (await Mp4Reader.read(
  (offset, length) async => Uint8List.sublistView(file, offset, math.min(file.length, offset + length)),
  file.length,
))!;

void main() {
  test('muxed H.264 and AAC read back with timing, sync samples and configs', () async {
    final avcC = Uint8List.fromList([1, 0x64, 0, 0x28, 0xFF, 0xE1, 0, 4, 0x67, 0x64, 0, 0x28, 1, 0, 2, 0x68, 0xEE]);
    final mux = Mp4Muxer();
    final v = mux.addVideoTrack(width: 1280, height: 720, avcC: avcC);
    final a = mux.addAudioTrack(
      sampleRate: 48000,
      channels: 2,
      codec: 'mp4a',
      config: Uint8List.fromList([0x11, 0x90]),
    );
    // Decode order I P B B P B B (presentation 0 3 1 2 6 4 5), 30 fps.
    const order = [0, 3, 1, 2, 6, 4, 5];
    for (var i = 0; i < order.length; i++) {
      mux.addSample(
        v,
        Uint8List.fromList(List.filled(10 + i, i)),
        ptsUs: (order[i] * 1000000 / 30).round(),
        durationUs: 33333,
        isSync: i == 0,
      );
    }
    for (var i = 0; i < 5; i++) {
      mux.addSample(a, Uint8List.fromList(List.filled(20, 100 + i)), ptsUs: i * 21333, durationUs: 21333, isSync: true);
    }
    final file = mux.finish();
    expect(String.fromCharCodes(file.sublist(4, 8)), 'ftyp');

    final tracks = await readBack(file);
    final video = tracks.firstWhere((t) => t.handler == 'vide');
    final audio = tracks.firstWhere((t) => t.handler == 'soun');
    expect(video.codec, 'avc1');
    expect((video.width, video.height, video.rotation), (1280, 720, 0));
    expect(video.config, avcC);
    expect(video.samples.length, order.length);
    for (var i = 0; i < order.length; i++) {
      final s = video.samples[i];
      expect(
        Uint8List.sublistView(file, s.offset, s.offset + s.size),
        List.filled(10 + i, i),
        reason: 'sample $i bytes',
      );
      expect(s.isSync, i == 0);
      // Presentation times survive the reordering (edit list skips the
      // decode delay), to the 90 kHz tick.
      expect(video.ptsUs(i), closeTo(order[i] * 1000000 / 30, 12));
    }
    expect(video.frameRate, closeTo(30, 0.5));

    expect(audio.codec, 'mp4a');
    expect((audio.channels, audio.sampleRate), (2, 48000));
    expect(audio.config, [0x11, 0x90]);
    expect(audio.samples.length, 5);
    expect(file[audio.samples[3].offset], 103);
  });

  test('media URIs of job paths', () {
    expect(mediaUriOfPath('/data/user/0/app/files/x.mp4'), startsWith('file:///'));
    expect(mediaUriOfPath(r'C:\Users\me\x.mp4'), startsWith('file:///'));
    expect(mediaUriOfPath('opfs:jve_media/x.mp4'), 'opfs:jve_media/x.mp4');
  });
}
