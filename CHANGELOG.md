# Changelog

## [0.1.0] - 2026-12-06

### Added

- **Editing core** (pure Dart):
  - **Project model**: an immutable `Project` holding tracks, clips, media assets, markers and settings.
    - Clips have keyframed transforms, crop, masks, blend modes, effects, 3D LUTs, speed ramps and transitions.
    - There are text, sticker, solid and adjustment clips.
  - **Edit commands**: add, move, trim, split, slip, roll, delete with ripple, duplicate, copy and paste, speed, reverse, freeze frames, transitions, captions, markers, templates, and cuts at scene changes or silences.
  - **EditHistory**: snapshot undo/redo that merges rapid edits with the same key into one step.
  - **ProjectCodec**: versioned project files that migrate old versions on load.
  - **ProjectBundle**: a project and its media in one zip.
  - **RenderPlan.compile**: flattens a project into the layers of segments that the engines play.
- **VideoEngine**: one API over Jetpack Media3 on Android, FFmpeg 6–8 over FFI on Windows, macOS and Linux, and WebCodecs in the browser. It covers:
  - picking and probing media, thumbnails, waveforms and frame grabs
  - **PreviewSession**: real-time preview with play, seek, scrubbing, and live updates while clips are moved.
  - **ExportJob**: MP4 (H.264 or HEVC, with HDR where supported) or GIF export with progress and cancel. Reversed clips and editing proxies are made the same way.
  - on-device analysis: scene cuts, region and face tracking, subject mattes, auto captions and text to speech, where the platform has them
  - voice-over recording, saving to the gallery or downloads, and sharing.
