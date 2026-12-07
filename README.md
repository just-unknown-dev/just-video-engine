# Just Video Engine

Video editing for Flutter, and the engine behind Just Video Editor.

`just_video_engine` comes in two halves. The **editing core** is pure Dart. It holds an immutable project model, edit commands, undo/redo, versioned project files, and a compiler that flattens a project into a render plan. The **engine** previews and exports that plan with each platform's own media stack: Jetpack Media3 on Android, FFmpeg over FFI on Windows, macOS and Linux, and WebCodecs in the browser.

---

## Features

- **Project model**: a `Project` is tracks of clips over a pool of media assets. It is immutable: every edit returns a new project that shares whatever did not change.
- **Edit commands**: add media, move, trim, split, slip, roll, delete with ripple, duplicate, paste, set speed and speed ramps, reverse, freeze frames, transitions, captions and markers. A command is a pure function from one project to the next, with a label for "Undo …".
- **Undo and redo**: `EditHistory` keeps whole snapshots. That is cheap because projects share structure, and it makes undo exact. Rapid edits with the same key, such as a slider drag, merge into one step.
- **Clips**: keyframed transforms, crop, masks, blend modes, colour effects and 3D LUTs, transitions (dissolve, dip to black, push, zoom, spin), text and stickers.
- **Project files**: `ProjectCodec` writes versioned JSON and migrates old files on load. `ProjectBundle` packs a project and its media into one zip.
- **Render plans**: `RenderPlan.compile(project)` turns the timeline into layers of segments. The plan is the only thing the engines read.
- **Preview**: real-time composition with play, pause, seek and scrubbing. Changes to clip transforms alone apply live, without rebuilding the composition.
- **Export**: MP4 (H.264 or HEVC, with HDR where the device can) or a looping GIF, with progress and cancel. Reversed clips and editing proxies are made the same way.
- **Media**: pick, probe, thumbnails, waveforms, frame grabs, voice-over recording, and save or share the result.
- **On-device analysis**: scene cuts, region tracking, face tracking, subject mattes, auto captions and text to speech, as far as each platform offers them (see [Platforms](#platforms)).
- **Video generation**: video from text or from a start picture with open models (Wan, LTX) on the user's own computer, through a downloaded [stable-diffusion.cpp](https://github.com/leejet/stable-diffusion.cpp) runtime. Nothing is bundled.

---

## Getting started

```yaml
dependencies:
  just_video_engine: ^0.2.0
```

It needs Flutter 3.50 or later (Dart 3.14). The editing core needs no setup. Preview and export need the setup below for each platform.

### Android

`minSdk` 24. The plugin's manifest is merged into your app's and adds:

- `RECORD_AUDIO`, for voice-over and captions. It is asked for at run time, only when needed.
- `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_DATA_SYNC`, `FOREGROUND_SERVICE_MEDIA_PROCESSING` and `POST_NOTIFICATIONS`. Exports run in a foreground service with a progress notification, so they survive the app going to the background.
- A `FileProvider` with the authority `${applicationId}.jve.files`, for sharing exports.

To drop a permission your app never uses, remove it in your own manifest:

```xml
<uses-permission android:name="android.permission.RECORD_AUDIO" tools:node="remove" />
```

### Windows, macOS and Linux

The desktop engine loads FFmpeg 6, 7 or 8 at run time. It needs these shared libraries:

| Library | Windows | macOS | Linux |
|---------|---------|-------|-------|
| avutil 58–60 | `avutil-60.dll` | `libavutil.60.dylib` | `libavutil.so.60` |
| avcodec 60–62 | `avcodec-62.dll` | `libavcodec.62.dylib` | `libavcodec.so.62` |
| avformat 60–62 | `avformat-62.dll` | `libavformat.62.dylib` | `libavformat.so.62` |
| swscale 7–9 | `swscale-9.dll` | `libswscale.9.dylib` | `libswscale.so.9` |
| swresample 4–6 | `swresample-6.dll` | `libswresample.6.dylib` | `libswresample.so.6` |

The file names above are for FFmpeg 8. The engine looks for the libraries in these places, in order:

1. The folder in the `JVE_FFMPEG_DIR` environment variable.
2. Next to the app's executable, then its `ffmpeg/` subfolder.
3. On macOS, the bundle's `Frameworks` folder, then Homebrew (`/opt/homebrew/lib`, `/usr/local/lib`).
4. On Linux, the system library folders (`/usr/lib/x86_64-linux-gnu`, `/usr/lib64`, `/usr/lib`, `/usr/local/lib`).
5. On Windows, a local Blender install (`blender.shared`), as a development convenience.
6. The system search path.

To ship an app, put the libraries next to the executable (Windows, Linux) or in `Contents/Frameworks` (macOS). Without them, `VideoEngine.create()` returns an engine whose `canPreview` and `canExport` are false. The editing core still works.

This package does not include FFmpeg. If you ship it with your app, you take on its licence: LGPL, or GPL for builds with `libx264` or `libx265`. To export, the engine picks the first encoder your build has: `libx264`, Media Foundation, NVENC, Quick Sync, AMF, VideoToolbox or OpenH264. If none of them is there, it falls back to MPEG-4 Part 2. For HEVC it tries the HEVC encoders first.

### Web

The browser needs WebCodecs (`VideoDecoder`, `VideoEncoder`) and the Origin Private File System. Picked files are copied into the origin's storage and get `opfs:` URIs. Exports are H.264 MP4 or GIF.

### iOS

iOS does not have an engine yet. `VideoEngine.create()` returns one that cannot preview or export, and the editing core works as everywhere else.

---

## Usage

The [example](example/example.dart) runs every step below in one app.

### Build and edit a project

```dart
import 'package:just_video_engine/just_video_engine.dart';

final engine = VideoEngine.create();

final uri = (await engine.pickMedia(MediaPickRequest.visual)).first;
final asset = (await engine.probe(uri)).toAsset(id: newId('a'), uri: uri);

final now = DateTime.now().millisecondsSinceEpoch;
var project = Project(
  id: newId('p'),
  name: 'Holiday',
  createdAtMs: now,
  modifiedAtMs: now,
  settings: ProjectSettings.forPreset(AspectPreset.portrait9x16),
);

final history = EditHistory();
void edit(EditCommand command) {
  final next = command.apply(project);
  history.record(project, next, command.label); // ignored if nothing changed
  project = next;
}

final add = AddMedia([asset], atUs: 0); // visual media lands on the main track
edit(add);
edit(TrimClip(add.clipIds.single, TrimEdge.start, 2 * usPerSecond));
edit(SplitAtTime(5 * usPerSecond));

project = history.undo() ?? project; // back to before the split
```

All times are integer microseconds (`usPerSecond`). Colours are ARGB `int`s. A command that cannot apply, for example to a clip that is gone, returns the project unchanged.

### Save and open project files

```dart
final json = ProjectCodec.encodeString(project);
final reopened = ProjectCodec.decodeString(json); // older formats are migrated on load
```

`decodeString` throws a `ProjectFormatException` for a file that is not a project or comes from a newer version. `ProjectBundle.write` and `ProjectBundle.read` turn a project and the media it uses into a single zip, and back.

### Preview

```dart
final preview = await engine.createPreview();
await preview.setPlan(RenderPlan.compile(project));
await preview.play();

// Desktop and web composite in Flutter; Android renders into a texture.
Widget build(BuildContext context) =>
    preview.view() ?? Texture(textureId: preview.textureId!);
```

`preview.state` is a `ValueListenable<PreviewState>` holding the position, duration, playing and error. After each edit, call `setPlan` with a fresh plan. While a gesture only moves clips, call `updateLive` instead. Call `dispose()` when you are done.

Text and sticker clips are drawn by your app: pass `RenderPlan.compile` a `GraphicResolver` that returns the rendered image for each `GraphicKeys` key. A clip whose image is not ready yet is left out of the plan.

### Export

```dart
final job = await engine.export(
  RenderPlan.compile(project),
  const ExportSettings(width: 1080, height: 1920, frameRate: 30, videoBitrate: 12000000, fileName: 'holiday'),
);
job.status.addListener(() => print(job.status.value.progress));
final result = await job.done; // completed, failed or cancelled
if (result.state == ExportState.completed) {
  await engine.saveToGallery(result.path!, displayName: 'Holiday');
}
```

Set `codec: ExportCodec.hevc` for HEVC, `format: ExportFormat.gif` for a GIF, and `hdr: true` to keep HDR where `engine.hdrExportSupported()` says it can.

### Analysis

Each analysis runs in the background and reports its progress:

```dart
final job = await engine.detectScenes(uri, startUs: 0, endUs: asset.durationUs);
job.progress.addListener(() => print(job.progress.value));
final cuts = await job.result; // source times; throws AnalysisCancelled after job.cancel()
```

`transcribe` returns captions to place with `AddCaptions`. `detectFaces` and `trackRegion` return points to feed `ApplyReframe` (auto reframe) and `FollowPath` (motion tracking). `buildMatte` returns a subject matte. `synthesizeSpeech` writes text as speech to a file.

### Video generation

The app downloads the model files and a stable-diffusion.cpp release (Vulkan, CUDA or Metal build) and passes their paths:

```dart
final support = await engine.generationSupport(runtimeDirectory: runtimeDir, storageDirectory: modelsDir);
print(support.bestGpu); // e.g. Vulkan0 (NVIDIA GeForce RTX 4060 Laptop GPU, 7956 MiB)

final job = await engine.generateVideo(VideoGenerationRequest(
  runtimeDirectory: runtimeDir,
  diffusionModel: '$modelsDir/Wan2.1-T2V-1.3B-Q8_0.gguf',
  textEncoder: '$modelsDir/umt5-xxl-encoder-Q4_K_M.gguf',
  tinyVae: '$modelsDir/taew2_1.safetensors',
  prompt: 'a red fox trotting through fresh snow',
  width: 832, height: 480, frames: 33, fps: 16, flowShift: 3,
  device: support.bestGpu?.name,
));
job.stage.addListener(() => print(job.stage.value)); // loading, sampling 5/20, decoding, saving
final video = await job.result; // an MP4 in app storage
```

Set `startImageUri` to start from a picture (or a clip's last frame, to continue it). One generation runs at a time; the runtime folder is fixed for the life of the process.

---

## Platforms

| | Android | Windows | macOS, Linux | Web |
|---|---|---|---|---|
| Media stack | Jetpack Media3 | FFmpeg | FFmpeg | WebCodecs, Web Audio |
| Preview, MP4 and GIF export | ✓ | ✓ | ✓ | ✓ |
| HEVC export | ✓ | if FFmpeg has an encoder | if FFmpeg has an encoder | H.264 only |
| HDR export | on capable devices | | | |
| Scene cuts, region tracking | ✓ | ✓ | ✓ | ✓ |
| Face tracking, subject matte | ✓ (ML Kit) | | | faces where the browser has `FaceDetector` |
| Auto captions | ✓ (Android 13+) | ✓ | | Chrome, on-device |
| Text to speech | ✓ | ✓ | ✓ (`say`, `espeak-ng`) | |
| Voice-over recording | ✓ | ✓ | ✓ | ✓ |
| Video generation | device check only | ✓ | ✓ (untested) | |

An empty cell means the call throws a `VideoEngineException`; for HDR, `hdrExportSupported()` returns false. iOS is not supported yet.

---

## Layout

`lib/just_video_engine.dart` exports the whole API. `lib/web_files.dart` adds the web engine's file storage (`WebFiles`, for `opfs:` and `mem:` URIs), for an app's web-only code.

| Folder | What it holds |
|--------|---------------|
| `lib/src/core/` | The editing core, in pure Dart with no Flutter: `model/`, `edit/` (the commands), `history/`, `io/` (project files and bundles), `render/` (the plan compiler), `color/`. |
| `lib/src/video_engine.dart` | The engine contract: `VideoEngine`, `PreviewSession`, `ExportJob` and their settings. |
| `lib/src/compositor/` | The Flutter compositor and the software audio mixer shared by the desktop and web engines. |
| `lib/src/desktop/` | The FFmpeg engine: FFI bindings, decoding and encoding in isolates. |
| `lib/src/web/` | The WebCodecs engine. |
| `android/` | The Media3 engine, in Kotlin. |
| `shaders/layer.frag` | The shader the compositor draws each layer with. |

The core's tests are in `test/core/`. The desktop tests need FFmpeg and skip themselves when it cannot be found.

---

## Additional information

- **Source**: [github.com/just-unknown-dev/just-video-engine](https://github.com/just-unknown-dev/just-video-engine)
- **Issues**: file bugs and feature requests on the [GitHub issue tracker](https://github.com/just-unknown-dev/just-video-engine/issues)
- **Contributing**: see [CONTRIBUTING.md](https://github.com/just-unknown-dev/just-video-engine/blob/main/CONTRIBUTING.md) and the [Code of Conduct](https://github.com/just-unknown-dev/just-video-engine/blob/main/CODE_OF_CONDUCT.md)
- **Licence**: BSD 3-Clause, see [LICENSE](LICENSE). FFmpeg, which the desktop engine loads, is not part of this package and has its own licence.
