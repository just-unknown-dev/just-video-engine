import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:just_video_engine/just_video_engine.dart';

import 'fixtures.dart';

void main() {
  group('Zip', () {
    test('round-trips deflated, stored and streamed entries', () async {
      final out = ZipBytes();
      final zip = ZipWriter(out, modified: DateTime(2026, 10, 20, 12));
      final text = utf8.encode('hello ' * 200);
      await zip.addBytes('a.txt', text);
      await zip.addBytes('b.bin', [1, 2, 3], compress: false);
      final big = Uint8List.fromList([
        for (var i = 0; i < 300000; i++) (i * 31) & 0xFF,
      ]);
      await zip.addStream(
        'media/c.bin',
        Stream.fromIterable([big.sublist(0, 100000), big.sublist(100000)]),
        sizeHint: big.length,
      );
      await zip.addStream(
        'media/d.bin',
        Stream.value([9, 8, 7]),
      ); // ZIP64 sizes
      await zip.close();

      final reader = await ZipReader.open(ZipBytes(out.bytes));
      expect(reader.entries.map((e) => e.name), [
        'a.txt',
        'b.bin',
        'media/c.bin',
        'media/d.bin',
      ]);
      expect(reader['a.txt']!.method, 8);
      expect(reader['a.txt']!.compressedSize, lessThan(text.length));
      expect(
        utf8.decode(await reader.readBytes(reader['a.txt']!)),
        'hello ' * 200,
      );
      expect(await reader.readBytes(reader['b.bin']!), [1, 2, 3]);
      final streamed = await reader
          .openRead(reader['media/c.bin']!, chunkSize: 65536)
          .expand((c) => c)
          .toList();
      expect(streamed, big);
      expect(await reader.readBytes(reader['media/d.bin']!), [9, 8, 7]);
    });

    test('detects corrupted data and rejects non-archives', () async {
      final out = ZipBytes();
      final zip = ZipWriter(out);
      await zip.addBytes('x', [1, 2, 3, 4], compress: false);
      await zip.close();
      final bytes = Uint8List.fromList(out.bytes);
      bytes[31] ^= 0xFF; // first data byte: 30-byte header, then the name "x"
      final reader = await ZipReader.open(ZipBytes(bytes));
      expect(() => reader.readBytes(reader['x']!), throwsFormatException);
      expect(
        () => ZipReader.open(ZipBytes(Uint8List(100))),
        throwsFormatException,
      );
    });
  });

  group('Project bundles', () {
    Project sample() {
      final (:project, :ids) = mainTrackProject();
      return UpdateClip(
        ids[0],
        (c) => c.copyWith(
          effects: [
            Effect(
              id: 'e1',
              type: EffectCatalog.lut.type,
              resource: 'file:///luts/teal.cube',
            ),
            Effect(
              id: 'e2',
              type: EffectCatalog.lut.type,
              resource: 'asset:assets/luts/noir.cube',
            ),
          ],
        ),
      ).apply(project);
    }

    test('bundle every asset and imported resource, skipping app assets', () {
      final deps = ProjectBundle.dependencies(sample());
      expect(
        deps.keys,
        containsAll([
          'content://media/a',
          'content://media/b',
          'content://media/c',
          'file:///luts/teal.cube',
        ]),
      );
      expect(deps.keys.where((u) => u.startsWith('asset:')), isEmpty);
      expect(deps['content://media/a'], 'a.mp4');
      expect(deps['file:///luts/teal.cube'], 'teal.cube');
    });

    test(
      'write, read and unpack restore the project with new file locations',
      () async {
        final project = sample();
        final out = ZipBytes();
        final progress = <double>[];
        final manifest = await ProjectBundle.write(
          project,
          out,
          nowMs: 5,
          onProgress: progress.add,
          source: (uri) async => uri == 'content://media/c'
              ? null
              : BundleSource(
                  length: uri.length,
                  open: () => Stream.value(utf8.encode(uri)),
                ),
        );
        expect(manifest.missing, ['content://media/c']);
        expect(progress.last, 1);

        final contents = await ProjectBundle.read(ZipBytes(out.bytes));
        expect(contents.manifest.name, project.name);
        expect(contents.manifest.isTemplate, isFalse);
        expect(
          contents.manifest.files.values,
          containsAll(['content://media/a', 'file:///luts/teal.cube']),
        );

        final stored = <String, String>{};
        final restored = await contents.unpack(
          projectId: 'p2',
          nowMs: 9,
          store: (entry, data, size) async {
            stored[entry] = utf8.decode(await data.expand((c) => c).toList());
            return 'file:///imported/$entry';
          },
        );
        expect(stored['media/a.mp4'], 'content://media/a');
        expect(restored.id, 'p2');
        expect(restored.createdAtMs, 9);
        expect(restored.assets['a']!.uri, 'file:///imported/media/a.mp4');
        expect(
          restored.assets['c']!.uri,
          'content://media/c',
          reason: 'missing files keep their original location',
        );
        final effects = restored.mainTrack!.clips.first.effects;
        expect(effects[0].resource, 'file:///imported/media/teal.cube');
        expect(effects[1].resource, 'asset:assets/luts/noir.cube');
        expect(
          restored.mainTrack!.clips.length,
          project.mainTrack!.clips.length,
        );
      },
    );

    test('templates are marked and newer formats are refused', () async {
      final out = ZipBytes();
      await ProjectBundle.write(
        emptyProject(),
        out,
        template: true,
        source: (_) async => null,
      );
      expect(
        (await ProjectBundle.read(ZipBytes(out.bytes))).manifest.isTemplate,
        isTrue,
      );

      final bad = ZipBytes();
      final zip = ZipWriter(bad);
      await zip.addBytes(
        'manifest.json',
        utf8.encode(
          jsonEncode({'format': ProjectBundle.format, 'version': 99}),
        ),
      );
      await zip.addBytes('project.json', utf8.encode('{}'));
      await zip.close();
      expect(
        () => ProjectBundle.read(ZipBytes(bad.bytes)),
        throwsA(isA<ProjectFormatException>()),
      );
    });
  });

  group('Templates', () {
    test('slots are visual media clips, main track first', () {
      var (:project, :ids) = mainTrackProject();
      project = AddMedia([audio('m')], atUs: 0).apply(project);
      expect(TemplateSlots.of(project).map((c) => c.id), ids);
    });

    test('fill keeps slot timing and shortens slots for short video', () {
      var (:project, :ids) = mainTrackProject(); // a 4 s, b 6 s, c 5 s
      project = SetTransition(
        ids[1],
        const Transition(TransitionType.dissolve, s),
      ).apply(project);
      final p = FillTemplate({
        ids[0]: image('x'),
        ids[1]: video('y', seconds: 3),
      }).apply(project);
      final main = p.mainTrack!;
      expect(main.clips[0].assetId, 'x');
      expect(main.clips[0].durationUs, 4 * s);
      expect(main.clips[1].assetId, 'y');
      expect(main.clips[1].durationUs, 3 * s);
      expect(main.clips[1].transitionIn, isNotNull);
      expect(main.clips[2].startUs, main.clips[1].endUs, reason: 'c moves up');
      expect(p.assets.keys, containsAll(['x', 'y', 'c']));
      expect(p.assets.keys, isNot(contains('a')));
    });
  });

  group('Proxies', () {
    test('previews play proxies, exports the originals', () {
      var (:project, :ids) = mainTrackProject();
      final a = project.assets['a']!;
      project = project.copyWith(
        assets: {
          ...project.assets,
          'a': MediaAsset.fromJson({...a.toJson(), 'colorTransfer': 'hlg'}),
        },
      );
      final preview = RenderPlan.compile(
        project,
        proxies: {'content://media/a': 'file:///proxies/a.mp4'},
      );
      final export = RenderPlan.compile(project);
      final first = preview.videoLayers.first.segments.first;
      expect(first.uri, 'file:///proxies/a.mp4');
      expect(first.colorTransfer, isNull, reason: 'proxies are SDR');
      expect(first.displayWidth, 1920);
      expect(first.mediaDurationUs, a.durationUs);
      expect(preview.videoLayers.first.segments[1].uri, 'content://media/b');
      final original = export.videoLayers.first.segments.first;
      expect(original.uri, 'content://media/a');
      expect(original.colorTransfer, 'hlg');
    });
  });

  group('Transition layering', () {
    test('a tail carries the shifted keyframes of its clip', () {
      var (:project, :ids) = mainTrackProject();
      project = UpdateClip(
        ids[0],
        (c) => c.copyWith(
          transform: c.transform.copyWith(
            scale: const AnimatedValue(1, [Keyframe(0, 1), Keyframe(4 * s, 2)]),
          ),
        ),
      ).apply(project);
      project = SetTransition(
        ids[1],
        const Transition(TransitionType.dissolve, s),
      ).apply(project);
      final plan = RenderPlan.compile(project);
      final tail = plan.videoLayers[1].segments.single;
      final head = plan.videoLayers[0].segments.first;
      expect(head.durationUs + tail.durationUs, 4 * s);
      expect(tail.transform.scale.keyframes.map((k) => k.timeUs), [-3 * s, s]);
      expect(tail.transform.scale.at(0), closeTo(1.75, 1e-9));
      expect(head.transform.scale.at(3 * s), closeTo(1.75, 1e-9));
    });
  });
}
