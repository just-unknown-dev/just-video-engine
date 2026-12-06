# Contributing to just_video_engine

Thank you for your interest in contributing to **just_video_engine**. We welcome all contributions: bug fixes, features, platform support, documentation and tests.

---

## Table of Contents

- [Code of Conduct](#code-of-conduct)
- [Getting Started](#getting-started)
- [How to Contribute](#how-to-contribute)
  - [Reporting Bugs](#reporting-bugs)
  - [Suggesting Features](#suggesting-features)
  - [Submitting a Pull Request](#submitting-a-pull-request)
- [Development Setup](#development-setup)
- [Coding Guidelines](#coding-guidelines)
- [Commit Message Convention](#commit-message-convention)
- [Releasing](#releasing)
- [Licence](#licence)

---

## Code of Conduct

This project follows our [Code of Conduct](CODE_OF_CONDUCT.md). By participating, you agree to abide by its terms. Please report unacceptable behaviour to the maintainers.

---

## Getting Started

1. **Fork** [the repository](https://github.com/just-unknown-dev/just-video-engine) on GitHub.
2. **Clone** your fork:
   ```bash
   git clone https://github.com/<your-username>/just-video-engine.git
   cd just-video-engine
   ```
3. **Install dependencies:**
   ```bash
   flutter pub get
   ```
4. **Run the tests and the analyzer** to make sure everything passes before you start:
   ```bash
   flutter test
   flutter analyze
   ```

---

## How to Contribute

### Reporting Bugs

Before opening an issue, please:

- Search [existing issues](https://github.com/just-unknown-dev/just-video-engine/issues) to avoid duplicates.
- Check that the bug happens on the latest version.

When opening a bug report, include:

- A clear, descriptive title.
- Steps to reproduce the problem.
- Expected and actual behaviour.
- The output of `flutter --version`, and the platform:
  - **Android**: the device and Android version.
  - **Windows, macOS, Linux**: the OS version, the FFmpeg version, and where the engine found FFmpeg (`JVE_FFMPEG_DIR`, next to the executable, Homebrew, the system).
  - **Web**: the browser and its version.
- For problems with a particular file: its container, codecs, resolution and frame rate (`ffprobe -hide_banner <file>` prints them), or a short sample file if you can share it.
- Logs: the `flutter run` output, and `adb logcat` on Android.
- A minimal code sample, or a link to a repository that reproduces the problem.

### Suggesting Features

- Open an [issue](https://github.com/just-unknown-dev/just-video-engine/issues) labelled **`enhancement`**.
- Describe the problem your feature solves, how you would like it to behave, and on which platforms.
- Check that the feature fits the package: the editing core (project model, edit commands, project files, render plans) and the engines that preview, export and analyse media. Editor UI, such as timelines and panels, belongs in the app.
- A feature that only some platforms can offer is fine. Say how the others should behave: the engine throws a `VideoEngineException` or reports the capability as missing, as in the README's [Platforms](README.md#platforms) table.

### Submitting a Pull Request

1. Create a topic branch from `main`:
   ```bash
   git checkout -b feat/my-new-feature
   ```
2. Make your changes, following the [Coding Guidelines](#coding-guidelines).
3. Add or update tests for any changed behaviour.
4. Make sure the tests pass, the analyzer is clean and the code is formatted:
   ```bash
   flutter test
   flutter analyze
   dart format .
   ```
5. If users will notice the change, add a line under `## [Unreleased]` at the top of [CHANGELOG.md](CHANGELOG.md). If it changes what a platform can do, update the README's Platforms table.
6. Commit with a [conventional commit message](#commit-message-convention).
7. Push to your fork and open a pull request against `main`. Describe what changed and why, and on which platforms you tried it.
8. Respond to review feedback.

> **Small PRs are easier to review.** If your change is large, open an issue first to discuss the approach.

---

## Development Setup

| Tool | Minimum Version | Recommended Version |
|------|-----------------|---------------------|
| Dart SDK | 3.14.0 | latest stable |
| Flutter | 3.50.0 | latest stable |

Run all commands from the repository root. Use the `flutter` tool rather than plain `dart` for pub and tests: the engine depends on Flutter.

```bash
# Fetch dependencies
flutter pub get

# Run tests
flutter test

# Analyze and format
flutter analyze
dart format .
```

What else you need depends on the part you work on:

- **Editing core** (`lib/src/core/`): nothing else. Its tests are in `test/core/`.
- **Desktop engine** (`lib/src/desktop/`): the FFmpeg 6, 7 or 8 shared libraries, as listed in the [README](README.md#windows-macos-and-linux). Set `JVE_FFMPEG_DIR` to their folder. The FFmpeg tests skip themselves when the libraries cannot be found, so check that they ran (not skipped) before you send a desktop change.
- **Android engine** (`android/`): the Android SDK with API 36 and JDK 17. The Kotlin code is built as part of an app, so add the package to a Flutter app with a `path:` dependency and run that app on a device or emulator with API 24 or later.
- **Web engine** (`lib/src/web/`): a browser with WebCodecs, such as Chrome. Run an app that uses the package with `flutter run -d chrome`.

See the README's [Layout](README.md#layout) section for what each folder holds.

---

## Coding Guidelines

- Follow the official [Dart style guide](https://dart.dev/effective-dart/style). `dart format .` uses the 120-column page width set in `analysis_options.yaml`.
- All public APIs must have **doc comments** (`///`).
- Prefer `const` constructors and `final` locals; the lints ask for both.
- Do not add dependencies without discussing them in an issue first.
- Match the existing file and folder structure under `lib/src/`.

The engine also has rules of its own:

- **The editing core stays pure Dart.** Nothing under `lib/src/core/` imports Flutter, `dart:ui`, `dart:io`, `dart:ffi` or `package:web`.
- **Projects are immutable.** An edit is an `EditCommand` that returns a new `Project`. A command that cannot apply returns the project unchanged.
- **Times are integer microseconds** (`usPerSecond`), and colours are ARGB `int`s.
- **Project files are versioned.** If you change what `Project.toJson` writes, bump `ProjectCodec.currentVersion`, add a migration from the previous version to `ProjectCodec.migrations`, and add a test that loads a file in the old format.
- **The engines read only the `RenderPlan`.** A new clip feature is compiled into the plan in `lib/src/core/render/`, then drawn by each engine.
- **Keep platform code apart.** The desktop and web engines are chosen by the conditional import of `engine_factory_io.dart` and `engine_factory_web.dart`. Web code must never import `dart:io` or `dart:ffi`, and native code must never import `package:web`.
- **Keep heavy work off the UI isolate.** On the desktop, decoding, encoding, mixing and analysis run in worker isolates. Do not add work that blocks a frame.
- **The method channel is a contract.** `lib/src/method_channel_engine.dart` and the Kotlin plugin in `android/` talk over the `just_video_engine` and `just_video_engine/events` channels. Change both sides together.

---

## Commit Message Convention

We use [Conventional Commits](https://www.conventionalcommits.org/):

```
<type>(<scope>): <short summary>
```

| Type | When to use |
|------|-------------|
| `feat` | New feature |
| `fix` | Bug fix |
| `perf` | Faster or lighter, with no change in behaviour |
| `docs` | Documentation only |
| `style` | Formatting and naming, with no change in behaviour |
| `refactor` | Code change that neither fixes a bug nor adds a feature |
| `test` | Adding or updating tests |
| `chore` | Build process, tooling, dependencies |

Useful scopes are `core`, `desktop`, `android`, `web`, `compositor` and `readme`.

**Examples:**
```
feat(core): add a wipe transition
fix(desktop): load FFmpeg from a folder with spaces in its path
perf(web): reuse decoders while scrubbing
docs(readme): list the HDR export requirements
```

---

## Releasing

For maintainers:

1. Set the new `version` in `pubspec.yaml`, and the version in the README's `dependencies` snippet.
2. In `CHANGELOG.md`, rename `## [Unreleased]` to the new version and today's date.
3. Check the package:
   ```bash
   flutter test
   flutter analyze
   dart format --output=none --set-exit-if-changed .
   flutter pub publish --dry-run
   ```
4. Commit, tag the commit `v<version>` and push both.
5. Run `flutter pub publish`.

`.pubignore` decides which files go into the package. It replaces `.gitignore` for publishing, so a file ignored by git must also be listed there.

---

## Licence

By contributing to this repository, you agree that your contributions will be licensed under the [BSD 3-Clause License](LICENSE).
