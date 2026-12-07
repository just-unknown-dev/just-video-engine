@TestOn('windows || mac-os || linux')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';
import 'package:just_video_engine/src/desktop/desktop_generation.dart';
import 'package:just_video_engine/src/desktop/ffmpeg.dart';
import 'package:just_video_engine/src/desktop/media_reader.dart';
import 'package:just_video_engine/src/desktop/sd_runtime.dart';

void main() {
  group('pictures for the runtime', () {
    // 4×2 RGBA: left half red, right half blue.
    Uint8List redBlue() {
      final p = Uint8List(4 * 2 * 4);
      for (var y = 0; y < 2; y++) {
        for (var x = 0; x < 4; x++) {
          final i = (y * 4 + x) * 4;
          p[i] = x < 2 ? 255 : 0;
          p[i + 2] = x < 2 ? 0 : 255;
          p[i + 3] = 255;
        }
      }
      return p;
    }

    test('cover keeps the centre and fills the frame', () {
      // 4×2 into 2×2: the middle columns (red | blue).
      final rgb = coverRgb(redBlue(), 4, 2, 0, 2, 2);
      expect(rgb.length, 2 * 2 * 3);
      expect(rgb[0], greaterThan(200)); // left pixel red
      expect(rgb[3 + 2], greaterThan(200)); // right pixel blue
    });

    test('rotation turns the picture upright first', () {
      // Turned 90° clockwise, the red half is on top.
      final rgb = coverRgb(redBlue(), 4, 2, 90, 2, 4);
      expect(rgb[0], greaterThan(200));
      expect(rgb[2], lessThan(50));
      final bottom = (3 * 2) * 3;
      expect(rgb[bottom + 2], greaterThan(200));
    });

    test('RGB frames become RGBA of an even size', () {
      final rgb = Uint8List.fromList([
        for (var i = 0; i < 3 * 3; i++) ...[10, 20, 30],
      ]);
      final rgba = rgbaOf(rgb, 3, 3, 3, 3, 3);
      expect(rgba.length, 2 * 2 * 4);
      expect(rgba.sublist(0, 4), [10, 20, 30, 255]);
    });
  });

  test('sound is resampled to 48 kHz stereo', () {
    final mono = Float32List.fromList(List.filled(24000, 0.5));
    final out = stereo48k(mono, 1, 24000);
    expect(out.length, 48000 * 2);
    expect(out[0], 0.5);
    expect(out[1], 0.5);
    final stereo = Float32List.fromList([
      for (var i = 0; i < 44100; i++) ...[0.25, -0.25],
    ]);
    final out2 = stereo48k(stereo, 2, 44100);
    expect(out2.length, 48000 * 2);
    expect(out2[2], closeTo(0.25, 1e-6));
    expect(out2[3], closeTo(-0.25, 1e-6));
  });

  test('device kinds', () {
    expect(GenerationDevice.kindOf('CUDA0', 'NVIDIA GeForce RTX 4060 Laptop GPU'), GenerationDeviceKind.gpu);
    expect(GenerationDevice.kindOf('Vulkan1', 'Intel(R) UHD Graphics 770'), GenerationDeviceKind.integratedGpu);
    expect(GenerationDevice.kindOf('Vulkan0', 'Intel(R) Arc(TM) A770 Graphics'), GenerationDeviceKind.gpu);
    expect(GenerationDevice.kindOf('Vulkan0', 'AMD Radeon(TM) Graphics'), GenerationDeviceKind.integratedGpu);
    expect(GenerationDevice.kindOf('Vulkan0', 'AMD Radeon RX 7800 XT'), GenerationDeviceKind.gpu);
    expect(GenerationDevice.kindOf('MTL0', 'Apple M3 Pro'), GenerationDeviceKind.unifiedGpu);
    expect(GenerationDevice.kindOf('CPU', 'Intel Core i7'), GenerationDeviceKind.cpu);
  });

  // A real generation, when a runtime and a small Wan model are given:
  // JVE_SD_RUNTIME (folder), JVE_SD_DIFFUSION, JVE_SD_T5, JVE_SD_TAE (files).
  final env = Platform.environment;
  final runtime = env['JVE_SD_RUNTIME'];
  final skip = runtime == null
      ? 'Set JVE_SD_RUNTIME, JVE_SD_DIFFUSION, JVE_SD_T5 and JVE_SD_TAE to run a generation'
      : FFmpeg.instanceOrNull == null
      ? 'FFmpeg not found'
      : null;

  test(
    'lists devices and generates a short clip',
    () async {
      final sd = SdRuntime.load(runtime!);
      final devices = sd.devices();
      // ignore: avoid_print
      print('runtime ${sd.version}: ${devices.join(', ')}');
      expect(devices, isNotEmpty);

      final gpu = GenerationSupport(runtimeLoaded: true, devices: devices).bestGpu;
      final out = '${Directory.systemTemp.createTempSync('jve_gen').path}${Platform.pathSeparator}clip.mp4';
      final job = DesktopGenerationJob.start(
        VideoGenerationRequest(
          runtimeDirectory: runtime,
          diffusionModel: env['JVE_SD_DIFFUSION']!,
          textEncoder: env['JVE_SD_T5'],
          tinyVae: env['JVE_SD_TAE'],
          prompt: 'a red fox trotting through fresh snow in a pine forest, soft morning light',
          width: 320,
          height: 192,
          frames: 9,
          fps: 16,
          steps: 10,
          flowShift: 3,
          seed: 42,
          device: gpu?.name,
        ),
        out,
      );
      final stages = <GenerationPhase>{};
      job.stage.addListener(() => stages.add(job.stage.value.phase));
      final video = await job.result;
      // ignore: avoid_print
      print('${video.uri} ${video.width}x${video.height} ${video.frames} frames in ${video.elapsedMs} ms; $stages');
      expect(video.frames, 9);
      expect(stages, containsAll([GenerationPhase.sampling, GenerationPhase.saving]));
      expect(job.progress.value, 1);
      final reader = MediaReader.open(Uri.parse(video.uri).toFilePath());
      try {
        expect(reader.info.width, 320);
        expect(reader.info.height, 192);
      } finally {
        reader.close();
      }
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );

  test(
    'cancelling stops a generation',
    () async {
      final out = '${Directory.systemTemp.createTempSync('jve_gen').path}${Platform.pathSeparator}clip.mp4';
      final job = DesktopGenerationJob.start(
        VideoGenerationRequest(
          runtimeDirectory: runtime!,
          diffusionModel: env['JVE_SD_DIFFUSION']!,
          textEncoder: env['JVE_SD_T5'],
          tinyVae: env['JVE_SD_TAE'],
          prompt: 'waves on a beach',
          width: 320,
          height: 192,
          frames: 9,
          fps: 16,
          steps: 30,
        ),
        out,
      );
      // Cancel once it is sampling.
      while (job.stage.value.phase != GenerationPhase.sampling) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await job.cancel();
      await expectLater(job.result, throwsA(isA<AnalysisCancelled>()));
      // The next generation waits for this one to let go of the device; a
      // quick third job proves the isolate ended.
      final next = DesktopGenerationJob.start(
        VideoGenerationRequest(
          runtimeDirectory: runtime,
          diffusionModel: env['JVE_SD_DIFFUSION']!,
          textEncoder: env['JVE_SD_T5'],
          tinyVae: env['JVE_SD_TAE'],
          prompt: 'waves on a beach',
          width: 320,
          height: 192,
          frames: 5,
          fps: 16,
          steps: 2,
        ),
        out,
      );
      // Until the cancelled one has stopped, the new job says it is waiting.
      expect(next.stage.value.phase, GenerationPhase.waiting);
      final seen = <GenerationPhase>{};
      next.stage.addListener(() => seen.add(next.stage.value.phase));
      final video = await next.result;
      expect(seen, containsAll([GenerationPhase.starting, GenerationPhase.sampling]));
      expect(File(Uri.parse(video.uri).toFilePath()).existsSync(), isTrue);
    },
    skip: skip,
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
