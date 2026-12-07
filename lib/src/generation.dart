import 'package:flutter/foundation.dart';

import 'analysis.dart';

/// How a [GenerationDevice] holds its memory.
enum GenerationDeviceKind {
  /// A graphics card with its own memory.
  gpu,

  /// A graphics processor sharing the computer's memory (laptop and desktop
  /// processors with built-in graphics, phones).
  integratedGpu,

  /// Apple silicon: built-in graphics with fast unified memory.
  unifiedGpu,

  /// The processor alone.
  cpu,
}

/// A device that can run generation models, as the runtime reports it.
@immutable
class GenerationDevice {
  const GenerationDevice({
    required this.name,
    required this.description,
    required this.kind,
    this.freeBytes = 0,
    this.totalBytes = 0,
  });

  /// The runtime's device name (`CUDA0`, `Vulkan0`, `MTL0`, `CPU`).
  final String name;

  /// What the device is, e.g. `NVIDIA GeForce RTX 4060 Laptop GPU`.
  final String description;

  final GenerationDeviceKind kind;

  /// Memory the device reports free and in total; 0 when unknown.
  final int freeBytes;
  final int totalBytes;

  bool get isGpu => kind != GenerationDeviceKind.cpu;

  /// `CUDA`, `Vulkan`, `Metal` or `CPU`.
  String get backend {
    final n = name.toUpperCase();
    if (n.startsWith('CUDA')) return 'CUDA';
    if (n.startsWith('VULKAN')) return 'Vulkan';
    if (n.startsWith('MTL') || n.startsWith('METAL')) return 'Metal';
    return name.replaceAll(RegExp(r'\d+$'), '');
  }

  static GenerationDeviceKind kindOf(String name, String description) {
    final n = name.toUpperCase();
    if (n.startsWith('CPU')) return GenerationDeviceKind.cpu;
    if (n.startsWith('MTL') || n.startsWith('METAL') || description.contains('Apple')) {
      return GenerationDeviceKind.unifiedGpu;
    }
    final d = description.toLowerCase();
    final integrated =
        (d.contains('intel') && !d.contains('arc')) ||
        RegExp(r'radeon\(tm\) graphics|radeon graphics|radeon \d{3}m|vega \d+ graphics').hasMatch(d) ||
        d.contains('mali') ||
        d.contains('adreno') ||
        d.contains('llvmpipe') ||
        d.contains('swiftshader');
    return integrated ? GenerationDeviceKind.integratedGpu : GenerationDeviceKind.gpu;
  }

  Map<String, Object?> toMap() => {
    'name': name,
    'description': description,
    'kind': kind.name,
    'freeBytes': freeBytes,
    'totalBytes': totalBytes,
  };

  static GenerationDevice fromMap(Map<Object?, Object?> m) => GenerationDevice(
    name: m['name'] as String,
    description: m['description'] as String? ?? '',
    kind: GenerationDeviceKind.values.firstWhere((k) => k.name == m['kind'], orElse: () => GenerationDeviceKind.cpu),
    freeBytes: (m['freeBytes'] as num?)?.toInt() ?? 0,
    totalBytes: (m['totalBytes'] as num?)?.toInt() ?? 0,
  );

  @override
  String toString() => '$name ($description, ${totalBytes >> 20} MiB)';
}

/// What this device offers for generating video with on-device models.
@immutable
class GenerationSupport {
  const GenerationSupport({
    required this.runtimeLoaded,
    this.reason,
    this.devices = const [],
    this.ramBytes = 0,
    this.freeRamBytes = 0,
    this.freeDiskBytes,
    this.runtimeVersion,
  });

  /// Generation cannot run here at all (no backend for this platform).
  const GenerationSupport.unavailable(
    String this.reason, {
    this.ramBytes = 0,
    this.freeRamBytes = 0,
    this.freeDiskBytes,
  }) : runtimeLoaded = false,
       devices = const [],
       runtimeVersion = null;

  /// Whether the generation runtime loaded; when false, [devices] is empty
  /// and [reason] says why.
  final bool runtimeLoaded;
  final String? reason;
  final List<GenerationDevice> devices;

  /// The computer's memory; 0 when unknown.
  final int ramBytes;
  final int freeRamBytes;

  /// Free space where models are stored, when asked for and known.
  final int? freeDiskBytes;

  /// The runtime's version string.
  final String? runtimeVersion;

  /// The graphics device with the most memory (dedicated cards first), or null.
  GenerationDevice? get bestGpu {
    final gpus = devices.where((d) => d.isGpu).toList()
      ..sort((a, b) {
        int rank(GenerationDevice d) => d.kind == GenerationDeviceKind.integratedGpu ? 1 : 0;
        final r = rank(a).compareTo(rank(b));
        return r != 0 ? r : b.totalBytes.compareTo(a.totalBytes);
      });
    return gpus.firstOrNull;
  }

  Map<String, Object?> toMap() => {
    'runtimeLoaded': runtimeLoaded,
    'reason': reason,
    'devices': [for (final d in devices) d.toMap()],
    'ramBytes': ramBytes,
    'freeRamBytes': freeRamBytes,
    'freeDiskBytes': freeDiskBytes,
    'runtimeVersion': runtimeVersion,
  };

  static GenerationSupport fromMap(Map<Object?, Object?> m) => GenerationSupport(
    runtimeLoaded: m['runtimeLoaded'] as bool? ?? false,
    reason: m['reason'] as String?,
    devices: [for (final d in m['devices'] as List? ?? const []) GenerationDevice.fromMap(d as Map<Object?, Object?>)],
    ramBytes: (m['ramBytes'] as num?)?.toInt() ?? 0,
    freeRamBytes: (m['freeRamBytes'] as num?)?.toInt() ?? 0,
    freeDiskBytes: (m['freeDiskBytes'] as num?)?.toInt(),
    runtimeVersion: m['runtimeVersion'] as String?,
  );
}

/// The model files and settings of one generation.
///
/// Paths are local files. Which components a model needs depends on its
/// family: Wan uses [textEncoder] (UMT5), LTX uses [llm] and [connectors]
/// and can make sound with [audioVae].
@immutable
class VideoGenerationRequest {
  const VideoGenerationRequest({
    required this.runtimeDirectory,
    required this.diffusionModel,
    required this.prompt,
    required this.width,
    required this.height,
    required this.frames,
    required this.fps,
    this.textEncoder,
    this.llm,
    this.connectors,
    this.vae,
    this.tinyVae,
    this.audioVae,
    this.negativePrompt = '',
    this.steps = 20,
    this.cfgScale = 6,
    this.flowShift,
    this.sampler = 'euler',
    this.seed = -1,
    this.startImageUri,
    this.device,
    this.offloadWeights = false,
    this.tiledDecode = true,
    this.threads,
  });

  /// Folder holding the generation runtime (stable-diffusion.cpp and ggml).
  final String runtimeDirectory;

  final String diffusionModel;
  final String? textEncoder;
  final String? llm;
  final String? connectors;
  final String? vae;

  /// A small, fast decoder used instead of [vae] for the final frames.
  final String? tinyVae;
  final String? audioVae;

  final String prompt;
  final String negativePrompt;
  final int width;
  final int height;

  /// Frames asked for; models round to what they can make (Wan: 4n + 1).
  final int frames;
  final int fps;
  final int steps;
  final double cfgScale;
  final double? flowShift;
  final String sampler;

  /// Negative for a random seed.
  final int seed;

  /// Picture to start from (image to video, extending a clip): a `file:` URI
  /// of an image the size of the video or larger.
  final String? startImageUri;

  /// Device to run on (a [GenerationDevice.name]); null lets the runtime pick.
  final String? device;

  /// Keep the weights in the computer's memory and move them to the graphics
  /// card as needed: slower, but fits larger models on smaller cards.
  final bool offloadWeights;

  /// Decode the frames piece by piece (less memory).
  final bool tiledDecode;
  final int? threads;
}

/// Where a generation is.
enum GenerationPhase {
  /// Another generation is still stopping or running: one runs at a time.
  /// A cancelled one stops at its next step, which can take a while.
  waiting,

  starting,

  /// Reading model weights.
  loading,

  /// Encoding the prompt and the start picture.
  preparing,

  /// Making the frames, step by step.
  sampling,

  /// Turning the result into pictures (and sound).
  decoding,

  /// Writing the video file.
  saving,
}

@immutable
class GenerationStage {
  const GenerationStage(this.phase, {this.completed = 0, this.total = 0, this.stepSeconds = 0});

  static const waiting = GenerationStage(GenerationPhase.waiting);
  static const starting = GenerationStage(GenerationPhase.starting);

  final GenerationPhase phase;

  /// Steps (sampling), tensors (loading) or tiles (decoding) done of
  /// [total]; [total] is 0 when unknown.
  final int completed;
  final int total;

  /// How long the last sampling step took.
  final double stepSeconds;

  @override
  bool operator ==(Object other) =>
      other is GenerationStage &&
      other.phase == phase &&
      other.completed == completed &&
      other.total == total &&
      other.stepSeconds == stepSeconds;

  @override
  int get hashCode => Object.hash(phase, completed, total, stepSeconds);

  @override
  String toString() => '${phase.name} $completed/$total';
}

/// A running generation: [progress] over the whole job, [stage] for what
/// it is doing now.
abstract class VideoGenerationJob implements AnalysisJob<GeneratedVideo> {
  ValueListenable<GenerationStage> get stage;
}

/// A finished generation: a video file in app storage.
@immutable
class GeneratedVideo {
  const GeneratedVideo({
    required this.uri,
    required this.width,
    required this.height,
    required this.frames,
    required this.fps,
    required this.hasAudio,
    required this.seed,
    this.elapsedMs = 0,
  });

  final String uri;
  final int width;
  final int height;
  final int frames;
  final int fps;
  final bool hasAudio;

  /// The seed used (also when a random one was asked for).
  final int seed;
  final int elapsedMs;

  int get durationUs => (frames * 1000000 / fps).round();
}
