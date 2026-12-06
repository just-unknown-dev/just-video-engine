// A tour of just_video_engine: pick a video, edit it with undoable commands,
// round-trip the project file, preview the edit and export it as an MP4.
//
// Copy it into a Flutter app's lib/main.dart to run it.

import 'package:flutter/widgets.dart';
import 'package:just_video_engine/just_video_engine.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Media3 on Android, FFmpeg on desktop, WebCodecs in the browser.
  final engine = VideoEngine.create();
  if (!engine.canPreview || !engine.canExport) {
    debugPrint('No video engine on this platform (${engine.name})');
    return;
  }

  // Bring a video into a new 16:9 project.
  final uris = await engine.pickMedia(const MediaPickRequest(image: false, multiple: false));
  if (uris.isEmpty) return;
  final probe = await engine.probe(uris.single);
  final asset = probe.toAsset(id: newId('a'), uri: uris.single);

  final now = DateTime.now().millisecondsSinceEpoch;
  var project = Project(
    id: newId('p'),
    name: 'Example',
    createdAtMs: now,
    modifiedAtMs: now,
    settings: ProjectSettings.forPreset(AspectPreset.landscape16x9),
  );

  // Every edit is a command: a pure function from one project to the next.
  // The history keeps both, so undo is exact.
  final history = EditHistory();
  void edit(EditCommand command) {
    final next = command.apply(project);
    history.record(project, next, command.label);
    project = next;
  }

  final add = AddMedia([asset], atUs: 0);
  edit(add);
  edit(TrimClip(add.clipIds.single, TrimEdge.start, 2 * usPerSecond)); // drop the first two seconds
  edit(SplitAtTime(project.durationUs ~/ 2)); // and cut it in half

  debugPrint('Undo "${history.undoLabel}"');
  project = history.undo()!;
  project = history.redo()!;

  // Project files are versioned JSON; old versions are migrated on load.
  project = ProjectCodec.decodeString(ProjectCodec.encodeString(project));

  // The engines play and export a render plan compiled from the project.
  final plan = RenderPlan.compile(project);

  final preview = await engine.createPreview();
  await preview.setPlan(plan);
  runApp(PreviewApp(preview, aspectRatio: project.settings.aspectRatio));
  await preview.play();

  final job = await engine.export(
    plan,
    ExportSettings(
      width: project.settings.width,
      height: project.settings.height,
      frameRate: project.settings.frameRate.fps,
      videoBitrate: 12000000,
      fileName: 'example',
    ),
  );
  job.status.addListener(() => debugPrint('Exporting: ${(job.status.value.progress * 100).round()}%'));
  final result = await job.done;
  debugPrint('Export ${result.state.name}: ${result.path ?? result.error}');
}

/// Shows a preview session: a Flutter widget on desktop and the web, an
/// external texture on Android.
class PreviewApp extends StatelessWidget {
  const PreviewApp(this.session, {super.key, required this.aspectRatio});

  final PreviewSession session;
  final double aspectRatio;

  @override
  Widget build(BuildContext context) {
    final textureId = session.textureId;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: AspectRatio(
          aspectRatio: aspectRatio,
          child: session.view() ?? (textureId == null ? const SizedBox.shrink() : Texture(textureId: textureId)),
        ),
      ),
    );
  }
}
